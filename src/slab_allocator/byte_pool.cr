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
    def reserved_bytes : Int64
      return 0_i64 if @len == 0_u32
      @size_class == BytePool::LARGE_CLASS ? @len.to_i64 + BytePool::LARGE_OVERHEAD : BytePool::SIZE_CLASSES[@size_class].to_i64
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
  # - 17 geometric size classes from 32 B to 8 KiB, plus direct `LibC.malloc`
  #   fallback for payloads > 8 KiB.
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

    # Allocates an off-heap slot, copies *data* into it, and returns its `ByteHandle`.
    def alloc(data : Bytes, flags : UInt8 = 0_u8) : ByteHandle
      len = data.bytesize
      if len == 0
        return ByteHandle.new(Pointer(UInt8).null, 0_u32, 0_u8, flags)
      end

      sc = class_for(len)
      ptr = if sc == LARGE_CLASS
              raw = LibC.malloc(len.to_u64).as(Pointer(UInt8))
              raise OutOfMemoryError.new("Out of off-heap memory (requested #{len} bytes)") if raw.null?
              @large_allocs << raw
              @live_bytes += len.to_i64
              raw
            else
              pop_slot(sc)
            end

      data.copy_to(ptr, len)
      ByteHandle.new(ptr, len.to_u32, sc, flags)
    end

    # Convenience helper that allocates a UTF-8 string's bytes off-heap.
    @[AlwaysInline]
    def alloc_string(str : String, flags : UInt8 = 0_u8) : ByteHandle
      alloc(str.to_slice, flags: flags)
    end

    # Replaces *handle*'s contents with *data*. Reuses the existing slab slot
    # in place whenever *data* fits the same size class, avoiding free/alloc churn.
    def replace(handle : ByteHandle, data : Bytes, flags : UInt8 = handle.flags) : ByteHandle
      len = data.bytesize
      if len == 0
        free(handle)
        return ByteHandle.new(Pointer(UInt8).null, 0_u32, 0_u8, flags)
      end

      sc = class_for(len)
      if handle.len > 0_u32 && handle.size_class == sc && sc != LARGE_CLASS
        data.copy_to(handle.ptr, len)
        return ByteHandle.new(handle.ptr, len.to_u32, sc, flags)
      end

      free(handle)
      alloc(data, flags: flags)
    end

    # Returns *handle*'s slot to the intrusive free list (or calls `LibC.free`
    # for large allocations).
    def free(handle : ByteHandle) : Nil
      return if handle.ptr.null? || handle.len == 0_u32

      if handle.size_class == LARGE_CLASS
        if @large_allocs.delete(handle.ptr)
          @live_bytes = Math.max(0_i64, @live_bytes - handle.len.to_i64)
          LibC.free(handle.ptr.as(Void*))
        end
      else
        sc = handle.size_class
        handle.ptr.as(Pointer(Pointer(UInt8))).value = @free_heads[sc]
        @free_heads[sc] = handle.ptr
        @live_bytes = Math.max(0_i64, @live_bytes - SIZE_CLASSES[sc].to_i64)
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

    # Returns the size-class index (`0...NUM_CLASSES`) or `LARGE_CLASS` for *len* bytes.
    @[AlwaysInline]
    def class_for(len : Int32) : UInt8
      NUM_CLASSES.times do |i|
        return i.to_u8 if len <= SIZE_CLASSES[i]
      end
      LARGE_CLASS
    end

    private def pop_slot(sc : UInt8) : Pointer(UInt8)
      head = @free_heads[sc]
      unless head.null?
        @free_heads[sc] = head.as(Pointer(Pointer(UInt8))).value
        @live_bytes += SIZE_CLASSES[sc].to_i64
        return head
      end
      allocate_slab!(sc) if @fresh_slots[sc] == 0
      slot = @fresh[sc]
      @fresh[sc] = slot + SIZE_CLASSES[sc]
      @fresh_slots[sc] -= 1
      @live_bytes += SIZE_CLASSES[sc].to_i64
      slot
    end

    private def allocate_slab!(sc : UInt8) : Nil
      slot_size = SIZE_CLASSES[sc]
      num_slots = (@slots[sc] // 4).clamp(MIN_SLOTS, MAX_SLAB_BYTES // slot_size)
      raw = LibC.malloc((num_slots * slot_size).to_u64).as(Pointer(UInt8))
      raise OutOfMemoryError.new("Out of off-heap slab memory") if raw.null?
      @slots[sc] += num_slots
      @slabs << raw
      @slab_count += 1
      @fresh[sc] = raw
      @fresh_slots[sc] = num_slots
    end
  end
end
