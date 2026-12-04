require "./http2_fuzz"

# Frame sequences for the HTTP/2 connection core, shared by
# spec/http2/connection_property_spec.cr and
# fuzz/http2_connection_campaign.cr: a client's preface and SETTINGS, then
# random frames on a few streams (valid and malformed requests, bodies,
# resets, window updates, settings, pings), some header blocks split into
# CONTINUATION frames, and some bytes mutated.
module HTTP2ConnectionFuzz
  alias H2 = Mica::HTTP2
  alias Header = Mica::HPACK::Header

  LIMITS = H2::ConnectionLimits.custom(max_concurrent_streams: 4, max_resets_per_window: 40, reset_ratio_floor: 20,
    max_control_frames_per_window: 60, max_outbound_queue_bytes: 65_536)

  REQUEST = [Header.new(":method", "POST"), Header.new(":scheme", "https"), Header.new(":path", "/"),
             Header.new(":authority", "example.com")]

  # Header lists the generator sends: valid ones and ones that break one
  # rule each.
  LIST_OF_HEADER_LISTS = [
    REQUEST,
    REQUEST + [Header.new("content-length", "3")],
    REQUEST + [Header.new("priority", "u=2, i")],
    REQUEST + [Header.new("te", "trailers"), Header.new("host", "example.com")],
    [Header.new("grpc-status", "0")],
    REQUEST + [Header.new("Upper", "x")],
    REQUEST + [Header.new("connection", "close")],
    REQUEST + [Header.new(":path", "/again")],
    [Header.new(":method", "GET"), Header.new(":path", "/")],
    REQUEST + [Header.new("x", " padded")],
    REQUEST + [Header.new("host", "other.example")],
    REQUEST + [Header.new("x-big", "v" * 3_000)],
  ]

  # Returns the bytes of one random sequence. *valid* sequences are left
  # as generated; the others get random bytes overwritten.
  def self.random_sequence(random : Random, frame_count : Int32, mutate : Bool) : Bytes
    encoder = Mica::HPACK::Encoder.new(huffman: random.rand(2) == 0)
    list_of_frames = [H2::SettingsFrame.new(random_settings(random)).as(H2::Frame)]
    list_of_frames << H2::SettingsFrame.new(ack: true) if random.rand(2) == 0
    list_of_stream_ids = [] of UInt32
    frame_count.times { append_random_frames(random, encoder, list_of_frames, list_of_stream_ids) }
    io = IO::Memory.new
    io.write(H2::PREFACE)
    list_of_frames.each { |frame| frame.write(io, max_frame_size: H2::LARGEST_MAX_FRAME_SIZE) }
    bytes = io.to_slice
    if mutate
      random.rand(1..4).times do
        index = random.rand(H2::PREFACE.size...bytes.size)
        bytes[index] = random.rand(256).to_u8
      end
    end
    bytes
  end

  private def self.random_settings(random : Random) : Array(H2::Setting)
    Array.new(random.rand(0..3)) do
      case random.rand(4)
      when 0 then H2::Setting.new(H2::SettingId::InitialWindowSize, random_window_value(random))
      when 1 then H2::Setting.new(H2::SettingId::MaxFrameSize, random.rand(16_384_u32..20_000_u32))
      when 2 then H2::Setting.new(H2::SettingId::HeaderTableSize, random.rand(0_u32..8_192_u32))
      else        H2::Setting.new(H2::SettingId::MaxConcurrentStreams, random.rand(0_u32..10_u32))
      end
    end
  end

  private def self.random_window_value(random : Random) : UInt32
    case random.rand(4)
    when 0 then random.rand(0_u32..10_u32)
    when 1 then H2::MAX_WINDOW_SIZE - random.rand(0_u32..10_u32)
    else        random.rand(0_u32..200_000_u32)
    end
  end

  # Mostly a stream the sequence opened; sometimes any id, even or 0.
  private def self.random_stream(random : Random, list_of_stream_ids : Array(UInt32)) : UInt32
    if list_of_stream_ids.empty? || random.rand(10) == 0
      random.rand(8) == 0 ? random.rand(0_u32..4_u32) * 2 : random.rand(0_u32..8_u32) * 2 + 1
    else
      list_of_stream_ids[random.rand(list_of_stream_ids.size)]
    end
  end

  private def self.append_random_frames(random : Random, encoder : Mica::HPACK::Encoder,
                                        list_of_frames : Array(H2::Frame), list_of_stream_ids : Array(UInt32)) : Nil
    stream = random_stream(random, list_of_stream_ids)
    # Most sequences open a stream before anything else.
    choice = list_of_stream_ids.empty? && random.rand(8) != 0 ? 0 : random.rand(12)
    case choice
    when 0, 1, 2
      if choice == 0 || random.rand(3) != 0
        # A new stream, in order, usually with a valid request.
        stream = (list_of_stream_ids.last? || 0_u32) + 2_u32 + (random.rand(8) == 0 ? 2_u32 : 0_u32)
        stream = stream | 1_u32
        list_of_stream_ids << stream
      end
      list = random.rand(2) == 0 ? LIST_OF_HEADER_LISTS[random.rand(4)] : LIST_OF_HEADER_LISTS[random.rand(LIST_OF_HEADER_LISTS.size)]
      block = encoder.encode(list)
      end_stream = random.rand(2) == 0
      if random.rand(4) == 0 && block.size > 2
        cut = random.rand(1...block.size)
        list_of_frames << H2::HeadersFrame.new(stream, block[0, cut], end_stream: end_stream, end_headers: false)
        list_of_frames << H2::ContinuationFrame.new(stream, block[cut, block.size - cut])
      else
        priority = random.rand(10) == 0 ? H2::Priority.new(stream, 1_u8) : nil
        list_of_frames << H2::HeadersFrame.new(stream, block, end_stream: end_stream, priority: priority)
      end
    when 3, 4, 5
      padding = random.rand(3) == 0 ? random.rand(0_u8..20_u8) : nil
      list_of_frames << H2::DataFrame.new(stream, Bytes.new(random.rand(0..3_000), 0x61_u8),
        end_stream: random.rand(3) == 0, padding: padding)
    when 6 then list_of_frames << H2::RstStreamFrame.new(stream, random.rand(0_u32..15_u32))
    when 7 then list_of_frames << H2::WindowUpdateFrame.new(random.rand(3) == 0 ? 0_u32 : stream,
      random.rand(2) == 0 ? random.rand(1_u32..100_000_u32) : random_window_value(random) | 1_u32)
    when 8  then list_of_frames << H2::SettingsFrame.new(random_settings(random), ack: false)
    when 9  then list_of_frames << H2::PingFrame.new(random.rand(UInt64::MAX), ack: random.rand(4) == 0)
    when 10 then list_of_frames << H2::PriorityFrame.new(stream | 1_u32, H2::Priority.new(0_u32, 7_u8))
    else
      list_of_frames << H2::GoawayFrame.new(random.rand(0_u32..20_u32), random.rand(0_u32..3_u32)) if random.rand(8) == 0
    end
  end

  # What a server connection did with *bytes* fed in chunks of the sizes
  # *chunks* cycles through (all at once when nil): its events and its
  # output, as comparable strings.
  def self.outcome(bytes : Bytes, chunks : Array(Int32)? = nil, limits : H2::ConnectionLimits = LIMITS) : Array(String)
    connection = H2::Connection.new(H2::Role::Server, limits)
    lines = [] of String
    offset = 0
    index = 0
    output = IO::Memory.new
    while offset < bytes.size
      size = chunks ? Math.min(chunks[index % chunks.size], bytes.size - offset) : bytes.size
      index += 1
      connection.receive_data(bytes[offset, size]).each { |event| lines << event.inspect }
      output.write(connection.data_to_send)
      offset += size
    end
    lines << output.to_slice.hexstring
    lines
  end

  # Feeds *bytes* in random chunks to a server whose application answers
  # every request, acknowledges every body and resets some streams, and
  # checks the invariants after every chunk. Returns the first broken
  # invariant, or nil.
  def self.check_invariants(bytes : Bytes, random : Random, limits : H2::ConnectionLimits = LIMITS) : String?
    connection = H2::Connection.new(H2::Role::Server, limits)
    list_of_closed_ids = Set(Int32).new
    list_of_seen_ids = Set(Int32).new
    offset = 0
    while offset < bytes.size
      size = Math.min(random.rand(1..64), bytes.size - offset)
      events = connection.receive_data(bytes[offset, size])
      offset += size
      events.each { |event| answer(connection, event, random) }
      connection.data_to_send
      if broken = broken_invariant(connection, limits, list_of_closed_ids, list_of_seen_ids)
        return broken
      end
    end
    nil
  end

  private def self.answer(connection : H2::Connection, event : H2::Event, random : Random) : Nil
    if event.is_a?(H2::RequestReceived)
      case random.rand(4)
      when 0 then connection.reset_stream(event.stream_id)
      else
        connection.send_headers(event.stream_id, [Header.new(":status", "200")])
        connection.send_data(event.stream_id, Bytes.new(random.rand(0..70_000)), end_stream: random.rand(2) == 0)
      end
    elsif event.is_a?(H2::DataReceived)
      connection.acknowledge_received_data(event.stream_id, event.flow_controlled_length)
    elsif event.is_a?(H2::WindowUpdated) && event.stream_id != 0
      window = connection.local_flow_control_window(event.stream_id)
      connection.send_data(event.stream_id, Bytes.new(Math.min(window, 100_000))) if window > 0
    end
  rescue error : H2::ConnectionStateError
    # The stream ended between the event and the answer: expected.
  end

  private def self.broken_invariant(connection : H2::Connection, limits : H2::ConnectionLimits,
                                    list_of_closed_ids : Set(Int32), list_of_seen_ids : Set(Int32)) : String?
    unless 0 <= connection.connection_receive_window <= limits.connection_window_size
      return "connection receive window #{connection.connection_receive_window}"
    end
    return "connection send window #{connection.connection_send_window}" if connection.connection_send_window > H2::MAX_WINDOW_SIZE
    connection.list_of_open_stream_ids.each do |stream_id|
      return "closed stream #{stream_id} reopened" if list_of_closed_ids.includes?(stream_id)
      send_window = connection.stream_send_window(stream_id) || 0_i64
      receive_window = connection.stream_receive_window(stream_id) || 0_i64
      return "stream #{stream_id} send window #{send_window}" if send_window > H2::MAX_WINDOW_SIZE
      unless 0 <= receive_window <= Math.max(limits.initial_window_size, H2::DEFAULT_WINDOW_SIZE)
        return "stream #{stream_id} receive window #{receive_window}"
      end
    end
    list_of_seen_ids.concat(connection.list_of_open_stream_ids)
    list_of_seen_ids.each do |stream_id|
      list_of_closed_ids << stream_id if connection.stream_state(stream_id).closed?
    end
    nil
  end
end
