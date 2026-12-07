require "../spec_helper"

# The validation table is private; this reads it the way `Core::UTF8` does.
module Mica::Core::UTF8
  def self.validation_table_for_spec : Slice(UInt64)
    VALIDATION_TABLE
  end
end

# The tables Mica computes at program start live in static storage, filled
# in place and read through read-only slices: neither a copy of a large
# StaticArray, nor an object in the collector's heap, nor writable by a
# caller (scripts/check_static_array_constants.cr).
private def in_collector_heap?(pointer : Pointer) : Bool
  GC.is_heap_ptr(pointer.as(Void*))
end

describe "Mica's startup tables" do
  it "keeps the CRC-32 tables outside the collector's heap and read-only" do
    tables = Mica::Deflate::CRC32::TABLES
    in_collector_heap?(tables.to_unsafe).should be_false
    tables.read_only?.should be_true
    tables.size.should eq(2048)
    tables[1].should eq(0x77073096_u32)
    expect_raises(Exception, "Can't write to read-only Slice") { tables[1] = 0_u32 }
    Mica::Deflate::CRC32.update(0_u32, "123456789".to_slice).should eq(0xCBF43926_u32)
  end

  it "keeps the UTF-8 validation table outside the collector's heap and read-only" do
    table = Mica::Core::UTF8.validation_table_for_spec
    in_collector_heap?(table.to_unsafe).should be_false
    table.read_only?.should be_true
    table.size.should eq(256)
  end

  it "keeps Brotli's log2 table outside the collector's heap and read-only" do
    table = Mica::Brotli::Encode::LOG2_TABLE
    in_collector_heap?(table.to_unsafe).should be_false
    table.read_only?.should be_true
    table[0].should eq(0.0)
    table[128].should eq(7.0)
  end

  it "keeps the fixed DEFLATE symbol tables outside the collector's heap and read-only" do
    tables = Mica::Deflate::BlockWriter::FIXED_TABLES
    in_collector_heap?(tables.to_unsafe).should be_false
    tables.read_only?.should be_true
    tables.size.should eq(1)
  end
end
