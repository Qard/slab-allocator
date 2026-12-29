# slab-allocator

Zero-dependency, pure-Crystal slab allocator built to eliminate Boehm GC mark-scan pauses in caches, servers, and storage engines.

## Features

- **`SlabAllocator::BytePool`** — Memcached-style multi-size-class (32 B–8 KiB + large fallback) off-heap byte allocator backed by `LibC.malloc` slabs, intrusive `O(1)` free lists (zero GC nodes), lazy slab carving (up to 256 KiB per slab), and in-place `#replace` slot reuse.
- **`SlabAllocator::TypedPool(T)`** — Fixed-size `O(1)` slab pool for concrete Crystal value types (`struct` or primitives). Inspects `T` at compile time:
  - Plain-old-data (GC-pointer-free) types live in `LibC.malloc` slabs (`off_heap? == true`), completely invisible to Boehm GC.
  - Structs containing GC-managed references (`String`, `Array`, etc.) automatically use GC-traced slabs (`off_heap? == false`) so references stay memory-safe while preserving `O(1)` pooling and cache locality.

## Installation

Add `slab-allocator` to your `shard.yml`:

```yaml
dependencies:
  slab-allocator:
    github: Qard/slab-allocator
    version: ~> 1.0
```

## Usage

```crystal
require "slab-allocator"

# 1. Off-heap byte payloads (e.g. cached strings / blobs)
pool = SlabAllocator::BytePool.new
handle = pool.alloc_string("hello world", flags: 1_u8)
handle.to_bytes_view # => zero-copy Bytes view
handle = pool.replace(handle, "updated!".to_slice) # reuses slot in place
pool.free(handle)

# 2. Concrete value types (POD structs live 100% off-heap)
record Point, x : Float64, y : Float64

points = SlabAllocator::TypedPool(Point).new
SlabAllocator::TypedPool(Point).off_heap? # => true
ph = points.alloc(Point.new(1.0, 2.0))
ph.update { |p| Point.new(p.x + 1.0, p.y) }
points.free(ph)
```

## License

MIT — see [LICENSE](LICENSE).
