require "../src/slab-allocator"

record Point, x : Float64, y : Float64, id : Int64

n = 500_000
payload = "sessions.550e8400-e29b-41d4-a716-446655440000".to_slice

bp = SlabAllocator::BytePool.new
handles = Array(SlabAllocator::ByteHandle).new(n)

t0 = Time.instant
n.times { handles << bp.alloc(payload) }
alloc_ms = (Time.instant - t0).total_milliseconds

t1 = Time.instant
handles.each { |handle| bp.free(handle) }
free_ms = (Time.instant - t1).total_milliseconds
bp.reset!

tp = SlabAllocator::TypedPool(Point).new
thandles = Array(SlabAllocator::TypedHandle(Point)).new(n)
t2 = Time.instant
n.times { |i| thandles << tp.alloc(Point.new(i.to_f64, i.to_f64, i.to_i64)) }
talloc_ms = (Time.instant - t2).total_milliseconds

t3 = Time.instant
thandles.each { |handle| tp.free(handle) }
tfree_ms = (Time.instant - t3).total_milliseconds
tp.reset!

printf "BytePool  alloc %d (45B): %7.2f ms (%6.1f M/s) | free: %6.2f ms (%6.1f M/s)\n",
  n, alloc_ms, n / (alloc_ms * 1000.0), free_ms, n / (free_ms * 1000.0)
printf "TypedPool alloc %d (24B): %7.2f ms (%6.1f M/s) | free: %6.2f ms (%6.1f M/s)\n",
  n, talloc_ms, n / (talloc_ms * 1000.0), tfree_ms, n / (tfree_ms * 1000.0)
