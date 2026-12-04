require "../spec_helper"

# The tables Mica computes at program start live in static storage, filled
# in place: neither a copy of a large StaticArray nor an object in the
# collector's heap (scripts/check_static_array_constants.cr).
private def in_collector_heap?(pointer : Pointer) : Bool
  GC.is_heap_ptr(pointer.as(Void*))
end

describe "Mica's startup tables" do
  it "keeps the CRC-32 tables outside the collector's heap" do
    in_collector_heap?(Mica::Deflate::CRC32::TABLES.to_unsafe).should be_false
    Mica::Deflate::CRC32::TABLES.size.should eq(2048)
    Mica::Deflate::CRC32::TABLES[1].should eq(0x77073096_u32)
  end

  it "keeps Brotli's log2 table outside the collector's heap" do
    in_collector_heap?(Mica::Brotli::Encode::LOG2_TABLE.to_unsafe).should be_false
    Mica::Brotli::Encode::LOG2_TABLE[0].should eq(0.0)
    Mica::Brotli::Encode::LOG2_TABLE[128].should eq(7.0)
  end

  it "keeps the fixed DEFLATE symbol tables outside the collector's heap" do
    in_collector_heap?(Mica::Deflate::BlockWriter::FIXED_TABLES).should be_false
  end
end
