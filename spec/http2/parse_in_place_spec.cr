require "./connection_support"

private alias H2 = Mica::HTTP2
private alias C = ConnectionSpec
private alias Peer = ConnectionSpec::Peer

# Feeds *bytes* to *peer*'s connection in two reads split at *offset*; each
# read is a fresh copy, overwritten once receive_data returns, as a server
# reuses its read buffer. Returns every event.
private def receive_split(peer : Peer, bytes : Bytes, offset : Int32) : Array(H2::Event)
  events = [] of H2::Event
  {bytes[0, offset], bytes[offset, bytes.size - offset]}.each do |part|
    chunk = part.dup
    events.concat(peer.connection.receive_data(chunk))
    chunk.fill(0xAA_u8)
  end
  events
end

private def path_of(events : Array(H2::Event)) : String?
  events.each do |event|
    if event.is_a?(H2::RequestReceived)
      header = event.headers.find { |field| field.name == ":path" }
      return header.value if header
    end
  end
  nil
end

private def data_of(events : Array(H2::Event)) : Bytes
  io = IO::Memory.new
  events.each { |event| io.write(event.data) if event.is_a?(H2::DataReceived) }
  io.to_slice
end

# Returns true when *view* lies inside *chunk*'s memory.
private def inside?(view : Bytes, chunk : Bytes) : Bool
  chunk.to_unsafe <= view.to_unsafe && view.to_unsafe + view.size <= chunk.to_unsafe + chunk.size
end

