require "./support/bit_writer"

# Boundary tables for the DEFLATE, zlib and gzip decode limits (relay card
# MB1, trackers #211 and #216). For each limit: the smallest and largest
# value the constructor accepts and the first value it refuses, then the
# decode edge (exactly the limit accepted, one step past it refused with
# the exact error) through the one-shot decode and the Reader, and through
# zlib and gzip where the limit applies. Last, the timeout every decode
# takes.

private alias Limits = Mica::Deflate::DecodeLimits

# Room for every stream here, so only the limit under test decides.
private LIMITS_FULL_WINDOW = DeflateConformance::LIMITS

# A fixed-block DEFLATE stream of *count* zero bytes: one literal and back
# references of up to 258 bytes at distance 1.
private def zeros_stream(count : Int32) : DeflateConformance::DeflateWriter
  DeflateConformance.deflate do |deflate|
    deflate.fixed(final: true) do |block|
      block.literal(0)
      remaining = count - 1
      while remaining > 0
        # A reference is at least 3 bytes; leave 3 for the last one.
        length = remaining > 261 ? 258 : (remaining > 258 ? remaining - 3 : remaining)
        block.match(length, 1)
        remaining -= length
      end
    end
  end
end

# The empty stream: one final fixed block holding only its end-of-block code.
private def empty_stream : DeflateConformance::DeflateWriter
  DeflateConformance.deflate(&.fixed(final: true) { })
end

private def gzip_of(content : String, **options) : Bytes
  DeflateConformance.gzip_member(DeflateConformance.deflate(&.fixed(final: true, &.literals(content))).to_slice, content.to_slice, **options)
end

# The same stream in all three formats.
private def in_each_format(stream : DeflateConformance::DeflateWriter) : Hash(DeflateConformance::Format, Bytes)
  {
    DeflateConformance::Format::Raw  => stream.to_slice,
    DeflateConformance::Format::Zlib => DeflateConformance.zlib_stream(stream.to_slice, stream.expected),
    DeflateConformance::Format::Gzip => DeflateConformance.gzip_member(stream.to_slice, stream.expected),
  }
end

private def decode(format : DeflateConformance::Format, input : Bytes, limits : Limits) : Bytes
  case format
  in .raw?  then Mica::Deflate.decode(input, limits: limits, timeout: nil)
  in .zlib? then Mica::Zlib.decode(input, limits: limits, timeout: nil)
  in .gzip? then Mica::Gzip.decode(input, limits: limits, timeout: nil)
  end
end

private def reader(format : DeflateConformance::Format, input : Bytes, limits : Limits, chunk_size : Int32 = 4_096) : IO
  io = TrickleIO.new(input, chunk_size)
  case format
  in .raw?  then Mica::Deflate::Reader.new(io, limits: limits, timeout: nil)
  in .zlib? then Mica::Zlib::Reader.new(io, limits: limits, timeout: nil)
  in .gzip? then Mica::Gzip::Reader.new(io, limits: limits, timeout: nil)
  end
end

private def decode(format : DeflateConformance::Format, input : Bytes, timeout : Time::Span?) : Bytes
  limits = LIMITS_FULL_WINDOW
  case format
  in .raw?  then Mica::Deflate.decode(input, limits: limits, timeout: timeout)
  in .zlib? then Mica::Zlib.decode(input, limits: limits, timeout: timeout)
  in .gzip? then Mica::Gzip.decode(input, limits: limits, timeout: timeout)
  end
end

private def reader(format : DeflateConformance::Format, input : Bytes, timeout : Time::Span?) : IO
  io = TrickleIO.new(input, 4_096)
  limits = LIMITS_FULL_WINDOW
  case format
  in .raw?  then Mica::Deflate::Reader.new(io, limits: limits, timeout: timeout)
  in .zlib? then Mica::Zlib::Reader.new(io, limits: limits, timeout: timeout)
  in .gzip? then Mica::Gzip::Reader.new(io, limits: limits, timeout: timeout)
  end
