require "./support/streams"

# Boundary tables for the Brotli decode limits (relay card MB1, tracker
# #209). For each limit: the smallest and largest value the constructor
# accepts and the first value it refuses, then the decode edge (exactly
# the limit accepted, one step past it refused with the exact error),
# one-shot and through the Reader.

private alias Limits = Mica::Brotli::DecodeLimits

# The empty stream: WBITS *window_bits*, then ISLAST and ISLASTEMPTY.
private def empty_stream(window_bits : Int32 = 16) : Bytes
  writer = BrotliStreams::BitWriter.new
  BrotliStreams.window(writer, window_bits)
  writer.bits(1, 1).bits(1, 1).align
  writer.to_slice
end

# A stream of metadata metablocks of the given sizes, then the empty last
# metablock.
private def metadata_stream(*list_of_sizes : Int32) : Bytes
  writer = BrotliStreams::BitWriter.new
  BrotliStreams.window(writer, 16)
  list_of_sizes.each do |size|
    writer.bits(0, 1).bits(3, 2).bits(0, 1) # ISLAST 0, MNIBBLES 0 (metadata), reserved
    if size == 0
      writer.bits(0, 2).align # MSKIPBYTES 0
    else
      writer.bits(1, 2).bits(size - 1, 8).align # MSKIPBYTES 1, MSKIPLEN - 1
      writer.bytes(Bytes.new(size, 0x6d_u8))
    end
  end
  writer.bits(1, 1).bits(1, 1).align
  writer.to_slice
end

# Reads *input* through a Reader in reads of *read_size* bytes, to its end
# or to its first error, and returns the output that reached the caller
# with the error, if any.
private def read_through(input : Bytes, limits : Limits, read_size : Int32 = 65_536) : {Bytes, Exception?}
  reader = Mica::Brotli::Reader.new(IO::Memory.new(input, false), limits: limits, timeout: nil)
  output = IO::Memory.new
  buffer = Bytes.new(read_size)
  begin
    while (count = reader.read(buffer)) > 0
      output.write(buffer[0, count])
    end
    {output.to_slice, nil}
  rescue error
    {output.to_slice, error}
  end
end

# Expects `DecodeLimitError` naming *limit* with exactly *detail* as its
# message (before the position suffix), one-shot and through the Reader,
# and returns the output the Reader handed over before the error.
private def expect_refused(input : Bytes, limits : Limits, limit : String, detail : String) : Bytes
  error = expect_raises(Mica::Brotli::DecodeLimitError) { Mica::Brotli.decode(input, limits: limits, timeout: nil) }
  error.limit.should eq(limit)
  error.detail.should eq(detail)
  output, error = read_through(input, limits)
  error.should be_a(Mica::Brotli::DecodeLimitError)
  error = error.as(Mica::Brotli::DecodeLimitError)
  error.limit.should eq(limit)
  error.detail.should eq(detail)
  output
end

# Expects *input* to decode to *expected* one-shot and through the Reader.
private def expect_accepted(input : Bytes, limits : Limits, expected : Bytes) : Nil
  Mica::Brotli.decode(input, limits: limits, timeout: nil).should eq(expected)
  read_through(input, limits).should eq({expected, nil})
end

private def expect_constructor_error(message : String, &) : Nil
  error = expect_raises(ArgumentError) { yield }
  error.message.should eq(message)
end

private def letters(count : Int) : Bytes
  Bytes.new(count, 'a'.ord.to_u8)
end

# Expects `Mica::WorkBudgetExceededError` one-shot and through the Reader,
# with *allowance*, *charged* operations and the input's end as its
# position (the last operation is charged there).
private def expect_work_refused(input : Bytes, limits : Limits, allowance : Int64, charged : Int64) : Nil
  error = expect_raises(Mica::WorkBudgetExceededError) { Mica::Brotli.decode(input, limits: limits, timeout: nil) }
  streamed = read_through(input, limits)[1]
  streamed.should be_a(Mica::WorkBudgetExceededError)
  {error, streamed.as(Mica::WorkBudgetExceededError)}.each do |refusal|
    refusal.allowance.should eq(allowance)
    refusal.operations.should eq(charged)
    refusal.position.byte_offset.should eq(input.size)
  end
end

# Far above every ratio these specs reach, so only the limit under test
# decides the outcome.
private UNBOUNDED_RATIO = 1_000_000_000_i64

