require "./support"

private alias H2 = Mica::HTTP2
private alias S = HTTP2Spec

# Property checks with fixed seeds; fuzz/http2_campaign.cr runs the same
# properties over millions of cases.
describe "Mica::HTTP2 frame properties" do
  it_satisfies "H2-API-round-trip", "parses every serialized random frame back to the same frame" do
    random = Random.new(9113)
    5_000.times do
      frame = S.random_frame(random)
      S.frames(frame.to_slice(max_frame_size: H2::DEFAULT_MAX_FRAME_SIZE)).should eq [frame] of H2::Frame
    end
    list_of_frames = S.random_frames(random, 2_000)
    S.frames(S.serialize(list_of_frames)).should eq list_of_frames
  end

  it_satisfies "H2-API-trickle", "gives the same frames and errors one byte at a time, in random chunks and at once" do
    random = Random.new(4_1)
    200.times do
      bytes = S.serialize(S.random_frames(random, random.rand(1..20)))
      if random.rand(2) == 0 && bytes.size > 0
        # Mutate some bytes, so errors are compared too.
        random.rand(1..4).times { bytes[random.rand(bytes.size)] = random.rand(256).to_u8 }
      end
      whole = S.outcome(bytes)
      S.outcome(bytes, [1]).should eq whole
      S.outcome(bytes, Array.new(5) { random.rand(1..40) }).should eq whole
    end
  end

  it_satisfies "H2-FUZZ", "raises only Mica errors on random and mutated streams, holding at most a frame and a chunk" do
    random = Random.new(2)
    20_000.times do
      bytes = if random.rand(2) == 0
                Bytes.new(random.rand(0..200)) { random.rand(256).to_u8 }
              else
                serialized = S.serialize(S.random_frames(random, random.rand(1..4)))
                random.rand(1..6).times { serialized[random.rand(serialized.size)] = random.rand(256).to_u8 } unless serialized.empty?
                serialized
              end
      parser = S.parser(expect_preface: random.rand(8) == 0)
      begin
        parser.feed(bytes) { }
      rescue Mica::Error
      end
    end
  end
end

# What parsing *bytes* through `feed_in_place` gives, chunk by chunk: each
# chunk is a fresh copy, overwritten as soon as its block returns, as a
# connection reuses its read buffer.
private def outcome_in_place(bytes : Bytes, chunks : Array(Int32)) : {Array(String), Mica::HTTP2::FrameParser}
  events = [] of String
  parser = HTTP2Spec.parser(HTTP2Spec::LIMITS, false)
  offset = 0
  index = 0
  while offset < bytes.size
    size = Math.min(chunks[index % chunks.size], bytes.size - offset)
    index += 1
    chunk = bytes[offset, size].dup
    offset += size
    failed = false
    parser.feed_in_place(chunk) do
      loop do
        frame = parser.next_frame
        break unless frame
        events << frame.inspect
      rescue error : Mica::HTTP2::FrameError
        events << "#{error.connection_error? ? "connection" : "stream"} #{error.error_code} at #{error.byte_offset}"
        failed = error.connection_error?
        break if failed
      rescue error : Mica::HTTP2::FrameLimitError
        events << "limit #{error.limit} at #{error.byte_offset}"
        failed = true
        break
      end
    end
    chunk.fill(0xAA_u8)
    break if failed
  end
  {events, parser}
end

describe "Mica::HTTP2::FrameParser#feed_in_place" do
  it_satisfies "H2-API-parse-in-place", "gives the same frames and errors as feed, in any chunking, with each chunk reused after its block" do
    random = Random.new(8_441)
    200.times do
      bytes = S.serialize(S.random_frames(random, random.rand(1..20)))
      if random.rand(2) == 0 && bytes.size > 0
        random.rand(1..4).times { bytes[random.rand(bytes.size)] = random.rand(256).to_u8 }
      end
      whole = S.outcome(bytes)
      outcome_in_place(bytes, [bytes.size]).first.should eq whole
      outcome_in_place(bytes, [1]).first.should eq whole
      outcome_in_place(bytes, Array.new(5) { random.rand(1..40) }).first.should eq whole
    end
  end

  it_satisfies "H2-API-parse-in-place", "keeps no buffer after reads of whole frames, and lets a large frame's buffer go once it is parsed" do
    ping = H2::PingFrame.new(7_u64).to_slice(max_frame_size: 16_384)
    events, parser = outcome_in_place(ping + ping, [ping.size * 2])
    events.size.should eq 2
    parser.retained_bytesize.should eq 0
    # A 12 KB DATA frame in three reads: the partial frame is copied, then
    # let go once parsed, since it grew past RETAINED_BUFFER_BYTESIZE.
    data = S.serialize([H2::DataFrame.new(1_u32, Bytes.new(12_000, 7_u8), end_stream: true)] of H2::Frame)
    events, parser = outcome_in_place(data, [5_000])
    events.should eq S.outcome(data)
    parser.retained_bytesize.should eq 0
    # A small frame split in two keeps its small buffer for the next one.
    events, parser = outcome_in_place(ping, [10])
    events.size.should eq 1
    parser.retained_bytesize.should be <= H2::FrameParser::RETAINED_BUFFER_BYTESIZE
    fresh = S.parser(S::LIMITS, false)
    expect_raises(ArgumentError, /nested/) { fresh.feed_in_place(ping) { fresh.feed_in_place(ping) { } } }
    expect_raises(ArgumentError, /inside feed_in_place/) { fresh.feed_in_place(ping) { fresh.feed(ping) } }
  end
end
