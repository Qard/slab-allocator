require "./spec_helper"

private record PodPoint, x : Float64, y : Float64, tag : UInt32
private record ManagedRecord, name : String, count : Int64

describe SlabAllocator::BytePool do
  it "allocates, reads zero-copy views, replaces in place, and frees across size classes" do
    pool = SlabAllocator::BytePool.new
    pool.live_bytes.should eq 0_i64

    h1 = pool.alloc_string("hello", flags: 1_u8)
    h1.flags.should eq 1_u8
    h1.to_string.should eq "hello"
    h1.to_bytes_view.should eq "hello".to_slice
    h1.size_class.should eq 0_u8
    pool.live_bytes.should eq 32_i64

    # In-place replacement within same size class reuses the exact same pointer
    old_ptr = h1.ptr
    h2 = pool.replace(h1, "world!".to_slice)
    h2.ptr.should eq old_ptr
    h2.to_string.should eq "world!"
    h2.flags.should eq 1_u8
    pool.live_bytes.should eq 32_i64

    # Larger replacement moves to a bigger size class and frees the old slot
    big_str = "a" * 100
    h3 = pool.replace(h2, big_str.to_slice)
    h3.ptr.should_not eq old_ptr
    h3.to_string.should eq big_str
    pool.live_bytes.should eq 128_i64

    # Freed slot from class 0 is immediately reused
    h4 = pool.alloc_string("reused")
    h4.ptr.should eq old_ptr
    h4.to_string.should eq "reused"

    # Large (> 8 KiB) fallback allocation + free
    huge = Bytes.new(16_384) { |i| (i & 0xFF).to_u8 }
    h_large = pool.alloc(huge)
    h_large.size_class.should eq SlabAllocator::BytePool::LARGE_CLASS
    h_large.to_bytes_view.should eq huge
    pool.free(h_large)

    pool.free(h3)
    pool.free(h4)
    pool.live_bytes.should eq 0_i64
    pool.reset!
    pool.slab_count.should eq 0
  end

  it "maps every byte length 1..8193 to the exact smallest size class via O(1) clz" do
    pool = SlabAllocator::BytePool.new
    classes = SlabAllocator::BytePool::SIZE_CLASSES
    (1..8193).each do |len|
      expected = SlabAllocator::BytePool::LARGE_CLASS
      classes.each_with_index do |slot_size, idx|
        if len <= slot_size
          expected = idx.to_u8
          break
        end
      end
      pool.class_for(len).should eq expected
    end
  end

  it "handles empty slices cleanly" do
    pool = SlabAllocator::BytePool.new
    h = pool.alloc(Bytes.empty, flags: 2_u8)
    h.empty?.should be_true
    h.to_bytes_view.should eq Bytes.empty
    h.to_string.should eq ""
    h.reserved_bytes.should eq 0_i64
    pool.free(h)
    pool.live_bytes.should eq 0_i64
  end
end

describe SlabAllocator::TypedPool do
  it "allocates POD structs off-heap with intrusive O(1) free-list reuse" do
    SlabAllocator::TypedPool(PodPoint).off_heap?.should be_true
    pool = SlabAllocator::TypedPool(PodPoint).new

    handles = Array(SlabAllocator::TypedHandle(PodPoint)).new(100) do |i|
      pool.alloc(PodPoint.new(i.to_f64, i.to_f64 * 2.0, i.to_u32))
    end
    pool.live_count.should eq 100_i64

    handles.each_with_index do |handle, i|
      handle.value.should eq PodPoint.new(i.to_f64, i.to_f64 * 2.0, i.to_u32)
    end

    # In-place mutation
    handles[0].update { |point| PodPoint.new(point.x + 10.0, point.y, point.tag) }
    handles[0].value.x.should eq 10.0

    # Free and confirm exact slot reuse
    freed_ptr = handles[5].ptr
    pool.free(handles[5])
    reused = pool.alloc(PodPoint.new(99.0, 99.0, 99_u32))
    reused.ptr.should eq freed_ptr
    reused.value.tag.should eq 99_u32

    pool.reset!
    pool.live_count.should eq 0_i64
    pool.slab_count.should eq 0
  end

  it "automatically uses GC-traced slabs for structs holding managed references" do
    SlabAllocator::TypedPool(ManagedRecord).off_heap?.should be_false
    pool = SlabAllocator::TypedPool(ManagedRecord).new

    handles = Array(SlabAllocator::TypedHandle(ManagedRecord)).new(64) do |i|
      pool.alloc(ManagedRecord.new("item-#{i}", i.to_i64))
    end
    GC.collect
    handles.each_with_index do |handle, i|
      handle.value.name.should eq "item-#{i}"
      handle.value.count.should eq i.to_i64
    end

    handles.each { |handle| pool.free(handle) }
    pool.live_count.should eq 0_i64
  end
end
