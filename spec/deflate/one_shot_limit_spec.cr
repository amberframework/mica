require "../spec_helper"

# The one-shot decode returns one `Bytes`, so its output stops at
# `Mica::Deflate::ONE_SHOT_MAX_OUTPUT_BYTES` (just under 2 GiB) whatever
# `max_output_bytes` allows (issue #122: past 2 GiB it raised OverflowError
# instead of a Mica error). The 2 GiB cases decode about 2 GiB each (each
# example peaks at 2.8 to 4.9 GiB), so they run with MICA_LARGE_SPECS=1; CI's
# `spec` job sets it and runs each in its own process.

private LARGE_LIMITS = Mica::Deflate::DecodeLimits.custom(max_output_bytes: 3_000_000_000_i64,
  max_ratio: 1_000_000_i64, work_per_unit: 1_000_i64)
private CEILING          = Mica::Deflate::ONE_SHOT_MAX_OUTPUT_BYTES.to_i64
private ONE_SHOT_MESSAGE = "One-shot output would pass 2147385327 bytes, the most one decode returns; use a streaming reader"
private DICTIONARY       = Bytes.new(32_768)

# Writes DEFLATE bits least significant first (RFC 1951 3.1.1).
private class BitSink
  getter io = IO::Memory.new
  @bits = 0_u64
  @count = 0

  def write(value : Int, width : Int32) : Nil
    @bits |= value.to_u64 << @count
    @count += width
    while @count >= 8
      io.write_byte((@bits & 0xFF).to_u8)
      @bits >>= 8
      @count -= 8
    end
  end

  # Writes a Huffman code, most significant bit first (RFC 1951 3.1.1).
  def write_code(code : Int, width : Int32) : Nil
    reversed = 0
    width.times { |bit| reversed |= ((code >> bit) & 1) << (width - 1 - bit) }
    write(reversed, width)
  end

  def align : Nil
    write(0, 8 - @count) if @count > 0
  end
end

# A raw DEFLATE stream of *size* zero bytes: one fixed-Huffman block with a
# literal 0 and copies of 258 bytes at distance 1 (RFC 1951 3.2.6), then,
# with *stored_tail*, a final stored block (3.2.4) of 1,000 to 1,257 zero
# bytes, so the output can cross a limit inside either kind of block.
private def zeros_stream(size : Int64, stored_tail : Bool = true) : Bytes
  sink = BitSink.new
  copies = stored_tail ? (size - 1 - 1_000) // 258 : (size - 1 + 257) // 258
  sink.write(stored_tail ? 0 : 1, 1) # BFINAL
  sink.write(1, 2)                   # BTYPE 01, fixed Huffman codes
  sink.write_code(0x30, 8)           # literal 0
  copies.times do
    sink.write_code(0xC5, 8) # length code 285: 258 bytes
    sink.write_code(0, 5)    # distance code 0: distance 1
  end
  sink.write_code(0, 7) # end of block
  if stored_tail
    tail = (size - 1 - copies * 258).to_i32
    sink.write(1, 1) # BFINAL
    sink.write(0, 2) # BTYPE 00, stored
    sink.align
    sink.io.write_bytes(tail.to_u16, IO::ByteFormat::LittleEndian)
    sink.io.write_bytes(~tail.to_u16, IO::ByteFormat::LittleEndian)
    sink.io.write(Bytes.new(tail))
  else
    sink.align
  end
  sink.io.to_slice
end

# Adler-32 of *size* zero bytes (RFC 1950 8.2): A stays 1, B adds 1 per byte.
private def zeros_adler32(size : Int64) : UInt32
  ((size % 65_521).to_u32 << 16) | 1_u32
end

# A zlib stream (RFC 1950) of *size* zero bytes that starts from the
# all-zero 32 KiB `DICTIONARY` (FDICT).
private def zeros_zlib_with_dictionary(size : Int64) : Bytes
  io = IO::Memory.new
  io.write_byte(0x78_u8)
  io.write_byte(0x20_u8) # FDICT; 0x7820 is a multiple of 31
  io.write_bytes(zeros_adler32(DICTIONARY.size.to_i64), IO::ByteFormat::BigEndian)
  io.write(zeros_stream(size))
  io.write_bytes(zeros_adler32(size), IO::ByteFormat::BigEndian)
  io.to_slice
end