describe "Mica::HTTP2::FrameParser#feed_in_place with a frame waiting" do
  it_satisfies "H2-API-parse-in-place", "copies only the bytes that complete the waiting frame and parses the rest of the chunk where it lies" do
    parser = H2::FrameParser.new(limits: H2::FrameLimits::PUBLIC_SERVER, expect_preface: false, lends_field_blocks: true)
    first = H2::HeadersFrame.new(1_u32, Bytes.new(600, 1_u8)).to_slice(max_frame_size: 16_384)
    second = H2::HeadersFrame.new(3_u32, Bytes.new(700, 2_u8)).to_slice(max_frame_size: 16_384)
    # The first frame arrives in two reads; the second read also carries
    # the whole second frame.
    head = first[0, 100].dup
    parser.feed_in_place(head) { parser.next_frame.should be_nil }
    chunk = (first[100, first.size - 100] + second).dup
    list_of_blocks = [] of {UInt32, Bool}
    parser.feed_in_place(chunk) do
      while frame = parser.next_frame
        if frame.is_a?(H2::HeadersFrame)
          list_of_blocks << {frame.stream_id, inside?(frame.field_block, chunk)}
        end
      end
    end
    # The first frame's block is the parser's copy; the second is a view
    # of the chunk.
    list_of_blocks.should eq [{1_u32, false}, {3_u32, true}]
    parser.retained_bytesize.should be <= H2::FrameParser::RETAINED_BUFFER_BYTESIZE
  end

  it_satisfies "H2-API-parse-in-place", "holds one full-size frame, no more, while full-size DATA frames arrive in reads of 16,383 bytes" do
    parser = H2::FrameParser.new(limits: H2::FrameLimits::PUBLIC_SERVER, expect_preface: false)
    frame = H2::DataFrame.new(1_u32, Bytes.new(16_384, 3_u8)).to_slice(max_frame_size: 16_384)
    stream = IO::Memory.new
    8.times { stream.write(frame) }
    bytes = stream.to_slice
    list_of_sizes = [] of Int32
    frame_count = 0
    offset = 0
    while offset < bytes.size
      size = Math.min(16_383, bytes.size - offset)
      chunk = bytes[offset, size].dup
      parser.feed_in_place(chunk) do
        while data_frame = parser.next_frame
          data_frame.should be_a(H2::DataFrame)
          data_frame.data.should eq Bytes.new(16_384, 3_u8) if data_frame.is_a?(H2::DataFrame)
          frame_count += 1
        end
      end
      chunk.fill(0_u8)
      offset += size
      list_of_sizes << parser.retained_bytesize
    end
    frame_count.should eq 8
    # One 16,393-byte buffer, reused from read to read, let go at the end.
    list_of_sizes.should eq [16_393] * 8 + [0]
    parser.max_retained_bytesize.should eq 16_393
  end

  it_satisfies "H2-API-parse-in-place", "lets a full-size frame's buffer go when the frame left waiting after it is small" do
    parser = H2::FrameParser.new(limits: H2::FrameLimits::PUBLIC_SERVER, expect_preface: false)
    large = H2::DataFrame.new(1_u32, Bytes.new(16_384, 4_u8)).to_slice(max_frame_size: 16_384)
    small = H2::DataFrame.new(1_u32, Bytes.new(200, 5_u8)).to_slice(max_frame_size: 16_384)
    list_of_frame_sizes = [] of Int32
    {large[0, 10_000], large[10_000, large.size - 10_000] + small[0, 100]}.each do |part|
      chunk = part.dup
      parser.feed_in_place(chunk) do
        while frame = parser.next_frame
          list_of_frame_sizes << frame.data.size if frame.is_a?(H2::DataFrame)
        end
      end
      chunk.fill(0_u8)
    end
    list_of_frame_sizes.should eq [16_384]
    # Only the small frame's carry-over: its 100 bytes, with room for the rest.
    parser.retained_bytesize.should eq small.size
  end

  it_satisfies "H2-API-parse-in-place", "keeps no more than max_retained_bytesize for a frame header declaring 16 MiB that arrives in pieces" do
    parser = H2::FrameParser.new(limits: H2::FrameLimits::PUBLIC_SERVER, expect_preface: false, lends_field_blocks: true)
    header = Bytes[0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01]
    list_of_sizes = [] of Int32
    {header[0, 5], header[5, 4], Bytes.new(100, 7_u8)}.each do |part|
      chunk = part.dup
      parser.feed_in_place(chunk) do
        parser.next_frame
      rescue H2::FrameError
      end
      chunk.fill(0xAA_u8)
      list_of_sizes << parser.retained_bytesize
    end
    # The oversize frame fails; its declared length is never allocated.
    list_of_sizes.max.should be <= parser.max_retained_bytesize
  end

  it_satisfies "H2-API-parse-in-place", "keeps the rest of the chunk when the block stops after the waiting frame, and lends no stale view later" do
    parser = H2::FrameParser.new(limits: H2::FrameLimits::PUBLIC_SERVER, expect_preface: false, lends_field_blocks: true)
    first = H2::PingFrame.new(1_u64).to_slice(max_frame_size: 16_384)
    second = H2::PingFrame.new(2_u64).to_slice(max_frame_size: 16_384)
    third = H2::PingFrame.new(3_u64).to_slice(max_frame_size: 16_384)
    head = first[0, 5].dup
    parser.feed_in_place(head) { parser.next_frame.should be_nil }
    chunk = (first[5, first.size - 5] + second).dup
    # The block takes only the completed frame, as a caller that stops (or
    # raises) after one frame does.
    list_of_opaque = [] of UInt64
    parser.feed_in_place(chunk) do
      frame = parser.next_frame
      list_of_opaque << frame.opaque_data if frame.is_a?(H2::PingFrame)
    end
    chunk.fill(0xAA_u8)
    # Later input arrives through plain feed: the parser must not lend a
    # view of the reused chunk.
    parser.feed(third)
    while frame = parser.next_frame
      list_of_opaque << frame.opaque_data if frame.is_a?(H2::PingFrame)
    end
    list_of_opaque.should eq [1_u64, 2_u64, 3_u64]
  end
end

