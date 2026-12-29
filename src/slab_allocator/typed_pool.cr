module SlabAllocator
  # Value-type handle (8 bytes) referencing a single typed slot inside a
  # `SlabAllocator::TypedPool(T)`.
  struct TypedHandle(T)
    getter ptr : Pointer(T)

    def initialize(@ptr : Pointer(T))
    end

    def null? : Bool
      @ptr.null?
    end

    # Reads the stored value from the slab slot.
    @[AlwaysInline]
    def value : T
      @ptr.value
    end

    # Overwrites the stored value in place.
    @[AlwaysInline]
    def value=(val : T) : T
      @ptr.value = val
    end

    # Mutates the stored value in place by yielding the current value and writing
    # back the block's return value.
    @[AlwaysInline]
    def update(& : T -> T) : T
      @ptr.value = yield @ptr.value
    end

    # Raw pointer to the slot for zero-copy FFI or field access.
    @[AlwaysInline]
    def to_unsafe : Pointer(T)
      @ptr
    end
  end

  # Fixed-size `O(1)` slab pool for concrete Crystal value types (`struct` or
  # primitive types).
  #
  # Automatically inspects `T` at compile time for GC-managed pointers:
  # - **Plain-old-data (POD) value types** (primitives, `Enum`, `Time`, `Pointer`,
  #   `StaticArray`/`Tuple`/`Struct` with only POD fields): slabs are allocated
  #   via `LibC.malloc` (`off_heap? == true`), completely invisible to Boehm GC.
  # - **Value types containing GC references** (e.g. a `struct` with a `String`
  #   or `Array` field): slabs are allocated via `GC.malloc` (`off_heap? == false`)
  #   so Boehm GC still traces embedded references safely while keeping `O(1)`
  #   intrusive free-list pooling and contiguous cache-local layout.
  class TypedPool(T)
    MAX_SLAB_BYTES = 256 * 1024
    MIN_SLOTS      = 16

    # Compile-time check: returns `true` when `T` contains no GC-managed references
    # and can safely live in `LibC.malloc` off-heap slabs.
    def self.off_heap? : Bool
      {% if T < Reference %}
        {% raise "SlabAllocator::TypedPool(T) requires a value type (struct or primitive), got #{T}" %}
      {% elsif T.union? %}
        {% off = true %}
        {% for u in T.union_types %}
          {% if u < Reference %}
            {% off = false %}
          {% elsif u < Struct && u != Time && u != Time::Span %}
            {% for ivar in u.instance_vars %}
              {% if ivar.type < Reference %}
                {% off = false %}
              {% elsif ivar.type.union? %}
                {% for ut in ivar.type.union_types %}
                  {% if ut < Reference %}
                    {% off = false %}
                  {% end %}
                {% end %}
              {% end %}
            {% end %}
          {% end %}
        {% end %}
        {{ off }}
      {% elsif T < Struct && T != Time && T != Time::Span %}
        {% off = true %}
        {% for ivar in T.instance_vars %}
          {% if ivar.type < Reference %}
            {% off = false %}
          {% elsif ivar.type.union? %}
            {% for ut in ivar.type.union_types %}
              {% if ut < Reference %}
                {% off = false %}
              {% end %}
            {% end %}
          {% elsif ivar.type < Struct && ivar.type != Time && ivar.type != Time::Span %}
            {% for sub in ivar.type.instance_vars %}
              {% if sub.type < Reference %}
                {% off = false %}
              {% end %}
            {% end %}
          {% end %}
        {% end %}
        {{ off }}
      {% else %}
        true
      {% end %}
    end

    # Byte stride between adjacent slots, aligned to both `alignof(T)` and pointer size.
    def self.slot_stride : Int32
      raw = Math.max(sizeof(T), sizeof(Pointer(Void)))
      align = Math.max(alignof(T), alignof(Pointer(Void)))
      ((raw + align - 1) // align) * align
    end

    getter live_count : Int64 = 0_i64
    getter slab_count : Int32 = 0

    @stride : Int32
    @free_head : Pointer(UInt8) = Pointer(UInt8).null
    @slots : Int32 = 0
    @fresh : Pointer(UInt8) = Pointer(UInt8).null
    @fresh_slots : Int32 = 0
    @slabs = Array(Pointer(UInt8)).new

    def initialize
      @stride = TypedPool(T).slot_stride
    end

    def off_heap? : Bool
      TypedPool(T).off_heap?
    end

    def live_bytes : Int64
      @live_count * @stride.to_i64
    end

    # Allocates a slot initialized with *value* and returns its `TypedHandle(T)`.
    @[AlwaysInline]
    def alloc(value : T) : TypedHandle(T)
      slot = pop_slot.as(Pointer(T))
      slot.value = value
      TypedHandle(T).new(slot)
    end

    # Allocates a zero-initialized slot and returns its `TypedHandle(T)`.
    @[AlwaysInline]
    def alloc_zeroed : TypedHandle(T)
      raw = pop_slot
      Intrinsics.memset(raw.as(Void*), 0_u8, sizeof(T).to_u64, false)
      TypedHandle(T).new(raw.as(Pointer(T)))
    end

    # Returns *handle*'s slot to the intrusive free list.
    @[AlwaysInline]
    def free(handle : TypedHandle(T)) : Nil
      raw = handle.ptr.as(Pointer(UInt8))
      return if raw.null?

      # Clear GC-traced slots so freed structs don't keep references alive.
      unless TypedPool(T).off_heap?
        Intrinsics.memset(raw.as(Void*), 0_u8, @stride.to_u64, false)
      end

      raw.as(Pointer(Pointer(UInt8))).value = @free_head
      @free_head = raw
      @live_count = Math.max(0_i64, @live_count - 1_i64)
    end

    # Releases all slabs back to the OS (for off-heap pools) or clears references.
    def reset! : Nil
      if TypedPool(T).off_heap?
        @slabs.each { |ptr| LibC.free(ptr.as(Void*)) }
      end
      @slabs.clear
      @free_head = Pointer(UInt8).null
      @slots = 0
      @fresh = Pointer(UInt8).null
      @fresh_slots = 0
      @live_count = 0_i64
      @slab_count = 0
    end

    def finalize
      reset! if TypedPool(T).off_heap?
    end

    private def pop_slot : Pointer(UInt8)
      head = @free_head
      unless head.null?
        @free_head = head.as(Pointer(Pointer(UInt8))).value
        @live_count += 1_i64
        return head
      end
      allocate_slab! if @fresh_slots == 0
      slot = @fresh
      @fresh = slot + @stride
      @fresh_slots -= 1
      @live_count += 1_i64
      slot
    end

    private def allocate_slab! : Nil
      max_slots = Math.max(MIN_SLOTS, MAX_SLAB_BYTES // @stride)
      num_slots = (@slots // 4).clamp(MIN_SLOTS, max_slots)
      bytes = (num_slots * @stride).to_u64

      raw = if TypedPool(T).off_heap?
              ptr = LibC.malloc(bytes).as(Pointer(UInt8))
              raise OutOfMemoryError.new("Out of off-heap typed slab memory") if ptr.null?
              ptr
            else
              # Must use `GC.malloc` (scanned), NOT `Pointer(UInt8).malloc` (`GC.malloc_atomic`),
              # so Boehm GC traces managed references embedded inside `T`.
              GC.malloc(bytes).as(Pointer(UInt8))
            end

      @slots += num_slots
      @slabs << raw
      @slab_count += 1
      @fresh = raw
      @fresh_slots = num_slots
    end
  end
end