end

# The message of a deadline that had passed when the decode started:
# the elapsed time varies, the timeout and the place do not.
private def deadline_message(timeout_milliseconds : String) : Regex
  /\ADeadline exceeded: \d+\.\d+ ms \(timeout #{Regex.escape(timeout_milliseconds)} ms\) while decoding \(byte 0\)\z/
end

# Runs the block, expects `DecodeLimitError` naming *limit* with exactly
# *detail* as its message (before the position suffix), and returns it.
private def expect_limit_error(limit : String, detail : String | Regex, &) : Mica::Deflate::DecodeLimitError
  error = expect_raises(Mica::Deflate::DecodeLimitError) { yield }
  error.limit.should eq(limit)
  case detail
  in String then error.detail.should eq(detail)
  in Regex  then error.detail.should match(detail)
  end
  error
end

# Reads *reader* to its end or to its first error, and returns the output
# that reached the caller with the error, if any.
private def read_through(reader : IO) : {Bytes, Exception?}
  output = IO::Memory.new
  begin
    IO.copy(reader, output)
    {output.to_slice, nil}
  rescue error
    {output.to_slice, error}
  end
end

private def expect_constructor_error(message : String, &) : Nil
  error = expect_raises(ArgumentError) { yield }
  error.message.should eq(message)
end

describe "Mica::Deflate decode limit boundaries" do
  describe "max_output_bytes" do
    it_satisfies "DEFLATE-LIMIT-max-output-bytes", "accepts 0 and Int64::MAX and refuses -1" do
      Limits.custom(max_output_bytes: 0_i64).max_output_bytes.should eq(0)
      Limits.custom(max_output_bytes: Int64::MAX).max_output_bytes.should eq(Int64::MAX)
      expect_constructor_error("max_output_bytes must not be negative") { Limits.custom(max_output_bytes: -1_i64) }
    end

    it_satisfies "DEFLATE-LIMIT-max-output-bytes", "decodes an empty stream under a limit of 0, one-shot and through a Reader, in each format" do
      zero = Limits.custom(max_output_bytes: 0_i64)
      in_each_format(empty_stream).each do |format, input|
        decode(format, input, zero).should eq(Bytes.empty)
        output, error = read_through(reader(format, input, zero))
        error.should be_nil
        output.should eq(Bytes.empty)
      end
    end

    it_satisfies "DEFLATE-LIMIT-max-output-bytes", "refuses a 1-byte stream under a limit of 0 before any byte reaches the caller, in each format" do
      zero = Limits.custom(max_output_bytes: 0_i64)
      in_each_format(DeflateConformance.deflate(&.fixed(final: true, &.literal(0x61)))).each do |format, input|
        expect_limit_error("max_output_bytes", "Output would pass max_output_bytes (0)") { decode(format, input, zero) }
        output, error = read_through(reader(format, input, zero))
        output.should eq(Bytes.empty)
        error.should be_a(Mica::Deflate::DecodeLimitError)
        error.as(Mica::Deflate::DecodeLimitError).detail.should eq("Output would pass max_output_bytes (0)")
      end
    end

    it_satisfies "DEFLATE-LIMIT-max-output-bytes", "hands a Reader exactly max_output_bytes and then refuses the next byte, in each format" do
      stream = zeros_stream(1_000)
      exact = Limits.custom(max_output_bytes: 1_000_i64)
      short = Limits.custom(max_output_bytes: 999_i64)
      in_each_format(stream).each do |format, input|
        {1, 7, 4_096}.each do |chunk_size|
          output, error = read_through(reader(format, input, exact, chunk_size))
          error.should be_nil
          output.should eq(stream.expected)

          # The Reader may hold back the run that reaches the limit; what
          # it hands over is a prefix of the output, never past the limit.
          output, error = read_through(reader(format, input, short, chunk_size))
          output.should eq(stream.expected[0, output.size])
          output.size.should be <= 999
          error.should be_a(Mica::Deflate::DecodeLimitError)
          error.as(Mica::Deflate::DecodeLimitError).detail.should eq("Output would pass max_output_bytes (999)")
        end
        expect_limit_error("max_output_bytes", "Output would pass max_output_bytes (999)") { decode(format, input, short) }
      end
    end
  end

  describe "max_ratio" do
    it_satisfies "DEFLATE-LIMIT-max-ratio", "accepts 1 and Int64::MAX and refuses 0" do
      Limits.custom(max_ratio: 1_i64).max_ratio.should eq(1)
      Limits.custom(max_ratio: Int64::MAX).max_ratio.should eq(Int64::MAX)
      expect_constructor_error("max_ratio must be positive") { Limits.custom(max_ratio: 0_i64) }
      expect_constructor_error("max_ratio must be positive") { Limits.custom(max_ratio: -1_i64) }
    end

    it_satisfies "DEFLATE-LIMIT-max-ratio", "lets 2 MiB of stored blocks through at a ratio of 1, since stored output never outgrows its input" do
      data = DeflateConformance.sample_bytes(2_097_152)
      stream = DeflateConformance.deflate do |deflate|
        offset = 0
        while offset < data.size
          size = Math.min(65_535, data.size - offset)
          deflate.stored(data[offset, size], final: offset + size == data.size)
          offset += size
        end
      end
      ratio_one = Limits.custom(max_ratio: 1_i64)
      Mica::Deflate.decode(stream.to_slice, limits: ratio_one, timeout: nil).should eq(data)
      read_through(reader(DeflateConformance::Format::Raw, stream.to_slice, ratio_one)).should eq({data, nil})
    end

    it_satisfies "DEFLATE-LIMIT-max-ratio", "lets exactly RATIO_GRACE_BYTES of output through at any ratio and checks the next byte, in each format" do
      Limits::RATIO_GRACE_BYTES.should eq(1_048_576)
      two_to_one = Limits.custom(max_ratio: 2_i64)
      in_each_format(zeros_stream(1_048_576)).each do |format, input|
        decode(format, input, two_to_one).size.should eq(1_048_576)
        output, error = read_through(reader(format, input, two_to_one))
        error.should be_nil
        output.size.should eq(1_048_576)
      end
      in_each_format(zeros_stream(1_048_577)).each do |format, input|
        expect_limit_error("max_ratio", /\AOutput grew past max_ratio \(2:1\): 1048577 bytes from \d+\z/) { decode(format, input, two_to_one) }
        _, error = read_through(reader(format, input, two_to_one))
        error.should be_a(Mica::Deflate::DecodeLimitError)
        error.as(Mica::Deflate::DecodeLimitError).limit.should eq("max_ratio")
      end
    end

    it_satisfies "DEFLATE-LIMIT-max-ratio", "allows output of exactly max_ratio times the input past 1 MiB and refuses it at max_ratio - 1" do
      # A stored block of 1,000 bytes (1,005 bytes of input), then a fixed
      # block of k references of 258 bytes at distance 1 (3 header bits,
      # 13 bits per reference, 7 for the end of block). The ratio climbs
      # with every reference, so the last check is the highest. Pick the
      # first k past 1 MiB whose output is an exact multiple of the input.
      references = 4_065
      input_size = ->(count : Int32) { 1_005 + (3 + 13 * count + 7 + 7) // 8 }
      until (1_000 + 258 * references) % input_size.call(references) == 0
        references += 1
      end
      stream = DeflateConformance.deflate do |deflate|
        deflate.stored(DeflateConformance.sample_bytes(1_000))
        deflate.fixed(final: true) { |block| references.times { block.match(258, 1) } }
      end
      stream.to_slice.size.should eq(input_size.call(references))
      stream.expected.size.should be > Limits::RATIO_GRACE_BYTES
      ratio = (stream.expected.size // stream.to_slice.size).to_i64
      (ratio * stream.to_slice.size).should eq(stream.expected.size)

      exact = Limits.custom(max_ratio: ratio)
      Mica::Deflate.decode(stream.to_slice, limits: exact, timeout: nil).should eq(stream.expected)
      read_through(reader(DeflateConformance::Format::Raw, stream.to_slice, exact)).should eq({stream.expected, nil})
      tighter = Limits.custom(max_ratio: ratio - 1)
      # An earlier check, partway through the references, may be the one
      # that passes ratio - 1.
      expect_limit_error("max_ratio", /\AOutput grew past max_ratio \(#{ratio - 1}:1\): \d+ bytes from \d+\z/) do
        Mica::Deflate.decode(stream.to_slice, limits: tighter, timeout: nil)
      end
      _, error = read_through(reader(DeflateConformance::Format::Raw, stream.to_slice, tighter))
      error.as(Mica::Deflate::DecodeLimitError).limit.should eq("max_ratio")
    end

    it_satisfies "DEFLATE-LIMIT-max-ratio", "checks the ratio without overflow at the largest max_ratio" do
      huge = Limits.custom(max_ratio: Int64::MAX)
      in_each_format(zeros_stream(2_097_152)).each do |format, input|
        decode(format, input, huge).size.should eq(2_097_152)
      end
    end
  end

  describe "max_window_bytes" do
    it_satisfies "DEFLATE-LIMIT-max-window-bytes", "accepts 1 and 32,768 and refuses 0 and 32,769" do
      Limits.custom(max_window_bytes: 1).max_window_bytes.should eq(1)
      Limits.custom(max_window_bytes: 32_768).max_window_bytes.should eq(32_768)
      expect_constructor_error("max_window_bytes must be between 1 and 32768") { Limits.custom(max_window_bytes: 0) }
      expect_constructor_error("max_window_bytes must be between 1 and 32768") { Limits.custom(max_window_bytes: 32_769) }
    end

    it_satisfies "DEFLATE-LIMIT-max-window-bytes", "allows a back reference of 1 byte under a window of 1 and refuses one of 2, raw and gzip" do
      one = Limits.custom(max_window_bytes: 1)
      inside = DeflateConformance.deflate(&.fixed(final: true, &.literal(0x61).match(3, 1)))
      outside = DeflateConformance.deflate(&.fixed(final: true, &.literals("ab").match(3, 2)))
      # A zlib header declares at least 256 bytes (CINFO 0), so zlib
      # streams meet a window below 256 at the header; see the CINFO spec.
      in_each_format(inside).reject(DeflateConformance::Format::Zlib).each do |format, input|
        decode(format, input, one).should eq("aaaa".to_slice)
        read_through(reader(format, input, one, 1)).should eq({"aaaa".to_slice, nil})
      end
      in_each_format(outside).reject(DeflateConformance::Format::Zlib).each do |format, input|
        decode(format, input, LIMITS_FULL_WINDOW).should eq("ababa".to_slice)
        expect_limit_error("max_window_bytes", "Back reference of 2 bytes passes max_window_bytes (1)") { decode(format, input, one) }
        output, error = read_through(reader(format, input, one, 1))
        error.as(Mica::Deflate::DecodeLimitError).detail.should eq("Back reference of 2 bytes passes max_window_bytes (1)")
        output.size.should be <= 2
      end
      zlib = DeflateConformance.zlib_stream(inside.to_slice, inside.expected, compression_info: 0)
      expect_limit_error("max_window_bytes", "The zlib header declares a 256-byte window, over max_window_bytes (1)") do
        Mica::Zlib.decode(zlib, limits: one, timeout: nil)
      end
    end

    it_satisfies "DEFLATE-LIMIT-max-window-bytes", "allows a back reference of 32,768 bytes under the largest window" do
      full = Limits.custom(max_window_bytes: 32_768)
      stream = DeflateConformance.deflate do |deflate|
        deflate.stored(DeflateConformance.sample_bytes(40_000))
        deflate.fixed(final: true, &.match(258, 32_768))
      end
      Mica::Deflate.decode(stream.to_slice, limits: full, timeout: nil).should eq(stream.expected)
      read_through(reader(DeflateConformance::Format::Raw, stream.to_slice, full, 7)).should eq({stream.expected, nil})
      narrower = Limits.custom(max_window_bytes: 32_767)
      expect_limit_error("max_window_bytes", "Back reference of 32768 bytes passes max_window_bytes (32767)") do
        Mica::Deflate.decode(stream.to_slice, limits: narrower, timeout: nil)
      end
    end

    it_satisfies "DEFLATE-LIMIT-max-window-bytes", "allows a zlib header declaring a 256-byte window at 256 and refuses it at 255" do
      stream = DeflateConformance.deflate(&.fixed(final: true, &.literals("abc")))
      cinfo_zero = DeflateConformance.zlib_stream(stream.to_slice, stream.expected, compression_info: 0)
      at_256 = Limits.custom(max_window_bytes: 256)
      at_255 = Limits.custom(max_window_bytes: 255)
      Mica::Zlib.decode(cinfo_zero, limits: at_256, timeout: nil).should eq("abc".to_slice)
      read_through(reader(DeflateConformance::Format::Zlib, cinfo_zero, at_256, 1)).should eq({"abc".to_slice, nil})
      message = "The zlib header declares a 256-byte window, over max_window_bytes (255)"
      expect_limit_error("max_window_bytes", message) { Mica::Zlib.decode(cinfo_zero, limits: at_255, timeout: nil) }
      output, error = read_through(reader(DeflateConformance::Format::Zlib, cinfo_zero, at_255, 1))
      output.should eq(Bytes.empty)
      error.as(Mica::Deflate::DecodeLimitError).detail.should eq(message)

      # CINFO 7 declares 32,768 bytes, the largest window.
      cinfo_seven = DeflateConformance.zlib_stream(stream.to_slice, stream.expected, compression_info: 7)
      Mica::Zlib.decode(cinfo_seven, limits: Limits.custom(max_window_bytes: 32_768), timeout: nil).should eq("abc".to_slice)
      expect_limit_error("max_window_bytes", "The zlib header declares a 32768-byte window, over max_window_bytes (32767)") do
        Mica::Zlib.decode(cinfo_seven, limits: Limits.custom(max_window_bytes: 32_767), timeout: nil)
      end
    end
  end

  describe "max_members" do
    it_satisfies "DEFLATE-LIMIT-max-members", "accepts 1 and Int32::MAX and refuses 0" do
      Limits.custom(max_members: 1).max_members.should eq(1)
      Limits.custom(max_members: Int32::MAX).max_members.should eq(Int32::MAX)
      expect_constructor_error("max_members must be positive") { Limits.custom(max_members: 0) }
      expect_constructor_error("max_members must be positive") { Limits.custom(max_members: -1) }
    end

    it_satisfies "DEFLATE-LIMIT-max-members", "allows one gzip member under a limit of 1 and refuses a second, one-shot and through a Reader" do
      one = Limits.custom(max_members: 1)
      single = gzip_of("one")
      two = DeflateConformance.join(gzip_of("one"), gzip_of("two"))
      Mica::Gzip.decode(single, limits: one, timeout: nil).should eq("one".to_slice)
      read_through(reader(DeflateConformance::Format::Gzip, single, one, 1)).should eq({"one".to_slice, nil})
      expect_limit_error("max_members", "More than max_members (1) members") { Mica::Gzip.decode(two, limits: one, timeout: nil) }
      {1, 4_096}.each do |chunk_size|
        output, error = read_through(reader(DeflateConformance::Format::Gzip, two, one, chunk_size))
        output.should eq("one".to_slice)
        error.as(Mica::Deflate::DecodeLimitError).detail.should eq("More than max_members (1) members")
      end
    end
  end

  describe "max_metadata_bytes" do
    it_satisfies "DEFLATE-LIMIT-max-metadata-bytes", "accepts 0 and Int32::MAX and refuses -1" do
      Limits.custom(max_metadata_bytes: 0).max_metadata_bytes.should eq(0)
      Limits.custom(max_metadata_bytes: Int32::MAX).max_metadata_bytes.should eq(Int32::MAX)
      expect_constructor_error("max_metadata_bytes must not be negative") { Limits.custom(max_metadata_bytes: -1) }
    end

    it_satisfies "DEFLATE-LIMIT-max-metadata-bytes", "allows empty FEXTRA, FNAME and FCOMMENT under a limit of 0 and refuses one byte in any of them" do
      zero = Limits.custom(max_metadata_bytes: 0)
      empty_fields = gzip_of("ok", extra: Bytes.empty, file_name: Bytes.empty, comment: Bytes.empty)
      Mica::Gzip.decode(empty_fields, limits: zero, timeout: nil).should eq("ok".to_slice)
      read_through(reader(DeflateConformance::Format::Gzip, empty_fields, zero, 1)).should eq({"ok".to_slice, nil})
      Mica::Gzip.decode(gzip_of("ok"), limits: Mica::Deflate::DecodeLimits::WEBSOCKET_MESSAGE, timeout: nil).should eq("ok".to_slice)
      {
        gzip_of("no", extra: Bytes[0]),
        gzip_of("no", file_name: Bytes[0x61]),
        gzip_of("no", comment: Bytes[0x62]),
      }.each do |input|
        expect_limit_error("max_metadata_bytes", "gzip header fields pass max_metadata_bytes (0)") { Mica::Gzip.decode(input, limits: zero, timeout: nil) }
        output, error = read_through(reader(DeflateConformance::Format::Gzip, input, zero, 1))
        output.should eq(Bytes.empty)
        error.as(Mica::Deflate::DecodeLimitError).detail.should eq("gzip header fields pass max_metadata_bytes (0)")
      end
    end

    it_satisfies "DEFLATE-LIMIT-max-metadata-bytes", "allows FEXTRA, FNAME and FCOMMENT that sum to exactly the limit and refuses one byte more" do
      limit = Limits.custom(max_metadata_bytes: 30)
      exact = gzip_of("ok", extra: Bytes.new(10), file_name: Bytes.new(10, 0x61_u8), comment: Bytes.new(10, 0x62_u8))
      over = gzip_of("no", extra: Bytes.new(10), file_name: Bytes.new(10, 0x61_u8), comment: Bytes.new(11, 0x62_u8))
      Mica::Gzip.decode(exact, limits: limit, timeout: nil).should eq("ok".to_slice)
      read_through(reader(DeflateConformance::Format::Gzip, exact, limit, 3)).should eq({"ok".to_slice, nil})
      expect_limit_error("max_metadata_bytes", "gzip header fields pass max_metadata_bytes (30)") { Mica::Gzip.decode(over, limits: limit, timeout: nil) }
      _, error = read_through(reader(DeflateConformance::Format::Gzip, over, limit, 3))
      error.as(Mica::Deflate::DecodeLimitError).limit.should eq("max_metadata_bytes")
    end
  end

  describe "the work allowance" do
    it_satisfies "DEFLATE-LIMIT-work-budget", "accepts 0 for work_per_unit, base_work and work_ceiling and refuses -1 for each" do
      zero = Limits.custom(work_per_unit: 0_i64, base_work: 0_i64, work_ceiling: 0_i64)
      {zero.work_per_unit, zero.base_work, zero.work_ceiling}.should eq({0, 0, 0})
      Limits.custom(work_per_unit: Int64::MAX, base_work: Int64::MAX, work_ceiling: Int64::MAX).work_ceiling.should eq(Int64::MAX)
      expect_constructor_error("work_per_unit must not be negative") { Limits.custom(work_per_unit: -1_i64) }
      expect_constructor_error("base_work must not be negative") { Limits.custom(base_work: -1_i64) }
      expect_constructor_error("work_ceiling must not be negative") { Limits.custom(work_ceiling: -1_i64) }
    end

    it_satisfies "DEFLATE-LIMIT-work-budget", "decodes a stream under a ceiling of exactly its cost and refuses it one operation lower, in each format" do
      stream = zeros_stream(5_000)
      in_each_format(stream).each do |format, input|
        # The smallest ceiling the stream decodes under is its cost.
        low = 0_i64
        high = 1_000_000_i64
        decode(format, input, Limits.custom(work_ceiling: high)).should eq(stream.expected)
        while low < high
          middle = (low + high) // 2
          begin
            decode(format, input, Limits.custom(work_ceiling: middle))
            high = middle
          rescue Mica::WorkBudgetExceededError
            low = middle + 1
          end
        end
        cost = low
        cost.should be > 0
        decode(format, input, Limits.custom(work_ceiling: cost)).should eq(stream.expected)
        read_through(reader(format, input, Limits.custom(work_ceiling: cost))).should eq({stream.expected, nil})

        error = expect_raises(Mica::WorkBudgetExceededError, /\AWork budget exhausted/) do
          decode(format, input, Limits.custom(work_ceiling: cost - 1))
        end
        error.allowance.should eq(cost - 1)
        error.operations.should be > cost - 1
        _, error = read_through(reader(format, input, Limits.custom(work_ceiling: cost - 1)))
        error.should be_a(Mica::WorkBudgetExceededError)
        error.as(Mica::WorkBudgetExceededError).allowance.should eq(cost - 1)
      end
    end

    it_satisfies "DEFLATE-LIMIT-work-budget", "refuses even the empty stream under a zero allowance, since reading its block header costs work" do
      zero = Limits.custom(work_per_unit: 0_i64, base_work: 0_i64, work_ceiling: 0_i64)
      expect_raises(Mica::WorkBudgetExceededError, /\AWork budget exhausted/) do
        Mica::Deflate.decode(empty_stream.to_slice, limits: zero, timeout: nil)
      end
    end
  end

  describe "timeout" do
    # nil means no deadline; a span is a deadline measured from the start
    # of the decode, and one that has passed (zero or below) when the
    # decode starts refuses it before any output.
    stream = zeros_stream(200_000)

    context "at the boundary: nil and Time::Span::MAX" do
      it_satisfies "DEFLATE-LIMIT-deadline", "decodes with no deadline and with the longest span, one-shot and through a Reader, in each format" do
        in_each_format(stream).each do |format, input|
          {nil, Time::Span::MAX}.each do |timeout|
            decode(format, input, timeout).should eq(stream.expected)
            read_through(reader(format, input, timeout)).should eq({stream.expected, nil})
          end
        end
      end
    end

    context "just past the boundary: zero and -1 ns" do
      it_satisfies "DEFLATE-LIMIT-deadline", "refuses a zero timeout and one of -1 ns at the start, one-shot and when a Reader is made, in each format" do
        in_each_format(stream).each do |format, input|
          {Time::Span.zero => "0.0", -1.nanosecond => "-1.0e-6"}.each do |timeout, milliseconds|
            error = expect_raises(Mica::DeadlineExceededError) { decode(format, input, timeout) }
            error.message.should match(deadline_message(milliseconds))
            error.byte_offset.should eq(0)

            # The Reader checks the deadline as it starts, so it is never made.
            error = expect_raises(Mica::DeadlineExceededError) { reader(format, input, timeout) }
            error.message.should match(deadline_message(milliseconds))
          end
        end
      end
    end
  end
end