describe "Mica::HTTP2::Connection parses each read in place" do
  it_satisfies "H2-API-parse-in-place", "keeps no parser buffer after reads of whole frames" do
    peer = Peer.new
    peer.request(1)
    peer.connection.@parser.retained_bytesize.should eq 0
  end

  it_satisfies "H2-API-parse-in-place", "gives the same request for a HEADERS frame split at every offset, each read reused" do
    path = "/a-path-long-enough-to-span-a-split-#{"p" * 40}"
    size = C.bytes(Peer.new.headers(1, C.request(path))).size
    (1...size).each do |offset|
      peer = Peer.new
      bytes = C.bytes(peer.headers(1, C.request(path)))
      path_of(receive_split(peer, bytes, offset)).should eq path
    end
  end

  it_satisfies "H2-API-parse-in-place", "gives the same request for HEADERS plus CONTINUATION split at every offset, each read reused" do
    path = "/continued-#{"c" * 60}"
    (1...80).each do |offset|
      peer = Peer.new
      block = peer.block(C.request(path))
      first = H2::HeadersFrame.new(1_u32, block[0, 20], end_stream: true, end_headers: false)
      second = H2::ContinuationFrame.new(1_u32, block[20, block.size - 20], end_headers: true)
      bytes = C.bytes(first, second)
      next if offset >= bytes.size
      path_of(receive_split(peer, bytes, offset)).should eq path
    end
  end

  it_satisfies "H2-API-parse-in-place", "gives the same body for a padded DATA frame split at every offset, events kept past the read" do
    body = Bytes.new(300) { |index| (index % 251).to_u8 }
    padded_frame = H2::DataFrame.new(1_u32, body, end_stream: true, padding: 17_u8)
    (1...C.bytes(padded_frame).size).each do |offset|
      peer = Peer.new
      peer.request(1, end_stream: false)
      data_of(receive_split(peer, C.bytes(padded_frame), offset)).should eq body
    end
  end

  it_satisfies "H2-API-parse-in-place", "keeps a GOAWAY's debug data intact after the read it came in is reused" do
    peer = Peer.new
    chunk = C.bytes(H2::GoawayFrame.new(0_u32, H2::ErrorCode::NoError, "going away now".to_slice)).dup
    events = peer.connection.receive_data(chunk)
    chunk.fill(0xAA_u8)
    terminated = events.find(&.is_a?(H2::ConnectionTerminated))
    if terminated.is_a?(H2::ConnectionTerminated)
      String.new(terminated.additional_data).should eq "going away now"
    else
      fail "no ConnectionTerminated event"
    end
  end

  it_satisfies "H2-API-reuse", "counts a partial frame's carry-over, sized to that frame, in retained_bytesize" do
    peer = Peer.new
    peer.request(1, end_stream: false)
    before = peer.connection.retained_bytesize
    frame = C.bytes(H2::DataFrame.new(1_u32, Bytes.new(2_000), end_stream: true))
    peer.connection.receive_data(frame[0, 1_000].dup) { }
    parser_bytes = peer.connection.@parser.retained_bytesize
    parser_bytes.should eq frame.size
    peer.connection.retained_bytesize.should eq before + parser_bytes
  end

  it_satisfies "H2-API-reuse", "keeps at most MAX_RETAINED_BYTESIZE while a 16,009-byte frame arrives in pieces" do
    peer = Peer.new
    peer.request(1, end_stream: false)
    frame = C.bytes(H2::DataFrame.new(1_u32, Bytes.new(16_000), end_stream: true))
    peer.connection.receive_data(frame[0, 12_000].dup) { }
    peer.connection.receive_data(frame[12_000, 3_000].dup) { }
    peer.connection.@parser.retained_bytesize.should eq 16_009
    peer.connection.retained_bytesize.should be <= H2::Connection::MAX_RETAINED_BYTESIZE
    peer.connection.max_retained_bytesize.should eq H2::Connection::MAX_RETAINED_BYTESIZE
    peer.connection.receive_data(frame[15_000, frame.size - 15_000].dup) { }
    peer.connection.@parser.retained_bytesize.should eq 0
  end
