# Zero-dependency, pure-Crystal slab allocator designed to eliminate Boehm GC
# mark-scan overhead for high-throughput caches, servers, and storage engines:
#
# - `SlabAllocator::BytePool` — Memcached-style multi-size-class (32 B–8 KiB +
#   large fallback) off-heap byte allocator backed by `LibC.malloc` slabs,
#   intrusive `O(1)` free lists, lazy slab carving, and in-place `#replace`.
# - `SlabAllocator::TypedPool(T)` — Fixed-size `O(1)` slab pool for concrete
#   Crystal value types (`struct`/primitives). Automatically uses off-heap
#   `LibC.malloc` slabs for plain-old-data (GC-pointer-free) types and GC-traced
#   slabs when `T` embeds managed references (`String`, `Array`, etc.), keeping
#   memory safety enforced at compile time.
#
# ```
# require "slab-allocator"
#
# bytes_pool = SlabAllocator::BytePool.new
# handle = bytes_pool.alloc_string("hello world")
# handle.to_bytes_view # => Bytes for "hello world" (zero copy)
# bytes_pool.free(handle)
#
# record Point, x : Float64, y : Float64
# points = SlabAllocator::TypedPool(Point).new
# ph = points.alloc(Point.new(1.0, 2.0))
# ph.value # => Point(@x=1.0, @y=2.0)
# points.free(ph)
# ```
module SlabAllocator
  # Current shard version.
  VERSION = "1.0.0"

  # Raised when an off-heap allocation fails (out of memory).
  class OutOfMemoryError < Exception
  end
end

require "./slab_allocator/byte_pool"
require "./slab_allocator/typed_pool"