describe "Mica::Brotli decode limit boundaries" do
  describe "max_output_bytes" do
    it_satisfies "BROTLI-LIMIT-output", "accepts 0 and Int64::MAX and refuses -1" do
      Limits.custom(max_output_bytes: 0_i64).max_output_bytes.should eq(0)
      Limits.custom(max_output_bytes: Int64::MAX).max_output_bytes.should eq(Int64::MAX)
      expect_constructor_error("max_output_bytes must not be negative") { Limits.custom(max_output_bytes: -1_i64) }
    end

    it_satisfies "BROTLI-LIMIT-output", "decodes the empty stream under a limit of 0 and refuses a 1-byte stream" do
      zero = Limits.custom(max_output_bytes: 0_i64)
      expect_accepted(empty_stream, zero, Bytes.empty)
      expect_refused(BrotliStreams.stored(letters(1)), zero, "max_output_bytes", "Output exceeds max_output_bytes (0)").should eq(Bytes.empty)
    end

    it_satisfies "BROTLI-LIMIT-output", "allows exactly max_output_bytes and refuses one byte more after handing the Reader exactly the limit" do
      limits = Limits.custom(max_output_bytes: 1_000_000_i64, max_ratio: UNBOUNDED_RATIO)
      expect_accepted(BrotliStreams.repeat_bomb(1, 1_000_000), limits, letters(1_000_000))
      output = expect_refused(BrotliStreams.repeat_bomb(1, 1_000_001), limits, "max_output_bytes", "Output exceeds max_output_bytes (1000000)")
      output.size.should eq(1_000_000)
      output.should eq(letters(1_000_000))
      # Stored bytes stop at the same byte.
      expect_refused(BrotliStreams.stored(letters(1_000_001)), limits, "max_output_bytes", "Output exceeds max_output_bytes (1000000)").size.should eq(1_000_000)
    end

    it_satisfies "BROTLI-LIMIT-output", "allows an Int64::MAX limit, whose ring stays within the window" do
      unbounded = Limits.custom(max_output_bytes: Int64::MAX, max_ratio: UNBOUNDED_RATIO)
      expect_accepted(BrotliStreams.repeat_bomb(2, 3_000_000), unbounded, letters(6_000_000))
    end
  end

  describe "max_ratio" do
    it_satisfies "BROTLI-LIMIT-ratio", "accepts 1 and Int64::MAX and refuses 0" do
      Limits::RATIO_GRACE_BYTES.should eq(1_048_576)
      Limits.custom(max_ratio: 1_i64).max_ratio.should eq(1)
      Limits.custom(max_ratio: Int64::MAX).max_ratio.should eq(Int64::MAX)
      expect_constructor_error("max_ratio must be positive") { Limits.custom(max_ratio: 0_i64) }
      expect_constructor_error("max_ratio must be positive") { Limits.custom(max_ratio: -1_i64) }
    end

    it_satisfies "BROTLI-LIMIT-ratio", "lets 2 MiB of stored bytes through at a ratio of 1, since stored output never outgrows its input" do
      data = Bytes.new(2_097_152) { |index| (index * 7).to_u8! }
      expect_accepted(BrotliStreams.stored(data), Limits.custom(max_ratio: 1_i64), data)
    end

    it_satisfies "BROTLI-LIMIT-ratio", "lets exactly RATIO_GRACE_BYTES through at any ratio and checks the next byte" do
      ratio_one = Limits.custom(max_ratio: 1_i64)
      expect_accepted(BrotliStreams.repeat_bomb(1, 1_048_576), ratio_one, letters(1_048_576))
      expect_refused(BrotliStreams.repeat_bomb(1, 1_048_577), ratio_one, "max_ratio", "Output exceeds max_ratio (1:1)")
    end

    it_satisfies "BROTLI-LIMIT-ratio", "allows output of exactly max_ratio times the input past 1 MiB and refuses one byte more" do
      # A repeat stream's size does not depend on its length (the copy
      # length is a fixed 24-bit field), so its length can be an exact
      # multiple of its size.
      size = BrotliStreams.repeat_bomb(1, 2_000_000).size
      ratio = (1_048_576 // size + 1).to_i64
      exact = BrotliStreams.repeat_bomb(1, (ratio * size).to_i32)
      exact.size.should eq(size)
      limits = Limits.custom(max_ratio: ratio)
      expect_accepted(exact, limits, letters(ratio * size))
      expect_refused(BrotliStreams.repeat_bomb(1, (ratio * size).to_i32 + 1), limits, "max_ratio", "Output exceeds max_ratio (#{ratio}:1)")
      expect_refused(exact, Limits.custom(max_ratio: ratio - 1), "max_ratio", "Output exceeds max_ratio (#{ratio - 1}:1)")
    end

    it_satisfies "BROTLI-LIMIT-ratio", "checks the ratio without overflow at the largest max_ratio" do
      expect_accepted(BrotliStreams.repeat_bomb(1, 2_097_152), Limits.custom(max_ratio: Int64::MAX), letters(2_097_152))
    end
  end

  describe "max_window_bytes" do
    it_satisfies "BROTLI-LIMIT-window", "accepts 1,024 and 16,777,216 and refuses 1,023 and 16,777,217" do
      Limits.custom(max_window_bytes: 1_024).max_window_bytes.should eq(1_024)
      Limits.custom(max_window_bytes: 16_777_216).max_window_bytes.should eq(16_777_216)
      expect_constructor_error("max_window_bytes must be between 1024 and 16777216") { Limits.custom(max_window_bytes: 1_023) }
      expect_constructor_error("max_window_bytes must be between 1024 and 16777216") { Limits.custom(max_window_bytes: 16_777_217) }
    end

    it_satisfies "BROTLI-LIMIT-window", "allows WBITS 10 under the smallest window and refuses WBITS 11" do
      smallest = Limits.custom(max_window_bytes: 1_024, max_ratio: UNBOUNDED_RATIO)
      expect_accepted(empty_stream(10), smallest, Bytes.empty)
      expect_accepted(BrotliStreams.repeat_bomb(1, 4_000, window_bits: 10), smallest, letters(4_000))
      expect_refused(empty_stream(11), smallest, "max_window_bytes", "The stream's window (2048 bytes) exceeds max_window_bytes (1024)")
    end

    it_satisfies "BROTLI-LIMIT-window", "allows a window of exactly max_window_bytes and refuses the next one" do
      four_mib = Limits.custom(max_window_bytes: 4_194_304, max_ratio: UNBOUNDED_RATIO)
      expect_accepted(BrotliStreams.repeat_bomb(1, 4_000, window_bits: 22), four_mib, letters(4_000))
      expect_refused(BrotliStreams.repeat_bomb(1, 4_000, window_bits: 23), four_mib, "max_window_bytes",
        "The stream's window (8388608 bytes) exceeds max_window_bytes (4194304)")
      # A cap between two windows allows the smaller one only.
      between = Limits.custom(max_window_bytes: 4_194_303, max_ratio: UNBOUNDED_RATIO)
      expect_refused(BrotliStreams.repeat_bomb(1, 4_000, window_bits: 22), between, "max_window_bytes",
        "The stream's window (4194304 bytes) exceeds max_window_bytes (4194303)")
      expect_accepted(BrotliStreams.repeat_bomb(1, 4_000, window_bits: 21), between, letters(4_000))
    end

    it_satisfies "BROTLI-LIMIT-window", "allows WBITS 24 under the largest window" do
      largest = Limits.custom(max_window_bytes: 16_777_216, max_ratio: UNBOUNDED_RATIO)
      expect_accepted(BrotliStreams.repeat_bomb(1, 4_000, window_bits: 24), largest, letters(4_000))
    end
  end

  describe "max_metadata_bytes" do
    it_satisfies "BROTLI-LIMIT-metadata", "accepts 0 and Int32::MAX and refuses -1" do
      Limits.custom(max_metadata_bytes: 0).max_metadata_bytes.should eq(0)
      Limits.custom(max_metadata_bytes: Int32::MAX).max_metadata_bytes.should eq(Int32::MAX)
      expect_constructor_error("max_metadata_bytes must not be negative") { Limits.custom(max_metadata_bytes: -1) }
    end

    it_satisfies "BROTLI-LIMIT-metadata", "allows an empty metadata metablock under a limit of 0 and refuses one byte" do
      zero = Limits.custom(max_metadata_bytes: 0)
      expect_accepted(metadata_stream(0), zero, Bytes.empty)
      expect_accepted(metadata_stream(0), Limits::WEBSOCKET_MESSAGE, Bytes.empty)
      expect_refused(metadata_stream(1), zero, "max_metadata_bytes", "Metadata exceeds max_metadata_bytes (0)")
    end

    it_satisfies "BROTLI-LIMIT-metadata", "sums metadata across metablocks: exactly the limit is allowed, one byte more refused" do
      ten = Limits.custom(max_metadata_bytes: 10)
      expect_accepted(metadata_stream(5, 5), ten, Bytes.empty)
      expect_refused(metadata_stream(5, 6), ten, "max_metadata_bytes", "Metadata exceeds max_metadata_bytes (10)")
    end
  end

  # #102: allowance = min(base_work + work_per_unit * units, work_ceiling).
  # A repeat stream of 2 metablocks of 100,000 bytes charges one operation
  # per output byte plus the table entries of its 6 single-symbol prefix
  # codes (256 root entries each): 200,000 + 2 * 3 * 256 = 201,536. Its last
  # operation is charged at the end of its input, so a refusal names that
  # byte.
  describe "work budget" do
    work_stream = BrotliStreams.repeat_bomb(2, 100_000)
    work_charged = 201_536_i64

    context "at the boundary: no work at all, and exactly the operations charged" do
      it_satisfies "BROTLI-LIMIT-work", "accepts 0 for work_per_unit, base_work and work_ceiling, and a nil work_ceiling" do
        zero = Limits.custom(work_per_unit: 0_i64, base_work: 0_i64, work_ceiling: 0_i64)
        zero.work_per_unit.should eq(0)
        zero.base_work.should eq(0)
        zero.work_ceiling.should eq(0)
        Limits.custom(work_ceiling: nil).work_ceiling.should be_nil
      end

      it_satisfies "BROTLI-LIMIT-work", "decodes the empty stream with no work allowed at all" do
        expect_accepted(empty_stream, Limits.custom(work_per_unit: 0_i64, base_work: 0_i64, work_ceiling: nil), Bytes.empty)
      end

      it_satisfies "BROTLI-LIMIT-work", "allows base_work and work_ceiling of exactly the operations a stream charges" do
        expect_accepted(work_stream, Limits.custom(max_ratio: UNBOUNDED_RATIO, work_per_unit: 0_i64, base_work: work_charged),
          letters(200_000))
        expect_accepted(work_stream, Limits.custom(max_ratio: UNBOUNDED_RATIO, base_work: Int64::MAX, work_ceiling: work_charged),
          letters(200_000))
      end
    end

    context "just past the boundary: -1, and one operation fewer than charged" do
      it_satisfies "BROTLI-LIMIT-work", "refuses -1 for work_per_unit, base_work and work_ceiling" do
        expect_constructor_error("work_per_unit must not be negative") { Limits.custom(work_per_unit: -1_i64) }
        expect_constructor_error("base_work must not be negative") { Limits.custom(base_work: -1_i64) }
        expect_constructor_error("work_ceiling must not be negative") { Limits.custom(work_ceiling: -1_i64) }
      end

      it_satisfies "BROTLI-LIMIT-work", "refuses base_work and work_ceiling one operation short, at the input's last byte" do
        expect_work_refused(work_stream, Limits.custom(max_ratio: UNBOUNDED_RATIO, work_per_unit: 0_i64, base_work: work_charged - 1),
          work_charged - 1, work_charged)
        expect_work_refused(work_stream, Limits.custom(max_ratio: UNBOUNDED_RATIO, base_work: Int64::MAX, work_ceiling: work_charged - 1),
          work_charged - 1, work_charged)
      end
    end
  end

  # #87: `timeout:` is nil or a span; the deadline is checked at least
  # every `Decoder::RUN_BYTES` (65,536) bytes of output.
  describe "deadline" do
    # 4 metablocks of 16 MiB of 'a': 64 MiB from about 50 bytes.
    deadline_stream = BrotliStreams.repeat_bomb(4, 16_777_216)
    deadline_limits = Limits.custom(max_output_bytes: 67_108_864_i64, max_ratio: UNBOUNDED_RATIO)

    context "at the boundary: no timeout, and a timeout the decode fits in" do
      it_satisfies "BROTLI-LIMIT-work", "decodes 64 MiB with no timeout and with a 10-second timeout" do
        {nil, 10.seconds}.each do |timeout|
          Mica::Brotli.decode(deadline_stream, limits: deadline_limits, timeout: timeout).size.should eq(67_108_864)
        end
      end
    end

    context "just past the boundary: a timeout of 0 seconds and of 1 nanosecond" do
      it_satisfies "BROTLI-LIMIT-work", "stops within one run of output, one-shot and through the Reader" do
        {0.seconds, 1.nanosecond}.each do |timeout|
          expect_raises(Mica::DeadlineExceededError) do
            Mica::Brotli.decode(deadline_stream, limits: deadline_limits, timeout: timeout)
          end
          reader = Mica::Brotli::Reader.new(IO::Memory.new(deadline_stream, false), limits: deadline_limits, timeout: timeout)
          buffer = Bytes.new(65_536)
          handed = 0_i64
          expect_raises(Mica::DeadlineExceededError) do
            while (count = reader.read(buffer)) > 0
              handed += count
            end
          end
          handed.should be <= 65_536
        end
      end
    end
  end
end
