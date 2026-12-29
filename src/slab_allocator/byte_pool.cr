module SlabAllocator
  # Pure value-type handle (16 bytes) pointing to off-heap memory managed by a
  # `SlabAllocator::BytePool`. Contains zero GC-scanned references—Boehm GC never
  # traces slab payloads.
  struct ByteHandle
    getter ptr : Pointer(UInt8)
    getter len : UInt32
    getter size_class : UInt8
    # Arbitrary caller-defined 8-bit tag/flags (e.g., string vs binary marker).
    getter flags : UInt8

    def initialize(@ptr : Pointer(UInt8), @len : UInt32, @size_class : UInt8, @flags : UInt8 = 0_u8)
    end

    def empty? : Bool
      @len == 0_u32
    end

    # Total off-heap bytes reserved for this handle (including size-class padding
    # or large-allocation tracking overhead).
    @[AlwaysInline]
    def reserved_bytes : Int64
      return 0_i64 if @len == 0_u32
      @size_class == BytePool::LARGE_CLASS ? @len.to_i64 + BytePool::LARGE_OVERHEAD : BytePool::SIZE_CLASSES.to_unsafe[@size_class].to_i64
    end

    # Zero-copy `Bytes` view into the off-heap slab slot. Valid until freed or replaced.
    @[AlwaysInline]
    def to_bytes_view : Bytes
      @len > 0_u32 ? Bytes.new(@ptr, @len.to_i32) : Bytes.empty
    end

    # Copies the payload into a newly allocated GC-managed `String`.
    def to_string : String
      @len > 0_u32 ? String.new(to_bytes_view) : ""
    end

    # Copies the payload into a newly allocated GC-managed `Bytes`.
    def to_bytes : Bytes
      @len > 0_u32 ? to_bytes_view.dup : Bytes.empty
    end
  end

  # Memcached-style off-heap slab allocator backed by `LibC.malloc` slabs and
  # intrusive `O(1)` free lists (zero GC allocations for free-list nodes).
  #
  # - 17 geometric size classes from 32 B to 8 KiB (`O(1)` `leading_zeros_count`
  #   class lookup), plus direct `LibC.malloc` fallback for payloads > 8 KiB.
  # - Lazy slab carving: new slabs start small (`MIN_SLOTS`, growing by 25% of
  #   existing slots up to `MAX_SLAB_BYTES = 256 KiB`) and slots are never
  #   touched until popped, keeping RSS minimal when many pools coexist.
  # - Single-owner / externally-synchronized: pair one `BytePool` per shard or
  #   worker to eliminate allocator lock contention completely.
  class BytePool
    MAX_SLAB_BYTES = 256 * 1024
    MIN_SLOTS      = 4
    SIZE_CLASSES   = StaticArray[32, 48, 64, 96, 128, 192, 256, 384, 512, 768, 1024, 1536, 2048, 3072, 4096, 6144, 8192]
    NUM_CLASSES    =     17
    LARGE_CLASS    = 255_u8
    LARGE_OVERHEAD = 48_i64

    getter live_bytes : Int64 = 0_i64
    getter slab_count : Int32 = 0

    @free_heads = StaticArray(Pointer(UInt8), NUM_CLASSES).new(Pointer(UInt8).null)
    @slots = StaticArray(Int32, NUM_CLASSES).new(0)
    @fresh = StaticArray(Pointer(UInt8), NUM_CLASSES).new(Pointer(UInt8).null)
    @fresh_slots = StaticArray(Int32, NUM_CLASSES).new(0)
    @slabs = Array(Pointer(UInt8)).new
    @large_allocs = Set(Pointer(UInt8)).new

    # Allocates an uninitialized off-heap slot for *len* bytes so callers can
    # write directly into `handle.to_bytes_view` without an intermediate copy.
    @[AlwaysInline]
    def alloc_uninitialized(len : Int32, flags : UInt8 = 0_u8) : ByteHandle
      if len <= 0
        return ByteHandle.new(Pointer(UInt8).null, 0_u32, 0_u8, flags)
      end

      sc = class_for(len)
      ptr = if sc == LARGE_CLASS
              alloc_large(len)
            else
              pop_slot(sc)
            end
      ByteHandle.new(ptr, len.to_u32, sc, flags)
    end

    # Allocates an off-heap slot, copies *data* into it, and returns its `ByteHandle`.
    @[AlwaysInline]
    def alloc(data : Bytes, flags : UInt8 = 0_u8) : ByteHandle
      len = data.bytesize
      if len == 0
        return ByteHandle.new(Pointer(UInt8).null, 0_u32, 0_u8, flags)
      end

      sc = class_for(len)
      ptr = if sc == LARGE_CLASS
              alloc_large(len)
            else
              pop_slot(sc)
            end

      Intrinsics.memcpy(ptr.as(Void*), data.to_unsafe.as(Void*), len.to_u64, false)
      ByteHandle.new(ptr, len.to_u32, sc, flags)
    end

    # Convenience helper that allocates a UTF-8 string's bytes off-heap.
    @[AlwaysInline]
    def alloc_string(str : String, flags : UInt8 = 0_u8) : ByteHandle
      alloc(str.to_slice, flags: flags)
    end

    # Replaces *handle*'s contents with *data*. Reuses the existing slab slot
    # in place whenever *data* fits the same size class, avoiding free/alloc churn.
    @[AlwaysInline]
    def replace(handle : ByteHandle, data : Bytes, flags : UInt8 = handle.flags) : ByteHandle
      len = data.bytesize
      if len == 0
        free(handle)
        return ByteHandle.new(Pointer(UInt8).null, 0_u32, 0_u8, flags)
      end

      sc = class_for(len)
      if handle.len > 0_u32 && handle.size_class == sc && sc != LARGE_CLASS
        Intrinsics.memcpy(handle.ptr.as(Void*), data.to_unsafe.as(Void*), len.to_u64, false)
        return ByteHandle.new(handle.ptr, len.to_u32, sc, flags)
      end

      free(handle)
      alloc(data, flags: flags)
    end

    # Returns *handle*'s slot to the intrusive free list (or calls `LibC.free`
    # for large allocations).
    @[AlwaysInline]
    def free(handle : ByteHandle) : Nil
      return if handle.ptr.null? || handle.len == 0_u32

      sc = handle.size_class
      if sc == LARGE_CLASS
        free_large(handle)
      else
        free_heads = @free_heads.to_unsafe
        handle.ptr.as(Pointer(Pointer(UInt8))).value = free_heads[sc]
        free_heads[sc] = handle.ptr
        @live_bytes &-= SIZE_CLASSES.to_unsafe[sc].to_i64
      end
    end

    # Releases all slabs and large allocations back to the OS immediately.
    def reset! : Nil
      @slabs.each { |ptr| LibC.free(ptr.as(Void*)) }
      @slabs.clear
      @large_allocs.each { |ptr| LibC.free(ptr.as(Void*)) }
      @large_allocs.clear
      NUM_CLASSES.times do |i|
        @free_heads[i] = Pointer(UInt8).null
        @slots[i] = 0
        @fresh_slots[i] = 0
      end
      @live_bytes = 0_i64
      @slab_count = 0
    end

    def finalize
      reset!
    end

    # O(1) bit-math size-class lookup using `leading_zeros_count` (0 loops).
    # Maps `1..32 -> 0`, `33..48 -> 1`, `49..64 -> 2`, ..., `6145..8192 -> 16`, `> 8192 -> LARGE_CLASS`.
    @[AlwaysInline]
    def class_for(len : Int32) : UInt8
      return 0_u8 if len <= 32
      return LARGE_CLASS if len > 8192
      x = (len &- 1).to_u32!
      msb = 31 &- x.leading_zeros_count
      half = ((x >> (msb &- 1)) & 1_u32).to_i32!
      (((msb &- 5) << 1) &+ 1 &+ half).to_u8!
    end

    @[AlwaysInline]
    private def pop_slot(sc : UInt8) : Pointer(UInt8)
      slot_size = SIZE_CLASSES.to_unsafe[sc]
      free_heads = @free_heads.to_unsafe
      head = free_heads[sc]
      unless head.null?
        free_heads[sc] = head.as(Pointer(Pointer(UInt8))).value
        @live_bytes &+= slot_size.to_i64
        return head
      end
      fresh_slots = @fresh_slots.to_unsafe
      allocate_slab!(sc) if fresh_slots[sc] == 0
      fresh = @fresh.to_unsafe
      slot = fresh[sc]
      fresh[sc] = slot + slot_size
      fresh_slots[sc] &-= 1
      @live_bytes &+= slot_size.to_i64
      slot
    end

    private def alloc_large(len : Int32) : Pointer(UInt8)
      raw = LibC.malloc(len.to_u64).as(Pointer(UInt8))
      raise OutOfMemoryError.new("Out of off-heap memory (requested #{len} bytes)") if raw.null?
      @large_allocs << raw
      @live_bytes &+= len.to_i64
      raw
    end

    private def free_large(handle : ByteHandle) : Nil
      if @large_allocs.delete(handle.ptr)
        @live_bytes = Math.max(0_i64, @live_bytes - handle.len.to_i64)
        LibC.free(handle.ptr.as(Void*))
      end
    end

    private def allocate_slab!(sc : UInt8) : Nil
      slot_size = SIZE_CLASSES.to_unsafe[sc]
      num_slots = (@slots.to_unsafe[sc] // 4).clamp(MIN_SLOTS, MAX_SLAB_BYTES // slot_size)
      raw = LibC.malloc((num_slots * slot_size).to_u64).as(Pointer(UInt8))
      raise OutOfMemoryError.new("Out of off-heap slab memory") if raw.null?
      @slots.to_unsafe[sc] &+= num_slots
      @slabs << raw
      @slab_count &+= 1
      @fresh.to_unsafe[sc] = raw
      @fresh_slots.to_unsafe[sc] = num_slots
    end
  end
end
