require "./support"

# Boundary tables for the HPACK decoder's and encoder's limits: each limit's smallest and
# largest accepted value, and one step outside each refused with the exact
# error class and message (RFC 7541 sections 4.2, 4.4, 5.1, 5.2, 6.1, 6.2.2
# and 7.4; RFC 9113 section 6.5.2).

private alias Header = Mica::HPACK::Header
private alias Limits = Mica::HPACK::DecodeLimits
private alias Decoder = Mica::HPACK::Decoder

private def boundary_integer(pattern : UInt8, prefix : Int32, value : Int64) : Bytes
  io = IO::Memory.new
  Mica::HPACK::PrefixInteger.encode(io, pattern, prefix, value)
  io.to_slice
end

# A literal with incremental indexing and a new, raw name and value.
private def boundary_literal(name : String, value : String) : Bytes
  io = IO::Memory.new
  io.write_byte(0x40_u8)
  Mica::HPACK::PrefixInteger.encode(io, 0x00_u8, 7, name.bytesize.to_i64)
  io << name
  Mica::HPACK::PrefixInteger.encode(io, 0x00_u8, 7, value.bytesize.to_i64)
  io << value
  io.to_slice
end

# A literal without indexing (RFC 7541 6.2.2) naming static entry
# *name_index*, with a raw *value*.
private def literal_without_indexing(name_index : Int64, value : String) : Bytes
  io = IO::Memory.new
  Mica::HPACK::PrefixInteger.encode(io, 0x00_u8, 4, name_index)
  Mica::HPACK::PrefixInteger.encode(io, 0x00_u8, 7, value.bytesize.to_i64)
  io << value
  io.to_slice
end

private def size_update(size : Int64) : Bytes
  boundary_integer(0x20_u8, 5, size)
end

