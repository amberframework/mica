require "../spec_helper"

# The one-shot decode returns one `Bytes`, so its output stops at
# `Mica::Deflate::ONE_SHOT_MAX_OUTPUT_BYTES` (just under 2 GiB) whatever
# `max_output_bytes` allows (issue #122: past 2 GiB it raised OverflowError
# instead of a Mica error). Each case decodes about 2 GiB, so the cases run
# only with MICA_LARGE_SPECS=1 (they need about 6 GB of RAM).

private LARGE_LIMITS = Mica::Deflate::DecodeLimits.custom(max_output_bytes: 3_000_000_000_i64,
  max_ratio: 1_000_000_i64, work_per_unit: 1_000_i64)

# Compresses *size* zero bytes with *writer_class* at level 1.
private def zeros_compressed(size : Int64, writer_class) : Bytes
  io = IO::Memory.new
  writer = writer_class.new(io, level: 1)
  chunk = Bytes.new(1 << 20)
  written = 0_i64
  while written < size
    count = Math.min(chunk.size.to_i64, size - written).to_i32
    writer.write(chunk[0, count])
    written += count
  end
  writer.close
  io.to_slice
end

describe "Mica::Deflate one-shot output ceiling" do
  it "is the largest Bytes the decoder builds, less one run and one window" do
    Mica::Deflate::ONE_SHOT_MAX_OUTPUT_BYTES.should eq(2_147_385_327)
    Mica::Deflate::ONE_SHOT_MAX_OUTPUT_BYTES.should eq(Int32::MAX - 65_536 - 16 - 32_768)
  end

  if ENV["MICA_LARGE_SPECS"]? == "1"
    largest = Mica::Deflate::ONE_SHOT_MAX_OUTPUT_BYTES.to_i64

    it "decodes exactly ONE_SHOT_MAX_OUTPUT_BYTES in one call" do
      input = zeros_compressed(largest, Mica::Deflate::Writer)
      output = Mica::Deflate.decode(input, limits: LARGE_LIMITS, timeout: nil)
      output.size.should eq(largest)
      output[output.size - 1].should eq(0_u8)
    end

    it "refuses one byte more with DecodeLimitError naming one_shot_output_bytes" do
      input = zeros_compressed(largest + 1, Mica::Deflate::Writer)
      error = expect_raises(Mica::Deflate::DecodeLimitError,
        "One-shot output would pass 2147385327 bytes, the most one decode returns; use a streaming reader") do
        Mica::Deflate.decode(input, limits: LARGE_LIMITS, timeout: nil)
      end
      error.limit.should eq("one_shot_output_bytes")
    end

    it "names max_output_bytes when the caller's limit equals the ceiling" do
      input = zeros_compressed(largest + 1, Mica::Deflate::Writer)
      limits = Mica::Deflate::DecodeLimits.custom(max_output_bytes: largest, max_ratio: 1_000_000_i64, work_per_unit: 1_000_i64)
      error = expect_raises(Mica::Deflate::DecodeLimitError, "Output would pass max_output_bytes (2147385327)") do
        Mica::Deflate.decode(input, limits: limits, timeout: nil)
      end
      error.limit.should eq("max_output_bytes")
    end

    it "refuses one byte more through Mica::Gzip.decode the same way" do
      input = zeros_compressed(largest + 1, Mica::Gzip::Writer)
      error = expect_raises(Mica::Deflate::DecodeLimitError, /One-shot output would pass 2147385327 bytes/) do
        Mica::Gzip.decode(input, limits: LARGE_LIMITS, timeout: nil)
      end
      error.limit.should eq("one_shot_output_bytes")
    end

    it "streams past the ceiling with the Reader" do
      input = zeros_compressed(largest + 1, Mica::Deflate::Writer)
      reader = Mica::Deflate::Reader.new(IO::Memory.new(input), limits: LARGE_LIMITS, timeout: nil)
      buffer = Bytes.new(1 << 20)
      total = 0_i64
      while (count = reader.read(buffer)) > 0
        total += count
      end
      total.should eq(largest + 1)
    end
  else
    pending "decodes exactly ONE_SHOT_MAX_OUTPUT_BYTES and refuses one byte more (set MICA_LARGE_SPECS=1)"
  end
end