end

describe "Mica::HTTP2::Connection lends DATA payloads in the block form of receive_data" do
  it_satisfies "H2-API-lent-data", "gives a DATA payload that lay whole in the read as a view of the read, with no copy" do
    peer = Peer.new
    peer.request(1, end_stream: false)
    body = Bytes.new(2_508) { |index| (index % 251).to_u8 }
    chunk = C.bytes(H2::DataFrame.new(1_u32, body, end_stream: false)).dup
    list_of_views = [] of {Bool, Bytes}
    peer.connection.receive_data(chunk) do |event|
      list_of_views << {inside?(event.data, chunk), event.data.dup} if event.is_a?(H2::DataReceived)
    end
    list_of_views.should eq [{true, body}]
  end

  it_satisfies "H2-API-lent-data", "gives a DATA frame that arrived in pieces its own copy, which survives the reads being reused" do
    peer = Peer.new
    peer.request(1, end_stream: false)
    body = Bytes.new(2_508) { |index| (index % 251).to_u8 }
    frame = C.bytes(H2::DataFrame.new(1_u32, body, end_stream: false))
    list_of_kept = [] of Bytes
    {frame[0, 1_000], frame[1_000, frame.size - 1_000]}.each do |part|
      chunk = part.dup
      peer.connection.receive_data(chunk) do |event|
        if event.is_a?(H2::DataReceived)
          inside?(event.data, chunk).should be_false
          list_of_kept << event.data
        end
      end
      chunk.fill(0xAA_u8)
    end
    list_of_kept.should eq [body]
  end

  it_satisfies "H2-API-lent-data", "gives every DataReceived its own copy from receive_data without a block" do
    peer = Peer.new
    peer.request(1, end_stream: false)
    body = "kept past the read".to_slice
    chunk = C.bytes(H2::DataFrame.new(1_u32, body, end_stream: false)).dup
    events = peer.connection.receive_data(chunk)
    data_received = events.find(&.is_a?(H2::DataReceived))
    if data_received.is_a?(H2::DataReceived)
      inside?(data_received.data, chunk).should be_false
      chunk.fill(0xAA_u8)
      data_received.data.should eq body
    else
      fail "no DataReceived event"
    end
  end
end

describe "Mica::HTTP2::FrameParser#lends_data_payloads?" do
  it_satisfies "H2-API-lent-data", "copies DATA payloads unless asked, and lends only from a chunk feed_in_place lends" do
    bytes = H2::DataFrame.new(1_u32, Bytes.new(40, 7_u8)).to_slice(max_frame_size: 16_384)
    copying = H2::FrameParser.new(limits: H2::FrameLimits::PUBLIC_SERVER, expect_preface: false)
    copying.lends_data_payloads?.should be_false
    chunk = bytes.dup
    copying.feed_in_place(chunk) do
      frame = copying.next_frame.as(H2::DataFrame)
      inside?(frame.data, chunk).should be_false
    end

    lending = H2::FrameParser.new(limits: H2::FrameLimits::PUBLIC_SERVER, expect_preface: false, lends_data_payloads: true)
    chunk = bytes.dup
    lending.feed_in_place(chunk) do
      frame = lending.next_frame.as(H2::DataFrame)
      inside?(frame.data, chunk).should be_true
    end
    # Through #feed the bytes go to the parser's own buffer, which is
    # reused: the payload is a copy.
    lending.feed(bytes)
    frame = lending.next_frame.as(H2::DataFrame)
    lending.feed(H2::DataFrame.new(3_u32, Bytes.new(40, 9_u8)).to_slice(max_frame_size: 16_384))
    lending.next_frame.as(H2::DataFrame).data.should eq Bytes.new(40, 9_u8)
    frame.data.should eq Bytes.new(40, 7_u8)
  end
end