describe Mica::HPACK::Decoder do
  describe "#decode" do
    context "with max_header_block_bytes (RFC 7541 7.4)" do
      it_satisfies "HPACK-LIMIT-header-block", "accepts a block of exactly the limit and refuses one byte more, at 0 and at 100" do
        Decoder.new(limits: Limits.custom(max_header_block_bytes: 0)).decode(Bytes.empty).should eq [] of Header

        error = expect_raises(Mica::HPACK::DecodeLimitError,
          "Header block of 1 bytes is over max_header_block_bytes (0) (byte 0)") do
          Decoder.new(limits: Limits.custom(max_header_block_bytes: 0)).decode(Bytes[0x82])
        end
        error.limit.should eq "max_header_block_bytes"
        error.table_intact?.should be_false

        Decoder.new(limits: Limits.custom(max_header_block_bytes: 100)).decode(Bytes.new(100, 0x82_u8)).size.should eq 100

        decoder = Decoder.new(limits: Limits.custom(max_header_block_bytes: 100))
        error = expect_raises(Mica::HPACK::DecodeLimitError,
          "Header block of 101 bytes is over max_header_block_bytes (100) (byte 0)") do
          decoder.decode(Bytes.new(101, 0x82_u8))
        end
        error.limit.should eq "max_header_block_bytes"
        error.table_intact?.should be_false
        expect_raises(Mica::HPACK::DecodingError, "The decoder failed on an earlier block (byte 0)") do
          decoder.decode(Bytes[0x82])
        end
      end

      it_satisfies "HPACK-LIMIT-header-block", "refuses a negative max_header_block_bytes" do
        Limits.custom(max_header_block_bytes: 0).max_header_block_bytes.should eq 0
        expect_raises(ArgumentError, "max_header_block_bytes must not be negative") do
          Limits.custom(max_header_block_bytes: -1)
        end
      end
    end

    context "with max_header_list_bytes (RFC 9113 6.5.2)" do
      it_satisfies "HPACK-LIMIT-header-list", "accepts an empty list at a limit of 0 and refuses the smallest field" do
        Decoder.new(limits: Limits.custom(max_header_list_bytes: 0)).decode(Bytes.empty).should eq [] of Header

        decoder = Decoder.new(limits: Limits.custom(max_header_list_bytes: 0))
        error = expect_raises(Mica::HPACK::DecodeLimitError,
          "Header list of 32 bytes is over max_header_list_bytes (0) (byte 0)") do
          decoder.decode(boundary_literal("", ""))
        end
        error.limit.should eq "max_header_list_bytes"
        error.table_intact?.should be_true
      end

      it_satisfies "HPACK-LIMIT-header-list", "accepts a list of exactly the limit and refuses one byte more, keeping the table" do
        limits = Limits.custom(max_header_list_bytes: 100)
        Decoder.new(limits: limits).decode(boundary_literal("a" * 34, "b" * 34))
          .should eq [Header.new("a" * 34, "b" * 34)]
        # Two fields of 50 bytes each.
        two_fields = IO::Memory.new
        two_fields.write(boundary_literal("a" * 9, "b" * 9))
        two_fields.write(boundary_literal("c" * 9, "d" * 9))
        Decoder.new(limits: limits).decode(two_fields.to_slice)
          .should eq [Header.new("a" * 9, "b" * 9), Header.new("c" * 9, "d" * 9)]

        decoder = Decoder.new(limits: limits)
        error = expect_raises(Mica::HPACK::DecodeLimitError,
          "Header list of 101 bytes is over max_header_list_bytes (100) (byte 0)") do
          decoder.decode(boundary_literal("a" * 34, "b" * 35))
        end
        error.limit.should eq "max_header_list_bytes"
        error.table_intact?.should be_true
        # The over-limit field still entered the table, as the peer's did.
        decoder.decode(Bytes[0x82]).should eq [Header.new(":method", "GET")]
        decoder.table_size.should eq 101
      end

      it_satisfies "HPACK-LIMIT-header-list", "refuses a negative max_header_list_bytes" do
        expect_raises(ArgumentError, "max_header_list_bytes must not be negative") do
          Limits.custom(max_header_list_bytes: -1)
        end
      end
    end

    context "with the work budget (RFC 7541 7.4)" do
      # Each 0x82 (:method GET, entry size 42) costs one operation for its
      # byte and 42 for the decoded field: ten cost 430.
      ten_fields = Bytes.new(10, 0x82_u8)

      it_satisfies "HPACK-LIMIT-work", "accepts work of exactly base_work and refuses one operation more" do
        Decoder.new(limits: Limits.custom(work_per_unit: 0_i64, base_work: 0_i64)).decode(Bytes.empty)
          .should eq [] of Header
        expect_raises(Mica::WorkBudgetExceededError,
          "Work budget exhausted: 1 operations for 1 units of input (allowance 0) (byte 0)") do
          Decoder.new(limits: Limits.custom(work_per_unit: 0_i64, base_work: 0_i64)).decode(Bytes[0x82])
        end

        Decoder.new(limits: Limits.custom(work_per_unit: 0_i64, base_work: 430_i64)).decode(ten_fields).size.should eq 10

        decoder = Decoder.new(limits: Limits.custom(work_per_unit: 0_i64, base_work: 429_i64))
        error = expect_raises(Mica::WorkBudgetExceededError,
          "Work budget exhausted: 430 operations for 10 units of input (allowance 429) (byte 9)") do
          decoder.decode(ten_fields)
        end
        error.operations.should eq 430
        error.allowance.should eq 429
        expect_raises(Mica::HPACK::DecodingError, "The decoder failed on an earlier block (byte 0)") do
          decoder.decode(Bytes[0x82])
        end
      end

      it_satisfies "HPACK-LIMIT-work", "grows the allowance by work_per_unit for each block byte" do
        # 10 bytes at 43 per byte allow exactly 430 operations.
        Decoder.new(limits: Limits.custom(work_per_unit: 43_i64, base_work: 0_i64)).decode(ten_fields).size.should eq 10
        expect_raises(Mica::WorkBudgetExceededError,
          "Work budget exhausted: 430 operations for 10 units of input (allowance 420) (byte 9)") do
          Decoder.new(limits: Limits.custom(work_per_unit: 42_i64, base_work: 0_i64)).decode(ten_fields)
        end
      end

      it_satisfies "HPACK-LIMIT-work", "caps the allowance at work_ceiling" do
        Decoder.new(limits: Limits.custom(work_per_unit: 64_i64, base_work: 100_000_i64, work_ceiling: 430_i64))
          .decode(ten_fields).size.should eq 10
        expect_raises(Mica::WorkBudgetExceededError,
          "Work budget exhausted: 430 operations for 10 units of input (allowance 429) (byte 9)") do
          Decoder.new(limits: Limits.custom(work_per_unit: 64_i64, base_work: 100_000_i64, work_ceiling: 429_i64))
            .decode(ten_fields)
        end
      end

      it_satisfies "HPACK-LIMIT-work", "accepts 0 and refuses a negative value for each work limit" do
        zero = Limits.custom(work_per_unit: 0_i64, base_work: 0_i64, work_ceiling: 0_i64)
        {zero.work_per_unit, zero.base_work, zero.work_ceiling}.should eq({0_i64, 0_i64, 0_i64})
        expect_raises(ArgumentError, "work_per_unit must not be negative") { Limits.custom(work_per_unit: -1_i64) }
        expect_raises(ArgumentError, "base_work must not be negative") { Limits.custom(base_work: -1_i64) }
        expect_raises(ArgumentError, "work_ceiling must not be negative") { Limits.custom(work_ceiling: -1_i64) }
      end
    end

    context "with a dynamic table size update (RFC 7541 4.2, 6.3)" do
      it_satisfies "HPACK-7541-4.2-size-update-bound", "accepts an update to the advertised maximum and refuses one byte more" do
        decoder = Decoder.new(limits: Limits::PUBLIC_SERVER)
        decoder.max_table_size = 0
        decoder.decode(size_update(0_i64)).should eq [] of Header
        decoder.table_capacity.should eq 0
        expect_raises(Mica::HPACK::TableSizeError,
          "Dynamic table size update to 1 is over the advertised maximum 0 (byte 0)") do
          decoder.decode(size_update(1_i64))
        end

        large = Limits.custom(max_table_bytes: 65_536)
        decoder = Decoder.new(limits: large, max_table_size: 65_536)
        decoder.decode(size_update(65_536_i64)).should eq [] of Header
        decoder.table_capacity.should eq 65_536
        expect_raises(Mica::HPACK::TableSizeError,
          "Dynamic table size update to 65537 is over the advertised maximum 65536 (byte 0)") do
          Decoder.new(limits: large, max_table_size: 65_536).decode(size_update(65_537_i64))
        end
      end

      it_satisfies "HPACK-7541-4.2-size-update-bound", "refuses an update past MAX_INTEGER as an integer overflow, not a crash" do
        expect_raises(Mica::HPACK::TableSizeError,
          "Dynamic table size update to 2147483647 is over the advertised maximum 4096 (byte 0)") do
          Decoder.new(limits: Limits::PUBLIC_SERVER).decode(size_update(Mica::HPACK::MAX_INTEGER))
        end
        expect_raises(Mica::HPACK::IntegerOverflowError, "Integer is over 2147483647 (byte 5)") do
          Decoder.new(limits: Limits::PUBLIC_SERVER).decode(size_update(Mica::HPACK::MAX_INTEGER + 1))
        end
      end
    end

    context "with an entry at the table capacity (RFC 7541 4.4)" do
      it_satisfies "HPACK-7541-4.4-eviction-on-add", "keeps the smallest entry at capacity 32 and empties the table at 31" do
        decoder = Decoder.new(limits: Limits::PUBLIC_SERVER, max_table_size: 32)
        decoder.decode(boundary_literal("", "")).should eq [Header.new("", "")]
        decoder.table_length.should eq 1
        decoder.table_size.should eq 32

        decoder = Decoder.new(limits: Limits::PUBLIC_SERVER, max_table_size: 31)
        decoder.decode(boundary_literal("", "")).should eq [Header.new("", "")]
        decoder.table_length.should eq 0
        decoder.table_size.should eq 0
      end

      it_satisfies "HPACK-7541-4.4-eviction-on-add", "keeps an entry of exactly the capacity and empties the table for one byte more" do
        decoder = Decoder.new(limits: Limits::PUBLIC_SERVER, max_table_size: 100)
        decoder.decode(boundary_literal("aaaa", "1111")) # 40 bytes
        decoder.decode(boundary_literal("a" * 34, "b" * 34)).should eq [Header.new("a" * 34, "b" * 34)]
        decoder.table_length.should eq 1
        decoder.table_size.should eq 100
        decoder.decode(Bytes[0xbe]).should eq [Header.new("a" * 34, "b" * 34)]

        decoder = Decoder.new(limits: Limits::PUBLIC_SERVER, max_table_size: 100)
        decoder.decode(boundary_literal("aaaa", "1111"))
        decoder.decode(boundary_literal("a" * 34, "b" * 35)).should eq [Header.new("a" * 34, "b" * 35)]
        decoder.table_length.should eq 0
        decoder.table_size.should eq 0
        expect_raises(Mica::HPACK::InvalidIndexError,
          "Index 62 is past the end of the tables (61 entries) (byte 0)") do
          decoder.decode(Bytes[0xbe])
        end
      end
    end
  end

  describe "#decode with the recent-literal ring (RFC 7541 6.2.2)" do
    context "at the boundary: a field of RECENT_LITERAL_MAX_BYTES and the RECENT_LITERAL_COUNT-th newest field" do
      it_satisfies "HPACK-API-recent-literals", "shares a repeated literal whose Header#size is exactly 256 bytes" do
        # :path (5 bytes) + 219 + 32 = 256.
        block = literal_without_indexing(4, "/" + "a" * 218)
        decoder = Decoder.new(limits: Limits::PUBLIC_SERVER)
        first = decoder.decode(block).first
        first.size.should eq 256
        decoder.decode(block).first.value.same?(first.value).should be_true
      end

      it_satisfies "HPACK-API-recent-literals", "still shares a field after 7 newer ones, with the ring full at 8" do
        decoder = Decoder.new(limits: Limits::PUBLIC_SERVER)
        first = decoder.decode(literal_without_indexing(4, "/first")).first
        7.times { |index| decoder.decode(literal_without_indexing(4, "/#{index}")) }
        decoder.@list_of_recent_literals.size.should eq 8
        decoder.decode(literal_without_indexing(4, "/first")).first.value.same?(first.value).should be_true
      end
    end

    context "just past the boundary: a field one byte over RECENT_LITERAL_MAX_BYTES and a ninth field" do
      it_satisfies "HPACK-API-recent-literals", "does not share a repeated literal whose Header#size is 257 bytes" do
        block = literal_without_indexing(4, "/" + "a" * 219)
        decoder = Decoder.new(limits: Limits::PUBLIC_SERVER)
        first = decoder.decode(block).first
        first.size.should eq 257
        decoder.decode(block).first.value.same?(first.value).should be_false
        decoder.@list_of_recent_literals.should be_empty
      end

      it_satisfies "HPACK-API-recent-literals", "forgets the oldest field when an 8th newer one arrives, and keeps the ring at 8" do
        decoder = Decoder.new(limits: Limits::PUBLIC_SERVER)
        first = decoder.decode(literal_without_indexing(4, "/first")).first
        8.times { |index| decoder.decode(literal_without_indexing(4, "/#{index}")) }
        decoder.@list_of_recent_literals.size.should eq 8
        decoder.@list_of_recent_literals.map(&.value).should_not contain("/first")
        decoder.decode(literal_without_indexing(4, "/first")).first.value.same?(first.value).should be_false
      end
    end
  end

  describe "#max_table_size=" do
    it_satisfies "HPACK-7541-4.2-size-update-required", "accepts 0 to max_table_bytes and refuses one step outside" do
      decoder = Decoder.new(limits: Limits::PUBLIC_SERVER)
      decoder.max_table_size = 0
      decoder.max_table_size.should eq 0
      expect_raises(Mica::HPACK::TableSizeError,
        "Expected a dynamic table size update at the start of the block (byte 0)") do
        decoder.decode(Bytes[0x82])
      end
      decoder = Decoder.new(limits: Limits::PUBLIC_SERVER)
      decoder.max_table_size = 0
      decoder.decode(Bytes[0x20, 0x82]).should eq [Header.new(":method", "GET")]

      decoder = Decoder.new(limits: Limits::PUBLIC_SERVER)
      decoder.max_table_size = 4_096
      decoder.decode(Bytes[0x82]).should eq [Header.new(":method", "GET")]

      expect_raises(ArgumentError, "max_table_size must be between 0 and 4096") { decoder.max_table_size = -1 }
      expect_raises(ArgumentError, "max_table_size must be between 0 and 4096") { decoder.max_table_size = 4_097 }
      decoder.max_table_size.should eq 4_096
    end
  end

  describe ".new" do
    it_satisfies "HPACK-7541-4.2-size-update-bound", "accepts max_table_size from 0 to the larger of max_table_bytes and 4,096" do
      large = Limits.custom(max_table_bytes: 65_536)
      Decoder.new(limits: large, max_table_size: 65_536).table_capacity.should eq 65_536
      expect_raises(ArgumentError, "max_table_size must be between 0 and 65536") do
        Decoder.new(limits: large, max_table_size: 65_537)
      end

      none = Limits.custom(max_table_bytes: 0)
      Decoder.new(limits: none, max_table_size: 4_096).table_capacity.should eq 4_096
      Decoder.new(limits: none, max_table_size: 0).table_capacity.should eq 0
      expect_raises(ArgumentError, "max_table_size must be between 0 and 4096") do
        Decoder.new(limits: none, max_table_size: 4_097)
      end
      expect_raises(ArgumentError, "max_table_size must be between 0 and 4096") do
        Decoder.new(limits: Limits::PUBLIC_SERVER, max_table_size: -1)
      end
    end

    it_satisfies "HPACK-7541-4.2-size-update-bound", "accepts max_table_bytes of 0 and refuses -1" do
      Limits.custom(max_table_bytes: 0).max_table_bytes.should eq 0
      expect_raises(ArgumentError, "max_table_bytes must not be negative") { Limits.custom(max_table_bytes: -1) }
    end
  end