# A gzip member (RFC 1952) around `zeros_stream`; the trailer is never
# reached by the refusal it is used for.
private def zeros_gzip(size : Int64) : Bytes
  io = IO::Memory.new
  io.write(Bytes[0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 0xFF])
  io.write(zeros_stream(size))
  io.write(Bytes.new(8))
  io.to_slice
end

private def expect_one_shot_refusal(&)
  error = expect_raises(Mica::Deflate::DecodeLimitError, ONE_SHOT_MESSAGE) { yield }
  error.limit.should eq("one_shot_output_bytes")
end

describe "Mica::Deflate one-shot output ceiling" do
  it "is the largest Bytes the decoder builds, less one run and one window" do
    Mica::Deflate::ONE_SHOT_MAX_OUTPUT_BYTES.should eq(2_147_385_327)
    Mica::Deflate::ONE_SHOT_MAX_OUTPUT_BYTES.should eq(Int32::MAX - 65_536 - 16 - 32_768)
  end

  it "builds streams the decoder reads back byte for byte" do
    limits = Mica::Deflate::DecodeLimits.custom(max_output_bytes: 1_000_000_i64)
    Mica::Deflate.decode(zeros_stream(300_000_i64), limits: limits, timeout: nil).should eq(Bytes.new(300_000))
    Mica::Deflate.decode(zeros_stream(300_000_i64, stored_tail: false), limits: limits, timeout: nil).size.should be >= 300_000
    Mica::Zlib.decode(zeros_zlib_with_dictionary(300_000_i64), limits: limits, timeout: nil,
      dictionary: DICTIONARY).should eq(Bytes.new(300_000))
  end

  if ENV["MICA_LARGE_SPECS"]? == "1"
    it "decodes exactly ONE_SHOT_MAX_OUTPUT_BYTES in one call" do
      output = Mica::Deflate.decode(zeros_stream(CEILING), limits: LARGE_LIMITS, timeout: nil)
      output.size.should eq(CEILING)
      output[output.size - 1].should eq(0_u8)
    end

    it "refuses one byte more inside a stored block" do
      expect_one_shot_refusal { Mica::Deflate.decode(zeros_stream(CEILING + 1), limits: LARGE_LIMITS, timeout: nil) }
    end

    it "refuses one byte more inside a Huffman block" do
      expect_one_shot_refusal do
        Mica::Deflate.decode(zeros_stream(CEILING + 1, stored_tail: false), limits: LARGE_LIMITS, timeout: nil)
      end
    end

    it "names max_output_bytes when the caller's limit equals the ceiling" do
      limits = Mica::Deflate::DecodeLimits.custom(max_output_bytes: CEILING, max_ratio: 1_000_000_i64, work_per_unit: 1_000_i64)
      error = expect_raises(Mica::Deflate::DecodeLimitError, "Output would pass max_output_bytes (2147385327)") do
        Mica::Deflate.decode(zeros_stream(CEILING + 1), limits: limits, timeout: nil)
      end
      error.limit.should eq("max_output_bytes")
    end

    it "refuses one byte more through Mica::Gzip.decode" do
      expect_one_shot_refusal { Mica::Gzip.decode(zeros_gzip(CEILING + 1), limits: LARGE_LIMITS, timeout: nil) }
    end

    it "counts output, not the preset dictionary, through Mica::Zlib.decode" do
      output = Mica::Zlib.decode(zeros_zlib_with_dictionary(CEILING), limits: LARGE_LIMITS, timeout: nil,
        dictionary: DICTIONARY)
      output.size.should eq(CEILING)
      expect_one_shot_refusal do
        Mica::Zlib.decode(zeros_zlib_with_dictionary(CEILING + 1), limits: LARGE_LIMITS, timeout: nil,
          dictionary: DICTIONARY)
      end
    end

    it "streams past the ceiling with the Reader" do
      reader = Mica::Deflate::Reader.new(IO::Memory.new(zeros_stream(CEILING + 1)), limits: LARGE_LIMITS, timeout: nil)
      buffer = Bytes.new(1 << 20)
      total = 0_i64
      while (count = reader.read(buffer)) > 0
        total += count
      end
      total.should eq(CEILING + 1)
    end
  else
    pending "decodes exactly ONE_SHOT_MAX_OUTPUT_BYTES and refuses one byte more (set MICA_LARGE_SPECS=1)"
  end
end
