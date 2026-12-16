require "./support"

# A hand-driven peer for the connection core's specs: it writes frames
# (including ones a real encoder never would) into a `Connection` and parses
# what the connection sends back.
module ConnectionSpec
  alias H2 = Mica::HTTP2
  alias Header = Mica::HPACK::Header

  # The largest frame the test peer accepts from the connection.
  PEER_FRAME_LIMITS = H2::FrameLimits.custom(max_frame_size: H2::LARGEST_MAX_FRAME_SIZE,
    max_header_block_bytes: 1 << 24, max_continuation_frames: 1 << 20)

  def self.header(name : String, value : String) : Header
    Header.new(name, value)
  end

  # A valid GET request's fields.
  def self.request(path : String = "/", method : String = "GET") : Array(Header)
    [header(":method", method), header(":scheme", "https"), header(":path", path),
     header(":authority", "example.com")]
  end

  def self.response(status : String = "200") : Array(Header)
    [header(":status", status)]
  end

  # Returns the bytes of *list_of_frames*.
  def self.bytes(*list_of_frames : H2::Frame) : Bytes
    io = IO::Memory.new
    list_of_frames.each { |frame| frame.write(io, max_frame_size: H2::LARGEST_MAX_FRAME_SIZE) }
    io.to_slice
  end

  # The peer of a `Connection` under test.
  class Peer
    getter connection : H2::Connection
    getter encoder : Mica::HPACK::Encoder
    getter decoder : Mica::HPACK::Decoder
    getter list_of_events = [] of H2::Event
    @parser : H2::FrameParser

    # *role* is the role of the connection under test; the peer plays the
    # other one. With *handshake* the peer sends its preface and an empty
    # SETTINGS frame and reads the connection's SETTINGS.
    def initialize(role : H2::Role = H2::Role::Server, limits : H2::ConnectionLimits = H2::ConnectionLimits::PUBLIC_SERVER,
                   handshake : Bool = true, @huffman : Bool = false)
      @connection = H2::Connection.new(role, limits)
      @encoder = Mica::HPACK::Encoder.new(huffman: @huffman)
      @decoder = Mica::HPACK::Decoder.new(limits: Mica::HPACK::DecodeLimits.custom(max_header_list_bytes: 1 << 20,
        max_header_block_bytes: 1 << 24))
      @parser = H2::FrameParser.new(limits: PEER_FRAME_LIMITS, expect_preface: role.client?)
      return unless handshake
      if role.server?
        send_bytes(H2::PREFACE)
      end
      send(H2::SettingsFrame.new)
      frames.first.should be_a(H2::SettingsFrame)
      send(H2::SettingsFrame.new(ack: true))
    end

    # Feeds raw bytes to the connection and returns its events.
    def send_bytes(bytes : Bytes) : Array(H2::Event)
      events = @connection.receive_data(bytes)
      @list_of_events.concat(events)
      events
    end

    # Feeds frames to the connection and returns its events.
    def send(*list_of_frames : H2::Frame) : Array(H2::Event)
      send_bytes(ConnectionSpec.bytes(*list_of_frames))
    end

    # Returns an encoded header block.
    def block(list_of_headers : Array(Header)) : Bytes
      @encoder.encode(list_of_headers)
    end

    def headers(stream_id : Int, list_of_headers : Array(Header) = ConnectionSpec.request, *, end_stream : Bool = true,
                end_headers : Bool = true, priority : H2::Priority? = nil) : H2::HeadersFrame
      H2::HeadersFrame.new(stream_id.to_u32, block(list_of_headers), end_stream: end_stream, end_headers: end_headers,
        priority: priority)
    end

    # Sends a request on *stream_id* and returns the events.
    def request(stream_id : Int, list_of_headers : Array(Header) = ConnectionSpec.request,
                end_stream : Bool = true) : Array(H2::Event)
      send(headers(stream_id, list_of_headers, end_stream: end_stream))
    end

    # Returns the frames the connection queued since the last call.
    def frames : Array(H2::Frame)
      list_of_frames = [] of H2::Frame
      @parser.feed(@connection.data_to_send) { |frame| list_of_frames << frame }
      list_of_frames
    end

    # Returns the decoded header blocks in *list_of_frames* (HEADERS plus
    # CONTINUATION), in order.
    def header_blocks(list_of_frames : Array(H2::Frame)) : Array(Array(Header))
      list_of_blocks = [] of Array(Header)
      buffer = IO::Memory.new
      list_of_frames.each do |frame|
        if frame.is_a?(H2::HeadersFrame)
          buffer = IO::Memory.new
          buffer.write(frame.field_block)
          list_of_blocks << @decoder.decode(buffer.to_slice) if frame.end_headers?
        elsif frame.is_a?(H2::ContinuationFrame)
          buffer.write(frame.field_block)
          list_of_blocks << @decoder.decode(buffer.to_slice) if frame.end_headers?
        end
      end
      list_of_blocks
    end
  end

  # Parses bytes a connection sent (after any preface).
  def self.frames_of(bytes : Bytes) : Array(H2::Frame)
    list_of_frames = [] of H2::Frame
    H2::FrameParser.new(limits: PEER_FRAME_LIMITS, expect_preface: false).feed(bytes) { |frame| list_of_frames << frame }
    list_of_frames
  end

  # Returns the GOAWAY in *list_of_frames*, if any.
  def self.goaway(list_of_frames : Array(H2::Frame)) : H2::GoawayFrame?
    list_of_frames.each { |frame| return frame if frame.is_a?(H2::GoawayFrame) }
    nil
  end

  # Returns the error code of the connection's GOAWAY.
  def self.goaway_code(list_of_frames : Array(H2::Frame)) : H2::ErrorCode?
    if frame = goaway(list_of_frames)
      frame.error_code
    end
  end

  # Returns {stream id, code} of every RST_STREAM in *list_of_frames*.
  def self.resets(list_of_frames : Array(H2::Frame)) : Array({Int32, H2::ErrorCode?})
    list_of_frames.compact_map do |frame|
      {frame.stream_id.to_i32, frame.error_code} if frame.is_a?(H2::RstStreamFrame)
    end
  end

  # Returns the events of type *type*.
  def self.of_type(events : Array(H2::Event), type : T.class) : Array(T) forall T
    events.compact_map { |event| event.as?(T) }
  end

  # Returns the event's class names, for compact order checks.
  def self.names(events : Array(H2::Event)) : Array(String)
    events.map(&.class.name.split("::").last)
  end

  # What one connection did with a frame sequence: "connection CODE",
  # "stream ID CODE" (RST_STREAM), or "ok".
  def self.answer(peer : Peer, *list_of_frames : H2::Frame) : String
    answer_bytes(peer, bytes(*list_of_frames))
  end

  def self.answer_bytes(peer : Peer, bytes : Bytes) : String
    peer.send_bytes(bytes)
    list_of_frames = peer.frames
    if code = goaway_code(list_of_frames)
      return "connection #{code}" unless code.no_error?
    end
    list_of_resets = resets(list_of_frames)
    if reset = list_of_resets.first?
      return "stream #{reset[0]} #{reset[1]}"
    end
    "ok"
  end
end

# Lets a spec end a connection with a detail of a length it chooses: no
# error the peer can cause carries a detail longer than
# `Connection::MAX_DEBUG_DATA_BYTES`.
class Mica::HTTP2::Connection
  # :nodoc:
  # Ends the connection as a connection error with *detail* does, and
  # returns the events that queues. For specs only.
  def end_with_error_for_spec(error_code : ErrorCode, detail : String) : Array(Event)
    connection_error(error_code, detail)
    events = @events
    @events = [] of Event
    events
  end
end