end

describe Mica::HPACK::PrefixInteger do
  describe ".encode" do
    context "at the boundary: prefixes 1 and 8, values 0 and Int64::MAX" do
      it_satisfies "HPACK-7541-5.1-integer", "encodes with a 1-bit and an 8-bit prefix" do
        boundary_integer(0x00_u8, 1, 0_i64).should eq Bytes[0x00]
        boundary_integer(0x00_u8, 1, 1_i64).should eq Bytes[0x01, 0x00]
        boundary_integer(0x00_u8, 8, 254_i64).should eq Bytes[0xfe]
        boundary_integer(0x00_u8, 8, 255_i64).should eq Bytes[0xff, 0x00]
      end

      it_satisfies "HPACK-7541-5.1-integer", "encodes 0 in the first octet and Int64::MAX in nine continuation octets" do
        boundary_integer(0xe0_u8, 5, 0_i64).should eq Bytes[0xe0]
        boundary_integer(0x00_u8, 8, Int64::MAX).should eq Bytes[0xff, 0x80, 0xfe, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f]
        boundary_integer(0x00_u8, 1, Int64::MAX).should eq Bytes[0x01, 0xfe, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f]
      end
    end

    context "just past the boundary: prefixes 0 and 9, value -1" do
      it_satisfies "HPACK-7541-5.1-integer", "refuses a prefix of 0 and of 9 bits and writes nothing" do
        {0, 9}.each do |prefix|
          io = IO::Memory.new
          expect_raises(ArgumentError, "prefix must be between 1 and 8 bits") do
            Mica::HPACK::PrefixInteger.encode(io, 0x00_u8, prefix, 1_i64)
          end
          io.size.should eq 0
        end
      end

      it_satisfies "HPACK-7541-5.1-integer", "refuses a value of -1 and writes nothing" do
        io = IO::Memory.new
        expect_raises(ArgumentError, "value must not be negative") do
          Mica::HPACK::PrefixInteger.encode(io, 0x00_u8, 5, -1_i64)
        end
        io.size.should eq 0
      end
    end
  end

  describe ".decode" do
    it_satisfies "HPACK-7541-5.1-integer-overflow", "accepts MAX_INTEGER for every decoder prefix and refuses MAX_INTEGER + 1" do
      {4, 5, 6, 7}.each do |prefix|
        bytes = boundary_integer(0x00_u8, prefix, Mica::HPACK::MAX_INTEGER)
        Mica::HPACK::PrefixInteger.decode(bytes, 0, prefix).should eq({Mica::HPACK::MAX_INTEGER, bytes.size})
        Mica::HPACK::PrefixInteger.decode(Bytes[0x00], 0, prefix).should eq({0_i64, 1})

        over = boundary_integer(0x00_u8, prefix, Mica::HPACK::MAX_INTEGER + 1)
        expect_raises(Mica::HPACK::IntegerOverflowError, "Integer is over 2147483647 (byte #{over.size - 1})") do
          Mica::HPACK::PrefixInteger.decode(over, 0, prefix)
        end
      end
    end

    it_satisfies "HPACK-7541-5.1-integer-overflow", "accepts five continuation octets and refuses a sixth" do
      # A redundant zero group keeps the value small, so only the count is at its edge.
      Mica::HPACK::PrefixInteger.decode(Bytes[0x1f, 0x80, 0x80, 0x80, 0x80, 0x00], 0, 5).should eq({31_i64, 6})
      expect_raises(Mica::HPACK::IntegerOverflowError, "Integer has more than 5 continuation octets (byte 6)") do
        Mica::HPACK::PrefixInteger.decode(Bytes[0x1f, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00], 0, 5)
      end
    end

    it_satisfies "HPACK-7541-5.1-integer-overflow", "refuses the largest five-octet value with Mica's decoding error" do
      # Five continuation octets of 0x7f bits: past Int32 and far past MAX_INTEGER.
      expect_raises(Mica::HPACK::IntegerOverflowError, "Integer is over 2147483647 (byte 5)") do
        Mica::HPACK::PrefixInteger.decode(Bytes[0x7f, 0xff, 0xff, 0xff, 0xff, 0x7f], 0, 7)
      end
      # An index that large reaches the decoder as an overflow, not a crash.
      expect_raises(Mica::HPACK::IntegerOverflowError, "Integer is over 2147483647 (byte 5)") do
        Decoder.new(limits: Limits::PUBLIC_SERVER).decode(Bytes[0xff, 0xff, 0xff, 0xff, 0xff, 0x7f])
      end
    end
  end
end

describe Mica::HPACK::Encoder do
  describe ".new" do
    context "at the boundary: max_table_size 0 and Int32::MAX" do
      it_satisfies "HPACK-7541-4.2-size-update-required", "accepts a table size of 0 and of Int32::MAX" do
        Mica::HPACK::Encoder.new(max_table_size: 0).max_table_size.should eq 0
        Mica::HPACK::Encoder.new(max_table_size: Int32::MAX).max_table_size.should eq Int32::MAX
      end
    end

    context "just past the boundary: max_table_size -1" do
      it_satisfies "HPACK-7541-4.2-size-update-required", "refuses a table size of -1" do
        expect_raises(ArgumentError, "max_table_size must not be negative") do
          Mica::HPACK::Encoder.new(max_table_size: -1)
        end
      end
    end
  end

  describe "#max_table_size=" do
    context "at the boundary: 0 and Int32::MAX" do
      it_satisfies "HPACK-7541-4.2-size-update-required", "accepts 0 and Int32::MAX and starts the next block with the update" do
        encoder = Mica::HPACK::Encoder.new(huffman: false)
        (encoder.max_table_size = 0).should eq 0
        encoder.max_table_size.should eq 0
        encoder.encode([] of Header).should eq Bytes[0x20]

        encoder = Mica::HPACK::Encoder.new(huffman: false)
        (encoder.max_table_size = Int32::MAX).should eq Int32::MAX
        encoder.max_table_size.should eq Int32::MAX
        encoder.encode([] of Header).should eq size_update(Int32::MAX.to_i64)
      end
    end

    context "just past the boundary: -1" do
      it_satisfies "HPACK-7541-4.2-size-update-required", "refuses -1 and leaves the table and the next block unchanged" do
        encoder = Mica::HPACK::Encoder.new(max_table_size: 100, huffman: false)
        expect_raises(ArgumentError, "max_table_size must not be negative") { encoder.max_table_size = -1 }
        encoder.max_table_size.should eq 100
        encoder.encode([] of Header).should eq Bytes.empty
      end
    end
  end

  describe "#encode with Huffman coding (RFC 7541 5.2)" do
    # :path is static name 4, so each block is 0x44, then the value.
    context "at the boundary: a code as long as the string, and the empty string" do
      it_satisfies "HPACK-7541-5.2-string-literal", "Huffman-codes a string whose code is exactly as long as it" do
        # '&' has an 8-bit code: "&&" codes to 2 bytes, its own length.
        Mica::HPACK::Huffman.encoded_size("&&".to_slice).should eq 2
        Mica::HPACK::Encoder.new.encode([Header.new(":path", "&&")]).should eq Bytes[0x44, 0x82, 0xf8, 0xf8]
      end

      it_satisfies "HPACK-7541-5.2-string-literal", "Huffman-codes the empty string as an empty code" do
        Mica::HPACK::Huffman.encoded_size(Bytes.empty).should eq 0
        Mica::HPACK::Encoder.new.encode([Header.new(":path", "")]).should eq Bytes[0x44, 0x80]
      end
    end

    context "just past the boundary: a code one byte longer than the string" do
      it_satisfies "HPACK-7541-5.2-string-literal", "sends the string raw" do
        # '#' has a 12-bit code: "&#" codes to 20 bits, 3 bytes for 2.
        Mica::HPACK::Huffman.encoded_size("&#".to_slice).should eq 3
        Mica::HPACK::Encoder.new.encode([Header.new(":path", "&#")]).should eq Bytes[0x44, 0x02, 0x26, 0x23]
      end
    end
  end

  describe "#encode with the recent-field ring (RFC 7541 6.1)" do
    context "at the boundary: a field of RECENT_FIELD_MAX_BYTES and RECENT_FIELD_COUNT fields" do
      it_satisfies "HPACK-ENCODER-ROUND-TRIP", "keeps a dynamic field whose Header#size is exactly 256 bytes" do
        field = Header.new("x-a", "v" * 221) # 3 + 221 + 32 = 256
        field.size.should eq 256
        encoder = Mica::HPACK::Encoder.new(huffman: false)
        encoder.encode([field])
        encoder.@list_of_recent_fields.map(&.value).should eq [field.value]
        encoder.encode([field]).should eq Bytes[0xbe]
      end

      it_satisfies "HPACK-ENCODER-ROUND-TRIP", "keeps all of 8 fields, the first one still among them" do
        encoder = Mica::HPACK::Encoder.new(huffman: false)
        (2..9).each { |index| encoder.encode([Mica::HPACK::StaticTable[index]]) }
        encoder.@list_of_recent_fields.map(&.static_index).should eq (2..9).to_a
      end
    end

    context "just past the boundary: a field one byte over RECENT_FIELD_MAX_BYTES and a ninth field" do
      it_satisfies "HPACK-ENCODER-ROUND-TRIP", "keeps a 257-byte dynamic field out of the ring, and still indexes it" do
        field = Header.new("x-a", "v" * 222)
        field.size.should eq 257
        encoder = Mica::HPACK::Encoder.new(huffman: false)
        encoder.encode([field])
        encoder.@list_of_recent_fields.should be_empty
        encoder.encode([field]).should eq Bytes[0xbe]
      end

      it_satisfies "HPACK-ENCODER-ROUND-TRIP", "overwrites the oldest of 8 fields with the ninth and keeps 8" do
        encoder = Mica::HPACK::Encoder.new(huffman: false)
        (2..10).each { |index| encoder.encode([Mica::HPACK::StaticTable[index]]) }
        encoder.@list_of_recent_fields.map(&.static_index).should eq [10, 3, 4, 5, 6, 7, 8, 9]
        # The tenth goes in the slot after the ninth's.
        encoder.encode([Mica::HPACK::StaticTable[11]])
        encoder.@list_of_recent_fields.map(&.static_index).should eq [10, 11, 4, 5, 6, 7, 8, 9]
      end
    end
  end

  describe "#encode" do
    it_satisfies "HPACK-7541-4.4-eviction-on-add", "indexes a field of exactly the table capacity and sends one byte more without indexing" do
      fits = Header.new("a" * 34, "b" * 34) # 100 bytes
      encoder = Mica::HPACK::Encoder.new(max_table_size: 100, huffman: false)
      encoder.encode([fits])[0].should eq 0x40_u8
      encoder.table_size.should eq 100
      encoder.encode([fits]).should eq Bytes[0xbe]

      over = Header.new("a" * 34, "b" * 35) # 101 bytes
      encoder = Mica::HPACK::Encoder.new(max_table_size: 100, huffman: false)
      block = encoder.encode([over])
      block[0].should eq 0x00_u8
      encoder.table_size.should eq 0
      Decoder.new(limits: Limits::PUBLIC_SERVER, max_table_size: 100).decode(block).should eq [over]
    end
  end
end
