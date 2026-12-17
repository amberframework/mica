module Mica::HTTP2
  # The sans-IO HTTP/2 connection core (RFC 9113): bytes from the peer go
  # in through `receive_data` and come out as `Event`s; bytes for the peer
  # come out of `data_to_send`. The core owns the stream states (section
  # 5.1), SETTINGS and their acknowledgments, both directions' flow-control
  # windows, GOAWAY bookkeeping, the two HPACK tables and the abuse
  # counters. It performs no I/O, reads no clock and spawns no fibers.
  #
  # ```
  # connection = Mica::HTTP2::Connection.new(Mica::HTTP2::Role::Server, Mica::HTTP2::ConnectionLimits::PUBLIC_SERVER)
  # socket.write(connection.data_to_send) # our SETTINGS
  # connection.receive_data(bytes_read).each do |event|
  #   if event.is_a?(Mica::HTTP2::RequestReceived)
  #     connection.send_headers(event.stream_id, [Mica::HPACK::Header.new(":status", "200")])
  #     connection.send_data(event.stream_id, "hello".to_slice, end_stream: true)
  #   end
  # end
  # socket.write(connection.data_to_send)
  # ```
  #
  # Peer behavior never raises: a stream error queues RST_STREAM and
  # returns `StreamReset`; a connection error queues GOAWAY, returns
  # `ConnectionTerminated`, and later calls to `receive_data` return no
  # events. The application's own mistakes (sending on a closed stream)
  # raise `ConnectionStateError`.
  #
  # Abuse answers (plan section 2.4): resets (the peer's and the ones the
  # core sends for protocol errors) and control frames are counted per
  # window (see `ConnectionLimits`, `tick`); past a limit the core sends
  # GOAWAY ENHANCE_YOUR_CALM. CONTINUATION floods stop at the
  # `FrameLimits`, HPACK bombs at the `HPACK::DecodeLimits` (an oversized
  # request header list is answered with a 431 response), and a peer that
  # makes us queue answers it never reads stops at
  # `ConnectionLimits#max_outbound_queue_bytes`.
  #
  # WARNING: A connection is not concurrency-safe. The reader that calls
  # `receive_data` and the writers that call the `send_*` methods must hold
  # one lock, or be one fiber.
  class Connection
    # Closed streams whose closing reason is remembered, to answer late
    # frames on them as section 5.1 requires.
    CLOSED_STREAMS_KEPT = 1_024

    # The largest outbound or header-block buffer kept for reuse in
    # `OutboundBin`; one grown past it is let go after use. A connection
    # holds an outbound buffer only while frames wait for `data_to_send`,
    # and a header-block buffer only while it encodes one, so an idle
    # connection holds none: a burst's large buffers go back to the
    # collector, the rest to the bin.
    RETAINED_BUFFER_BYTESIZE = 4_096

    # The most events an event list the core keeps for reuse has room for;
    # one whose capacity grew past it (a burst of frames in one read) is
    # let go after use.
    RETAINED_EVENT_COUNT = 64

    # The most fields a request header list given back for reuse
    # (`#give_back_header_list`) may have room for; a larger one is let go.
    RETAINED_HEADER_COUNT = 32

    # The most bytes of reused storage a connection keeps at rest (once
    # `data_to_send` has taken what was queued), with frames of at most the
    # default SETTINGS_MAX_FRAME_SIZE (16,384, which every
    # `ConnectionLimits` preset advertises). Outbound and header-block
    # buffers are not counted: they live in `OutboundBin` between calls, so
    # what is left is
    #
    # * two event lists (the one being filled and the spare) with room for
    #   `RETAINED_EVENT_COUNT` events each: 2 * 64 * sizeof(Event) =
    #   2 * 64 * 48 = 6,144 bytes on a 64-bit target,
    # * a request header list the application gave back
    #   (`#give_back_header_list`) with room for `RETAINED_HEADER_COUNT`
    #   fields: 32 * sizeof(HPACK::Header) = 32 * 24 = 768 bytes, and
    # * the frame parser's carry-over, which is empty once every read held
    #   whole frames and, while a frame is still arriving, holds that one
    #   frame: at most `FRAME_HEADER_SIZE` + `DEFAULT_MAX_FRAME_SIZE` =
    #   9 + 16,384 = 16,393 bytes,
    #
    # 6,144 + 768 + 16,393 = 23,305 bytes in all (0.7.0 kept three 4,096-byte
    # buffers more: 34,825). Limits that allow larger frames raise the
    # parser's share to one frame of their size.
    #
    # The HPACK coder state is outside this budget, as the dynamic tables
    # are: the decoder keeps a Huffman scratch buffer of at most
    # `HPACK::Decoder::HUFFMAN_SCRATCH_MAX_BYTES` (4,096) bytes and up to
    # `HPACK::Decoder::RECENT_LITERAL_COUNT` (8) fields of at most
    # `HPACK::Decoder::RECENT_LITERAL_MAX_BYTES` (256) bytes each, and the
    # encoder remembers up to `HPACK::Encoder::RECENT_FIELD_COUNT` (8)
    # fields, each a static entry or a dynamic one of at most
    # `HPACK::Encoder::RECENT_FIELD_MAX_BYTES` (256) bytes, so at most
    # 4,096 + 8 * 256 + 8 * 256 bytes of Strings and scratch beyond the
    # tables themselves, plus the two rings' eight-entry arrays.
    MAX_RETAINED_BYTESIZE = 2 * RETAINED_EVENT_COUNT * sizeof(Event) + RETAINED_HEADER_COUNT * sizeof(HPACK::Header) +
                            FRAME_HEADER_SIZE + DEFAULT_MAX_FRAME_SIZE

    # The largest dynamic table our HPACK encoder keeps, whatever larger
    # SETTINGS_HEADER_TABLE_SIZE the peer allows.
    MAX_ENCODER_TABLE_SIZE = HPACK::DEFAULT_TABLE_SIZE

    # The longest GOAWAY debug data the core sends.
    MAX_DEBUG_DATA_BYTES = 256

    private enum GoawayPhase
      None
      # The first GOAWAY of a graceful drain (last stream id 2^31-1) is out.
      Draining
      # A GOAWAY with the real last stream id is out: no new streams.
      Final
    end

    getter role : Role
    getter limits : ConnectionLimits

    # The peer's settings as they now apply.
    getter peer_max_frame_size : Int32 = DEFAULT_MAX_FRAME_SIZE
    getter peer_initial_window_size : Int32 = DEFAULT_WINDOW_SIZE
    # SETTINGS_MAX_CONCURRENT_STREAMS of the peer, or nil while unlimited.
    getter peer_max_concurrent_streams : UInt32? = nil
    # SETTINGS_MAX_HEADER_LIST_SIZE of the peer, or nil while unlimited.
    getter peer_max_header_list_size : UInt32? = nil
    # Whether the peer (a server) sent SETTINGS_ENABLE_CONNECT_PROTOCOL 1,
    # so a client may open extended CONNECT streams (RFC 8441).
    getter? peer_enable_connect_protocol : Bool = false

    # The highest stream id the peer opened, and the highest we opened.
    getter highest_peer_stream_id : Int32 = 0
    getter highest_local_stream_id : Int32 = 0

    @parser : FrameParser
    @decoder : HPACK::Decoder
    @encoder : HPACK::Encoder
    # Frames queued and not yet taken by `data_to_send`, in a buffer taken
    # from `OutboundBin` when the first one is queued; nil while nothing is
    # queued, so an idle connection holds no outbound buffer.
    @outbound : IO::Memory? = nil
    # Bytes of frames queued in answer to the peer since the last
    # `data_to_send`.
    @response_bytes_pending = 0_i64
    @events = [] of Event
    # The event list the block form of `receive_data` fills next; nil while
    # that list is in use.
    @list_of_spare_events : Array(Event)? = [] of Event
    # A header list the application gave back (`#give_back_header_list`),
    # which the next header block is decoded into.
    @spare_header_list : Array(HPACK::Header)? = nil

    @streams = {} of Int32 => Stream
    # The stream opened, sent on directly or sent DATA by the peer last,
    # while it is open: always one held in `@streams` under its own id, or
    # nil. A connection that serves one stream at a time (a WebSocket)
    # finds it with no lookup.
    @last_used_stream : Stream? = nil
    # The last `CLOSED_STREAMS_KEPT` streams closed, with how each closed:
    # a ring whose oldest entry the next close overwrites, so closing a
    # stream stores one pair instead of a Hash insert and evict.
    @list_of_closed_streams = [] of {Int32, ClosedBy}
    @next_closed_stream_slot = 0
    # A closed stream's object, kept to open the next stream with, so a
    # connection that runs one stream at a time makes no new one.
    @spare_stream : Stream? = nil
    # Bytes the application may still acknowledge on streams that ended.
    @closed_unacknowledged = {} of Int32 => Int64

    @connection_send_window : Int64 = DEFAULT_WINDOW_SIZE.to_i64
    @connection_receive_window : Int64 = DEFAULT_WINDOW_SIZE.to_i64
    @connection_pending_credit = 0_i64
    # SETTINGS_INITIAL_WINDOW_SIZE as it applies to the windows we receive
    # in: raised when we send a larger value, lowered when the peer
    # acknowledges a smaller one.
    @local_initial_window_size : Int64 = DEFAULT_WINDOW_SIZE.to_i64
    @list_of_unacknowledged_settings = Deque(Array(Setting)).new

    @settings_received = false
    @peer_streams_opened = 0
    @goaway_phase = GoawayPhase::None
    @goaway_last_stream_id : Int32 = MAX_STREAM_ID.to_i32
    @peer_goaway_last_stream_id : Int32? = nil
    @peer_goaway_error_code_value : UInt32? = nil
    @terminated = false

    # The header block waiting for CONTINUATION frames.
    @block_buffer : IO::Memory? = nil
    @block_stream_id = 0
    @block_end_stream = false
    @block_error : ErrorCode? = nil

    # Abuse counters for the current window.
    @frames_in_window = 0
    @resets_in_window = 0
    @streams_opened_in_window = 0
    @control_frames_in_window = 0
    @window_started_at : Time::Span? = nil
    @clock_driven = false

    # Creates the core for one connection. A server queues its SETTINGS
    # (and the WINDOW_UPDATE that raises the connection window) at once; a
    # client queues the connection preface before them.
    def initialize(@role : Role, @limits : ConnectionLimits)
      # Each field block is decoded, or a partial one copied, before the
      # parser is fed again, so the parser lends its buffer.
      @parser = FrameParser.new(limits: @limits.frame_limits, expect_preface: @role.server?, lends_field_blocks: true)
      @decoder = HPACK::Decoder.new(limits: @limits.decoder_limits)
      @encoder = HPACK::Encoder.new(max_table_size: HPACK::DEFAULT_TABLE_SIZE)
      outbound.write(PREFACE) if @role.client?
      send_settings(initial_settings)
      if (raise_by = @limits.connection_window_size.to_i64 - DEFAULT_WINDOW_SIZE) > 0
        queue_frame(WindowUpdateFrame.new(0_u32, raise_by.to_u32))
        @connection_receive_window += raise_by
      end
    end

    # Feeds bytes read from the socket and returns the events they
    # complete, in order. After a connection error (which ends the list
    # with `ConnectionTerminated`) it returns no events.
    def receive_data(bytes : Bytes) : Array(Event)
      return [] of Event if @terminated
      # The events outlive the call: each `DataReceived` gets its own copy.
      parse_received(bytes, lends_data: false)
      events = @events
      @events = [] of Event
      events
    end

    # Feeds bytes read from the socket and yields the events they complete,
    # in order, as `#receive_data` returns them, without making a new list
    # for each call: the core keeps two lists and fills one while the block
    # reads the other.
    #
    # A `DataReceived` yielded here lends its payload: when its DATA frame
    # lay whole in *bytes*, `DataReceived#data` is a view of *bytes*, valid
    # only as long as the caller leaves *bytes* unchanged. A receiver that
    # keeps the payload past that (until after it reuses its read buffer)
    # copies it first. A frame that arrived in pieces gets a copy of its
    # own.
    def receive_data(bytes : Bytes, & : Event ->) : Nil
      return if @terminated
      parse_received(bytes, lends_data: true)
      events = @events
      @events = @list_of_spare_events || [] of Event
      @list_of_spare_events = nil
      begin
        events.each { |event| yield event }
      ensure
        # A list whose capacity grew past `RETAINED_EVENT_COUNT` is let go,
        # as a large outbound buffer is: the capacity, not the count of
        # events, is the memory it holds.
        if events.@capacity <= RETAINED_EVENT_COUNT
          events.clear
          @list_of_spare_events = events
        end
      end
    end

    # Takes *bytes* when they are exactly one whole DATA frame that only
    # carries content to *stream_id*: not empty, no padding, no END_STREAM.
    # Returns its payload, a view of *bytes*, with the state every later
    # call sees as `#receive_data` and then `#acknowledge_received_data` of
    # the whole payload leave it: the windows, the frame count, the content
    # bytes, and any WINDOW_UPDATE the credit queues. No event is made.
    #
    # It is the common read of a WebSocket over HTTP/2 (RFC 8441): one
    # message in one frame.
    #
    # Returns nil, having changed nothing, for any other bytes, and whenever
    # `#receive_data` could answer them with more than one `DataReceived`:
    # part of a frame or a header block is waiting, the stream is not the
    # one used last or not open for the peer, it declared a content-length,
    # or the payload is over a window. Pass the same bytes to
    # `#receive_data` then.
    #
    # ```
    # if payload = connection.receive_lone_data_frame(bytes, stream_id)
    #   handle_message(payload)
    # else
    #   connection.receive_data(bytes) { |event| apply(event) }
    # end
    # ```
    def receive_lone_data_frame(bytes : Bytes, stream_id : Int32) : Bytes?
      return nil if @terminated
      stream = @last_used_stream
      return nil unless stream && stream.id == stream_id
      # Headers arrive only after the peer's SETTINGS.
      return nil unless stream.remote_open? && stream.final_headers_received? && stream.expected_content_length.nil?
      payload_bytesize = bytes.size.to_i64 - FRAME_HEADER_SIZE
      return nil if payload_bytesize > @connection_receive_window || payload_bytesize > stream.receive_window
      return nil unless @parser.skip_lone_data_frame(bytes, stream_id)
      count_frame
      @connection_receive_window -= payload_bytesize
      stream.receive_window -= payload_bytesize
      stream.unacknowledged_bytes += payload_bytesize
      stream.received_content_bytes += payload_bytesize
      acknowledge(stream, payload_bytesize)
      bytes + FRAME_HEADER_SIZE
    end

    private def parse_received(bytes : Bytes, lends_data : Bool) : Nil
      @parser.lends_data_payloads = lends_data
      # Parsed where they lie: every frame is handled (a header block decoded,
      # or a partial one copied) before the parser lets go of *bytes*.
      @parser.feed_in_place(bytes) do
        until @terminated
          frame = begin
            @parser.next_frame
          rescue error : FrameLimitError
            connection_error(error.error_code, error.detail)
            break
          rescue error : FrameError
            if error.connection_error?
              connection_error(error.error_code, error.detail)
              break
            end
            count_frame
            handle_frame_stream_error(error)
            check_response_bytes
            next
          end
          break unless frame
          count_frame
          handle_frame(frame)
          check_response_bytes
        end
      end
    end

    # Returns the bytes to write to the socket now and forgets them; an
    # empty slice when nothing is queued. The bytes are a copy the caller
    # owns, and the buffer they were queued in goes back to `OutboundBin`,
    # so a caller of this form (Amber's client) never drains the bin. The
    # block form below hands out the buffer itself and makes no copy: a
    # server writing many small responses uses that one.
    def data_to_send : Bytes
      taken = @outbound
      return Bytes.empty if taken.nil? || taken.size == 0
      @outbound = nil
      @response_bytes_pending = 0_i64
      bytes = taken.to_slice.dup
      OutboundBin::INSTANCE.give_back(taken)
      bytes
    end

    # Yields the bytes to write to the socket now, then forgets them; does
    # not yield when nothing is queued. The slice is valid only inside the
    # block. Frames the block queues (it may call back into the
    # connection) go to another buffer and come out of the next call. The
    # yielded buffer goes back to `OutboundBin` (one grown past
    # `RETAINED_BUFFER_BYTESIZE` to the collector), so a caller that writes
    # or copies the bytes in the block makes no new buffer per write, and
    # the connection keeps none once its bytes are taken.
    def data_to_send(& : Bytes ->) : Nil
      taken = @outbound
      return if taken.nil? || taken.size == 0
      @outbound = nil
      @response_bytes_pending = 0_i64
      begin
        yield taken.to_slice
      ensure
        OutboundBin::INSTANCE.give_back(taken)
      end
    end

    # :nodoc:
    #
    # Returns the capacity, in bytes, of the buffers and event list the
    # core keeps for reuse; at most `#max_retained_bytesize` between calls
    # on an open connection.
    def retained_bytesize : Int32
      bytesize = @parser.retained_bytesize
      if outbound = @outbound
        bytesize += outbound.@capacity
      end
      bytesize += @events.@capacity * sizeof(Event)
      if list_of_spare_events = @list_of_spare_events
        bytesize += list_of_spare_events.@capacity * sizeof(Event)
      end
      if spare_header_list = @spare_header_list
        bytesize += spare_header_list.@capacity * sizeof(HPACK::Header)
      end
      bytesize
    end

    # :nodoc:
    #
    # Returns the most bytes `#retained_bytesize` reaches between calls on
    # an open connection with these limits: `MAX_RETAINED_BYTESIZE` with
    # the default SETTINGS_MAX_FRAME_SIZE, more when the limits allow larger
    # frames.
    def max_retained_bytesize : Int32
      2 * RETAINED_EVENT_COUNT * sizeof(Event) + RETAINED_HEADER_COUNT * sizeof(HPACK::Header) +
        @parser.max_retained_bytesize
    end

    # Gives back the header list of a `RequestReceived` event once the
    # application is done with it, so the next header block is decoded
    # into it instead of a new list. The caller must hold no other
    # reference it still reads: the list is cleared and refilled. A list
    # with room for more than `RETAINED_HEADER_COUNT` fields is let go.
    def give_back_header_list(list_of_headers : Array(HPACK::Header)) : Nil
      return if list_of_headers.@capacity > RETAINED_HEADER_COUNT
      list_of_headers.clear
      @spare_header_list = list_of_headers
    end

    # Returns the number of bytes `data_to_send` would return.
    def outbound_bytes : Int32
      outbound = @outbound
      outbound ? outbound.size.to_i32 : 0
    end

    # Sends a header block on *stream_id*. On a server it answers the
    # peer's stream: informational (1xx) blocks first, then one final
    # block. On a client a new odd stream id above every one used opens a
    # request (see `next_stream_id`). After the final block, a block with
    # *end_stream* is a trailer block.
    #
    # Field names are sent lowercase and connection-specific fields
    # (section 8.2.2) are left out. The block is then checked as the peer
    # will check it (sections 8.2.1 and 8.3): a request with
    # `FieldRules.check_request`, a response or informational block with
    # `FieldRules.check_response`, trailers with `FieldRules.check_trailers`.
    # A server's `:status 101` (Switching Protocols) is refused too: HTTP/2
    # has no protocol upgrade (section 8.6). A block that breaks a rule
    # raises `ArgumentError` naming the rule, and nothing is queued.
    def send_headers(stream_id : Int32, headers : Array(HPACK::Header), end_stream : Bool = false) : Nil
      check_not_terminated
      list_of_headers = outbound_headers(headers)
      stream = @streams[stream_id]?
      unless stream
        open_local_stream(stream_id, list_of_headers, end_stream)
        return
      end
      raise StreamClosedError.new("Stream #{stream_id} is closed for sending") unless stream.local_open?
      if stream.final_headers_sent?
        raise ConnectionStateError.new("Stream #{stream_id} already sent its headers; trailers need end_stream") unless end_stream
        check_outbound(stream_id, "trailers", FieldRules.check_trailers(list_of_headers))
        check_sent_content_length_at_end(stream)
        write_header_block(stream_id, list_of_headers, true)
        local_ended(stream)
        return
      end
      informational = @role.server? && informational_status?(list_of_headers)
      raise ArgumentError.new("An informational response cannot end the stream") if informational && end_stream
      result = FieldRules.check_response(list_of_headers)
      check_outbound(stream_id, "a response", result)
      # check_response leaves :status first: it is the only pseudo-header
      # field a response may carry, and pseudo-header fields come first.
      status = list_of_headers.first.value
      if informational && status == "101"
        raise ArgumentError.new("Cannot send a response on stream #{stream_id}: " \
                                ":status 101 is not allowed in HTTP/2 (RFC 9113 section 8.6)")
      end
      unless informational
        unchecked = status == "304" || stream.request_method == "HEAD"
        declared = unchecked ? nil : sent_content_length_of(result)
        raise_unless_content_length_sent(stream_id, declared, 0_u64) if end_stream
        stream.sent_content_length = declared
      end
      write_header_block(stream_id, list_of_headers, end_stream)
      stream.final_headers_sent = true unless informational
      local_ended(stream) if end_stream
    end

    # Queues up to `local_flow_control_window(stream_id)` bytes of *data*,
    # split to the peer's SETTINGS_MAX_FRAME_SIZE and capped by the room
    # left under `ConnectionLimits#max_outbound_queue_bytes`, and returns
    # how many it queued. *end_stream* applies only when all of *data* was
    # queued; wait for `WindowUpdated` before sending the rest.
    #
    # When the final header block declared a `content-length`, the DATA
    # must add up to it (RFC 9113 section 8.1.1): *data* that would take
    # the bytes queued past it, or an end of the stream short of it,
    # raises `ArgumentError` and nothing is queued. Responses to HEAD and
    # 304 responses are not checked, as the peer does not check them.
    def send_data(stream_id : Int32, data : Bytes, end_stream : Bool = false) : Int32
      check_not_terminated
      stream = sendable_stream(stream_id)
      raise ConnectionStateError.new("Stream #{stream_id} has sent no headers yet") unless stream.final_headers_sent?
      if declared = stream.sent_content_length
        sent = stream.sent_content_bytes
        if data.size.to_u64 > declared - sent
          raise ArgumentError.new("Cannot send DATA on stream #{stream_id}: content-length #{declared} declared, " \
                                  "#{sent} bytes sent and #{data.size} more asked (RFC 9113 section 8.1.1)")
        end
      end
      room = Math.max(@limits.max_outbound_queue_bytes.to_i64 - outbound_bytes, 0_i64)
      count = Math.min(Math.min(data.size.to_i64, flow_control_window(stream)), room).to_i32
      ending = end_stream && count == data.size
      return 0 if count == 0 && !ending
      # Counts what is queued, which flow control may make less than *data*.
      check_sent_content_length_at_end(stream, count.to_u64) if ending
      stream.sent_content_bytes += count.to_u64
      offset = 0
      loop do
        chunk = Math.min(count - offset, @peer_max_frame_size)
        last = offset + chunk == count
        queue_frame(DataFrame.new(stream_id.to_u32, data[offset, chunk], end_stream: ending && last))
        offset += chunk
        break if last
      end
      stream.send_window -= count
      @connection_send_window -= count
      local_ended(stream) if ending
      count
    end

    # Takes the right to send one DATA frame of *payload_bytesize* bytes on
    # *stream_id* that the caller writes to the socket itself, after the
    # 9-byte frame header this writes into *header* (at least
    # `FRAME_HEADER_SIZE` bytes). The payload never enters the core, so a
    # server can write a message straight from its own buffer with no copy.
    #
    # Returns `true` when the stream is open for sending and has sent its
    # final headers, *payload_bytesize* fits the peer's
    # SETTINGS_MAX_FRAME_SIZE, the stream's send window and the connection's,
    # and the `content-length` the final headers declared, if any (with
    # *end_stream*, the payload must complete it, as in `send_data`), and no
    # frame waits in the outbound queue (frames queued earlier must reach
    # the socket first). Then both windows are debited by
    # *payload_bytesize*, *end_stream* ends our side of the stream as
    # `send_data` would, and the caller must write the header and then the
    # payload before any frame it takes from `data_to_send` later. Returns
    # `false` otherwise, changing nothing, and the caller sends the bytes
    # with `send_data` instead. Only *header* is written into: its bytes past
    # the first `FRAME_HEADER_SIZE` keep their content.
    #
    # Without *end_stream* a `true` call queues nothing. With *end_stream*,
    # closing the stream can queue a frame of the core's own: the stream's
    # unacknowledged bytes are kept for a late `acknowledge_received_data`,
    # and keeping them may drop the oldest such stream and credit its bytes
    # to the connection in a WINDOW_UPDATE. So after a `true` call with
    # *end_stream*, the caller writes its frame, then checks
    # `outbound_bytes` and writes what `data_to_send` gives it.
    #
    # ```
    # header = Bytes.new(Mica::HTTP2::FRAME_HEADER_SIZE)
    # if connection.take_data_frame_header_for_direct_send(stream_id, payload.size, header)
    #   socket.write(header)
    #   socket.write(payload)
    # else
    #   connection.send_data(stream_id, payload)
    # end
    # ```
    def take_data_frame_header_for_direct_send(stream_id : Int32, payload_bytesize : Int32, header : Bytes,
                                               end_stream : Bool = false) : Bool
      if header.size < FRAME_HEADER_SIZE
        raise ArgumentError.new("A frame header needs #{FRAME_HEADER_SIZE} bytes, got #{header.size}")
      end
      raise ArgumentError.new("Negative payload size #{payload_bytesize}") if payload_bytesize < 0
      return false if @terminated || outbound_bytes > 0
      stream = open_stream_used_last_or_looked_up(stream_id)
      return false unless stream && stream.local_open? && stream.final_headers_sent?
      return false if payload_bytesize > @peer_max_frame_size
      return false if payload_bytesize > stream.send_window || payload_bytesize > @connection_send_window
      if declared = stream.sent_content_length
        total = stream.sent_content_bytes + payload_bytesize.to_u64
        return false if total > declared || (end_stream && total != declared)
        stream.sent_content_bytes = total
      end
      write_data_frame_header(header, stream_id, payload_bytesize, end_stream)
      stream.send_window -= payload_bytesize
      @connection_send_window -= payload_bytesize
      local_ended(stream) if end_stream
      true
    end

    # Reserves up to *most_bytesize* bytes of the stream's send window and
    # the connection's, and returns how many it reserved: the caller may
    # then write DATA frames of its own on *stream_id*, without calling the
    # core, until their payloads add up to that. Both windows are debited
    # now. So a server can send small messages, one after another, without
    # the lock that guards the core.
    #
    # Returns 0, changing nothing, when both windows are not open, the
    # stream is not open for sending or has not sent its final headers, a
    # frame waits in the outbound queue, or the connection has ended. On a
    # stream whose final headers declared a `content-length`, the credit
    # is at most the bytes still to send and counts as sent until it is
    # returned.
    #
    # The caller keeps each frame within `#peer_max_frame_size` (one of at
    # most `DEFAULT_MAX_FRAME_SIZE` bytes always is) and sends no END_STREAM
    # on the credit. It returns what it has not used (`#return_send_credit`)
    # before any call that reads or changes the send windows: `#receive_data`,
    # `#send_data`, `#end_stream`, `#take_data_frame_header_for_direct_send`,
    # `#local_flow_control_window`, `#stream_send_window` and
    # `#connection_send_window`. Returned after, the call has already seen
    # windows that are too small: `#send_data` queues less than the peer
    # allows, with no `WindowUpdated` to follow, and `#receive_data` misses a
    # WINDOW_UPDATE past 2^31-1.
    #
    # `#reset_stream`, `#send_trailers` and `#send_headers` with *end_stream*
    # end the stream without reading the windows, so there the credit may be
    # returned after the call, in the same hold of the lock that guards the
    # core. The frames sent on the credit go to the socket before what
    # `#data_to_send` gives after those calls, or they reach the peer on a
    # stream it already saw end. `#receive_lone_data_frame` leaves the send
    # windows alone, so credit may stay out across it.
    #
    # ```
    # credit = connection.reserve_send_credit(stream_id, 16_384)
    # # ... write DATA frames with `used` payload bytes in all ...
    # connection.return_send_credit(stream_id, credit - used)
    # ```
    #
    # Raises `ArgumentError` for a negative *most_bytesize*.
    def reserve_send_credit(stream_id : Int32, most_bytesize : Int32) : Int32
      raise ArgumentError.new("Negative credit #{most_bytesize}") if most_bytesize < 0
      return 0 if @terminated || outbound_bytes > 0
      stream = open_stream_used_last_or_looked_up(stream_id)
      return 0 unless stream && stream.local_open? && stream.final_headers_sent?
      credit = Math.min(flow_control_window(stream), most_bytesize.to_i64)
      if declared = stream.sent_content_length
        credit = Math.min(credit, (declared - stream.sent_content_bytes).to_i64)
        stream.sent_content_bytes += credit.to_u64
      end
      stream.send_window -= credit
      @connection_send_window -= credit
      credit.to_i32
    end

    # Returns *bytesize* bytes of credit `#reserve_send_credit` gave for
    # *stream_id* that no frame used: both windows are then as if only the
    # bytes sent had been debited, also when a SETTINGS change moved the
    # stream's window meanwhile, below zero or not. For a stream that has
    # closed, the connection's window alone gets them back. A window never
    # goes over 2^31-1. Raises `ArgumentError` for a negative *bytesize*.
    def return_send_credit(stream_id : Int32, bytesize : Int32) : Nil
      raise ArgumentError.new("Negative credit #{bytesize}") if bytesize < 0
      @connection_send_window = Math.min(@connection_send_window + bytesize, MAX_WINDOW_SIZE.to_i64)
      if stream = open_stream_used_last_or_looked_up(stream_id)
        stream.send_window = Math.min(stream.send_window + bytesize, MAX_WINDOW_SIZE.to_i64)
        if stream.sent_content_length
          stream.sent_content_bytes -= Math.min(bytesize.to_u64, stream.sent_content_bytes)
        end
      end
    end

    # Ends our side of the stream with an empty DATA frame.
    def end_stream(stream_id : Int32) : Nil
      send_data(stream_id, Bytes.empty, end_stream: true)
    end

    # Sends a trailer block, which ends our side of the stream. A block
    # that breaks `FieldRules.check_trailers` (a pseudo-header field, or a
    # field RFC 9113 section 8.2 forbids) raises `ArgumentError` naming the
    # rule, and nothing is queued.
    def send_trailers(stream_id : Int32, headers : Array(HPACK::Header)) : Nil
      check_not_terminated
      stream = sendable_stream(stream_id)
      raise ConnectionStateError.new("Stream #{stream_id} has sent no headers yet") unless stream.final_headers_sent?
      list_of_headers = outbound_headers(headers)
      check_outbound(stream_id, "trailers", FieldRules.check_trailers(list_of_headers))
      check_sent_content_length_at_end(stream)
      write_header_block(stream_id, list_of_headers, true)
      local_ended(stream)
    end

    # Resets the stream with RST_STREAM. A stream that is already closed is
    # left as it is. Resets the application asks for do not count toward
    # `ConnectionLimits#max_resets_per_window`.
    def reset_stream(stream_id : Int32, error_code : ErrorCode = ErrorCode::Cancel) : Nil
      return if @terminated
      if stream = @streams[stream_id]?
        queue_frame(RstStreamFrame.new(stream_id.to_u32, error_code))
        close_stream(stream, ClosedBy::LocalReset)
      elsif idle?(stream_id)
        raise StreamClosedError.new("Stream #{stream_id} is idle; it cannot be reset")
      end
    end

    # Returns how many DATA bytes the stream may send now: the smaller of
    # its window and the connection's, and 0 for a stream that is not open
    # for sending.
    def local_flow_control_window(stream_id : Int32) : Int32
      stream = @streams[stream_id]?
      return 0 unless stream && stream.local_open?
      flow_control_window(stream).to_i32
    end

    # Credits the peer once the application has consumed *byte_count*
    # body bytes of the stream (a `DataReceived`'s
    # `flow_controlled_length` or `data.size`). The core never credits more
    # than arrived, and sends WINDOW_UPDATE frames once half a window is
    # consumed.
    def acknowledge_received_data(stream_id : Int32, byte_count : Int32) : Nil
      raise ArgumentError.new("byte_count must not be negative") if byte_count < 0
      return if @terminated
      if stream = @streams[stream_id]?
        acknowledge(stream, byte_count.to_i64)
      elsif pending = @closed_unacknowledged[stream_id]?
        credit = Math.min(pending, byte_count.to_i64)
        if pending == credit
          @closed_unacknowledged.delete(stream_id)
        else
          @closed_unacknowledged[stream_id] = pending - credit
        end
        credit_connection(credit)
      end
    end

    # Sends a PING with 8 bytes of *opaque* data; the peer's answer comes
    # back as `PingAcknowledged`.
    def ping(opaque : Bytes) : Nil
      raise ArgumentError.new("PING data is 8 bytes, not #{opaque.size}") unless opaque.size == 8
      check_not_terminated
      queue_frame(PingFrame.new(IO::ByteFormat::BigEndian.decode(UInt64, opaque)))
    end

    # Sends GOAWAY. With NO_ERROR and no *last_stream_id* it drains in two
    # phases (section 6.8): the first call sends last stream id 2^31-1 and
    # new streams are still accepted; the second, one round trip later (a
    # PING's acknowledgment), sends the highest stream id the peer opened,
    # and later streams are ignored. Open streams finish either way. Any
    # other *error_code* ends the connection at once.
    def close(error_code : ErrorCode = ErrorCode::NoError, last_stream_id : Int32? = nil) : Nil
      return if @terminated
      if error_code.no_error? && last_stream_id.nil?
        case @goaway_phase
        in .none?
          queue_frame(GoawayFrame.new(MAX_STREAM_ID, ErrorCode::NoError))
          @goaway_phase = GoawayPhase::Draining
        in .draining?
          send_final_goaway(@highest_peer_stream_id)
        in .final?
        end
        return
      end
      last = last_stream_id || @highest_peer_stream_id
      if error_code.no_error?
        send_final_goaway(last)
      else
        queue_frame(GoawayFrame.new(last.to_u32, error_code))
        @goaway_phase = GoawayPhase::Final
        @goaway_last_stream_id = last
        @terminated = true
      end
    end

    # Starts a new abuse window when *now_monotonic* is `abuse_window` past
    # the current one's start. Once called, windows follow these calls and
    # no longer the frame count.
    def tick(now_monotonic : Time::Span) : Nil
      @clock_driven = true
      started = @window_started_at
      if started.nil?
        @window_started_at = now_monotonic
      elsif now_monotonic - started >= @limits.abuse_window
        restart_window
        @window_started_at = now_monotonic
      end
    end

    # Whether this connection takes extended CONNECT requests: a server
    # whose limits allow them, which says so in the SETTINGS it queues at
    # creation, before any request can arrive.
    def allows_extended_connect? : Bool
      @role.server? && @limits.allows_extended_connect?
    end

    # Returns the number of streams that are open or half-closed.
    def open_stream_count : Int32
      @streams.size
    end

    # Returns true when we may close the connection: after a connection
    # error, or once our final GOAWAY is out and every stream finished.
    # Write `data_to_send` once more, then close the socket. The peer's
    # GOAWAY alone does not close it: the peer closes, and frames it sends
    # meanwhile are still answered (closing first would reset them).
    def closed? : Bool
      return true if @terminated
      @goaway_phase.final? && @streams.empty?
    end

    # Returns true while the connection waits for the rest of something the
    # peer started: part of the preface or of a frame, or a header block
    # waiting for CONTINUATION frames. False means every byte received so
    # far was handled, even when it produced no event (PRIORITY, an unknown
    # frame type, a WINDOW_UPDATE on a closed stream), so a caller can tell
    # an idle connection from a stalled one.
    def partial_frame_buffered? : Bool
      return false if @terminated
      @parser.partial_input_buffered? || @parser.inside_header_block?
    end

    # Returns the ids of the streams that are open or half-closed.
    def list_of_open_stream_ids : Array(Int32)
      @streams.keys
    end

    # Returns the stream's state (section 5.1).
    def stream_state(stream_id : Int32) : StreamState
      if stream = @streams[stream_id]?
        stream.state
      elsif idle?(stream_id)
        StreamState::Idle
      else
        StreamState::Closed
      end
    end

    # Returns the id a client's next request takes. Raises
    # `ConnectionStateError` once the largest stream id, 2^31-1, is used:
    # stream ids are never reused (RFC 9113 section 5.1.1), so the next
    # request needs a new connection.
    def next_stream_id : Int32
      parity = @role.client? ? 1 : 2
      return parity if @highest_local_stream_id == 0
      if @highest_local_stream_id > MAX_STREAM_ID.to_i32 - 2
        raise ConnectionStateError.new("No stream id is left after stream #{@highest_local_stream_id}; " \
                                       "open a new connection")
      end
      @highest_local_stream_id + 2
    end

    # Returns the peer's remaining connection-level credit for DATA it
    # sends us.
    def connection_receive_window : Int64
      @connection_receive_window
    end

    # Returns our remaining connection-level credit for DATA we send.
    def connection_send_window : Int64
      @connection_send_window
    end

    # Returns the peer's remaining credit for DATA on the stream, or nil
    # for a stream that is not open or half-closed.
    def stream_receive_window(stream_id : Int32) : Int64?
      stream = @streams[stream_id]?
      stream.receive_window if stream
    end

    # Returns our remaining credit for DATA on the stream (which may be
    # negative after a SETTINGS change), or nil for a stream that is not
    # open or half-closed.
    def stream_send_window(stream_id : Int32) : Int64?
      stream = @streams[stream_id]?
      stream.send_window if stream
    end

    # --- Frames from the peer ---

    private def handle_frame(frame : Frame) : Nil
      unless @settings_received
        unless frame.is_a?(SettingsFrame) && !frame.ack?
          connection_error(ErrorCode::ProtocolError, "The peer's first frame is #{frame.type}, not SETTINGS")
          return
        end
      end
      case frame
      when DataFrame         then handle_data(frame)
      when HeadersFrame      then handle_headers(frame, nil)
      when ContinuationFrame then handle_continuation(frame)
      when PriorityFrame     then count_control_frame
      when RstStreamFrame    then handle_rst_stream(frame)
      when SettingsFrame     then handle_settings(frame)
      when PushPromiseFrame
        connection_error(ErrorCode::ProtocolError, "PUSH_PROMISE received, but push is disabled")
      when PingFrame         then handle_ping(frame)
      when GoawayFrame       then handle_goaway(frame)
      when WindowUpdateFrame then handle_window_update(frame)
      end
    end

    # A stream error the frame parser found in one frame.
    private def handle_frame_stream_error(error : FrameError) : Nil
      unless @settings_received
        connection_error(ErrorCode::ProtocolError, "The peer's first frame is not SETTINGS (#{error.detail})")
        return
      end
      stream_id = error.stream_id.to_i32
      frame = error.frame
      if frame.is_a?(HeadersFrame)
        # The block still goes through the decoder, to keep its table in
        # step; the stream is then reset (or, when discarded, ignored).
        handle_headers(frame, error.error_code)
        return
      end
      # Streams ignored after our final GOAWAY take no answer.
      return if discarded?(stream_id)
      if !@streams.has_key?(stream_id) && idle?(stream_id)
        # RST_STREAM is never sent for an idle stream (section 6.4).
        connection_error(error.error_code, error.detail)
        return
      end
      stream_error(stream_id, error.error_code, error.detail)
    end

    private def handle_data(frame : DataFrame) : Nil
      stream_id = frame.stream_id.to_i32
      length = frame.payload_size.to_i64
      stream = open_stream_used_last_or_looked_up(stream_id)
      if stream.nil? && idle?(stream_id)
        connection_error(ErrorCode::ProtocolError, "DATA on idle stream #{stream_id}")
        return
      end
      if length > @connection_receive_window
        connection_error(ErrorCode::FlowControlError, "DATA of #{length} bytes is over the connection window " \
                                                      "(#{@connection_receive_window})")
        return
      end
      @connection_receive_window -= length
      if discarded?(stream_id)
        # Ignored after our final GOAWAY: no answer, no reset counted.
        credit_connection(length)
        return
      end
      if frame.data.empty? && !frame.end_stream?
        count_control_frame
        return if @terminated
      end
      unless stream && stream.remote_open?
        # The bytes never reach the application, so the connection gets
        # them back at once (section 6.9).
        credit_connection(length)
        answer_frame_on_closed_stream(stream_id, stream, "DATA")
        return
      end
      if length > stream.receive_window
        credit_connection(length)
        stream_error(stream_id, ErrorCode::FlowControlError,
          "DATA of #{length} bytes is over stream #{stream_id}'s window (#{stream.receive_window})")
        return
      end
      stream.receive_window -= length
      stream.unacknowledged_bytes += length
      padding = length - frame.data.size
      acknowledge(stream, padding) if padding > 0
      unless stream.final_headers_received?
        stream_error(stream_id, ErrorCode::ProtocolError, "DATA on stream #{stream_id} before its headers")
        return
      end
      stream.received_content_bytes += frame.data.size
      if violation = content_length_violation(stream, frame.end_stream?)
        stream_error(stream_id, ErrorCode::ProtocolError, violation)
        return
      end
      emit DataReceived.new(stream_id, frame.data, length.to_i32, frame.end_stream?)
      remote_ended(stream) if frame.end_stream?
    end

    # Answers DATA (or a header block) on a stream that is half-closed
    # (remote) or closed (section 5.1).
    private def answer_frame_on_closed_stream(stream_id : Int32, stream : Stream?, kind : String) : Nil
      if stream
        stream_error(stream_id, ErrorCode::StreamClosed, "#{kind} on half-closed stream #{stream_id}")
        return
      end
      case closed_reason(stream_id)
      when ClosedBy::LocalReset
        # In flight when we reset the stream: ignored. A header block was
        # still decoded, so it counts as a control frame.
        count_control_frame if kind == "HEADERS"
      when ClosedBy::EndStream
        if kind == "DATA"
          stream_error(stream_id, ErrorCode::StreamClosed, "DATA on closed stream #{stream_id}")
        else
          connection_error(ErrorCode::StreamClosed, "#{kind} on closed stream #{stream_id}")
        end
      when ClosedBy::RemoteReset
        stream_error(stream_id, ErrorCode::StreamClosed, "#{kind} on stream #{stream_id} after its RST_STREAM")
      else
        if kind == "DATA"
          stream_error(stream_id, ErrorCode::StreamClosed, "DATA on closed stream #{stream_id}")
        else
          connection_error(ErrorCode::ProtocolError, "#{kind} on stream #{stream_id}, below a stream already opened")
        end
      end
    end

    private def handle_headers(frame : HeadersFrame, forced_error : ErrorCode?) : Nil
      stream_id = frame.stream_id.to_i32
      if frame.end_headers?
        complete_header_block(stream_id, frame.field_block, frame.end_stream?, forced_error)
      else
        buffer = IO::Memory.new
        buffer.write(frame.field_block)
        @block_buffer = buffer
        @block_stream_id = stream_id
        @block_end_stream = frame.end_stream?
        @block_error = forced_error
      end
    end

    private def handle_continuation(frame : ContinuationFrame) : Nil
      buffer = @block_buffer
      # The parser only passes CONTINUATION frames inside a header block.
      return unless buffer
      buffer.write(frame.field_block)
      return unless frame.end_headers?
      @block_buffer = nil
      complete_header_block(@block_stream_id, buffer.to_slice, @block_end_stream, @block_error)
    end

    private def complete_header_block(stream_id : Int32, block : Bytes, end_stream : Bool,
                                      forced_error : ErrorCode?) : Nil
      list_of_headers = @spare_header_list || [] of HPACK::Header
      @spare_header_list = nil
      too_large = false
      begin
        @decoder.decode(block) { |header| list_of_headers << header }
      rescue error : HPACK::DecodeLimitError
        unless error.table_intact?
          connection_error(ErrorCode::EnhanceYourCalm, error.detail)
          return
        end
        too_large = true
      rescue error : HPACK::DecodingError
        connection_error(ErrorCode::CompressionError, error.detail)
        return
      rescue error : Mica::WorkBudgetExceededError
        connection_error(ErrorCode::EnhanceYourCalm, error.detail)
        return
      end
      if stream = @streams[stream_id]?
        receive_headers_on_stream(stream, list_of_headers, end_stream, too_large, forced_error)
        return
      end
      if discarded?(stream_id)
        # Ignored after our final GOAWAY; decoded to keep the table in step.
        count_control_frame
        return
      end
      unless idle?(stream_id)
        answer_frame_on_closed_stream(stream_id, nil, "HEADERS")
        return
      end
      if !peer_initiated?(stream_id) || @role.client?
        # A client never opens our parity of ids, and with push off a
        # server opens no stream with HEADERS.
        connection_error(ErrorCode::ProtocolError, "HEADERS opens stream #{stream_id}, which the peer may not open")
        return
      end
      open_peer_stream(stream_id, list_of_headers, end_stream, too_large, forced_error)
    end

    # A request opens a stream (server side).
    private def open_peer_stream(stream_id : Int32, list_of_headers : Array(HPACK::Header), end_stream : Bool,
                                 too_large : Bool, forced_error : ErrorCode?) : Nil
      @highest_peer_stream_id = stream_id
      # After our final GOAWAY new streams are ignored (section 6.8); the
      # block was still decoded, so it counts as a control frame.
      if stream_id > @goaway_last_stream_id
        count_control_frame
        return
      end
      @peer_streams_opened += 1
      @streams_opened_in_window += 1
      if @peer_streams_opened >= @limits.max_streams_per_connection
        send_final_goaway(stream_id)
      end
      if forced_error
        new_stream_error(stream_id, forced_error, "Malformed HEADERS on stream #{stream_id}")
        return
      end
      if @streams.size >= @limits.max_concurrent_streams
        new_stream_error(stream_id, ErrorCode::RefusedStream,
          "Stream #{stream_id} is over SETTINGS_MAX_CONCURRENT_STREAMS (#{@limits.max_concurrent_streams})")
        return
      end
      stream = take_spare_stream(stream_id, end_stream ? StreamState::HalfClosedRemote : StreamState::Open,
        @peer_initial_window_size.to_i64, @local_initial_window_size)
      if too_large
        answer_oversized_request(stream)
        return
      end
      result = FieldRules.check_request(list_of_headers, allows_extended_connect: allows_extended_connect?)
      if violation = result.violation
        new_stream_error(stream_id, ErrorCode::ProtocolError, violation)
        return
      end
      content_length = result.content_length
      if end_stream && content_length && content_length != 0
        new_stream_error(stream_id, ErrorCode::ProtocolError,
          "Request ends with its headers but declares content-length #{content_length}")
        return
      end
      stream.expected_content_length = content_length
      stream.final_headers_received = true
      # check_request found :method, so this finds it.
      if method = list_of_headers.find { |header| header.name == ":method" }
        stream.request_method = method.value
      end
      add_stream(stream)
      emit RequestReceived.new(stream_id, list_of_headers, end_stream)
      if priority = list_of_headers.find { |header| header.name == "priority" }
        urgency, incremental = FieldRules.parse_priority(priority.value)
        emit PriorityUpdated.new(stream_id, urgency, incremental)
      end
      emit StreamEnded.new(stream_id) if end_stream
    end

    # A request header list over the decoder's limit (an HPACK bomb, or
    # just too many fields) is answered 431 (section 10.5.1), and a
    # request still sending is then reset with NO_ERROR (section 8.1).
    private def answer_oversized_request(stream : Stream) : Nil
      add_stream(stream)
      write_header_block(stream.id, [HPACK::Header.new(":status", "431")], true)
      stream.final_headers_sent = true
      if stream.remote_open?
        queue_response(RstStreamFrame.new(stream.id.to_u32, ErrorCode::NoError))
        close_stream(stream, ClosedBy::LocalReset)
      else
        close_stream(stream, ClosedBy::EndStream)
      end
      emit StreamReset.new(stream.id, ErrorCode::NoError, false)
      count_reset
    end

    # A header block on a stream that is already open: trailers, or on a
    # client the response.
    private def receive_headers_on_stream(stream : Stream, list_of_headers : Array(HPACK::Header), end_stream : Bool,
                                          too_large : Bool, forced_error : ErrorCode?) : Nil
      stream_id = stream.id
      unless stream.remote_open?
        answer_frame_on_closed_stream(stream_id, stream, "HEADERS")
        return
      end
      if forced_error
        stream_error(stream_id, forced_error, "Malformed HEADERS on stream #{stream_id}")
        return
      end
      if too_large
        stream_error(stream_id, ErrorCode::EnhanceYourCalm, "Header list on stream #{stream_id} is over the limit")
        return
      end
      if !stream.final_headers_received?
        receive_response(stream, list_of_headers, end_stream)
        return
      end
      unless end_stream
        stream_error(stream_id, ErrorCode::ProtocolError, "Trailers on stream #{stream_id} do not end the stream")
        return
      end
      if violation = FieldRules.check_trailers(list_of_headers).violation || content_length_violation(stream, true)
        stream_error(stream_id, ErrorCode::ProtocolError, violation)
        return
      end
      emit TrailersReceived.new(stream_id, list_of_headers)
      remote_ended(stream)
    end

    # A response header block (client side).
    private def receive_response(stream : Stream, list_of_headers : Array(HPACK::Header), end_stream : Bool) : Nil
      stream_id = stream.id
      result = FieldRules.check_response(list_of_headers)
      if violation = result.violation
        stream_error(stream_id, ErrorCode::ProtocolError, violation)
        return
      end
      status = list_of_headers.first.value
      if status.starts_with?('1')
        if status == "101" || end_stream
          stream_error(stream_id, ErrorCode::ProtocolError, "Informational response #{status} is not allowed here")
          return
        end
        emit InformationalResponseReceived.new(stream_id, list_of_headers)
        return
      end
      stream.final_headers_received = true
      stream.expected_content_length = result.content_length
      stream.content_length_unchecked = true if status == "304" || stream.request_method == "HEAD"
      if violation = content_length_violation(stream, end_stream)
        stream_error(stream_id, ErrorCode::ProtocolError, violation)
        return
      end
      emit ResponseReceived.new(stream_id, list_of_headers, end_stream)
      remote_ended(stream) if end_stream
    end

    private def handle_rst_stream(frame : RstStreamFrame) : Nil
      stream_id = frame.stream_id.to_i32
      if stream = @streams[stream_id]?
        # A server's NO_ERROR after it finished its response asks the client
        # to stop sending (section 8.1): a normal ending, not a reset to
        # count. A server counts every reset a client sends, whatever its
        # code, or HEADERS+END_STREAM then RST_STREAM(NO_ERROR) would be
        # Rapid Reset that is never counted.
        countable = !(@role.client? && frame.error_code_value == ErrorCode::NoError.value && !stream.remote_open?)
        close_stream(stream, ClosedBy::RemoteReset)
        code = frame.error_code || ErrorCode::InternalError
        emit StreamReset.new(stream_id, code, true, frame.error_code_value)
        count_reset if countable
      elsif idle?(stream_id)
        connection_error(ErrorCode::ProtocolError, "RST_STREAM on idle stream #{stream_id}")
      end
      # A reset of a stream that is already closed (or ignored after our
      # final GOAWAY) changes nothing and is not counted.
    end

    private def handle_settings(frame : SettingsFrame) : Nil
      count_control_frame
      return if @terminated
      if frame.ack?
        list_of_settings = @list_of_unacknowledged_settings.shift?
        # An acknowledgment of nothing is ignored.
        return unless list_of_settings
        apply_acknowledged_settings(list_of_settings)
        emit SettingsAcknowledged.new(list_of_settings)
        return
      end
      @settings_received = true
      window_before = @peer_initial_window_size
      frame.list_of_settings.each do |setting|
        apply_peer_setting(setting)
        return if @terminated
      end
      queue_response(SettingsFrame.new(ack: true))
      emit SettingsChanged.new(frame.list_of_settings)
      delta = @peer_initial_window_size - window_before
      if delta > 0
        @streams.each_value do |stream|
          emit WindowUpdated.new(stream.id, delta) if stream.local_open?
        end
      end
    end

    private def apply_peer_setting(setting : Setting) : Nil
      value = setting.value
      case setting.id
      when .header_table_size?
        size = Math.min(value, MAX_ENCODER_TABLE_SIZE.to_u32).to_i32
        @encoder.max_table_size = size unless size == @encoder.max_table_size
      when .enable_push?
        if @role.client? && value == 1
          connection_error(ErrorCode::ProtocolError, "A server sent SETTINGS_ENABLE_PUSH 1")
        end
      when .max_concurrent_streams?
        @peer_max_concurrent_streams = value
      when .initial_window_size?
        delta = value.to_i64 - @peer_initial_window_size
        if delta > 0 && (stream = @streams.each_value.max_by?(&.send_window)) && stream.send_window + delta > MAX_WINDOW_SIZE
          connection_error(ErrorCode::FlowControlError,
            "SETTINGS_INITIAL_WINDOW_SIZE of #{value} takes stream #{stream.id}'s window over 2^31-1")
          return
        end
        @streams.each_value { |each_stream| each_stream.send_window += delta }
        @peer_initial_window_size = value.to_i32
      when .max_frame_size?
        @peer_max_frame_size = value.to_i32
      when .max_header_list_size?
        @peer_max_header_list_size = value
      when .enable_connect_protocol?
        # RFC 8441 section 3: a peer that sent 1 may not take it back.
        if @peer_enable_connect_protocol && value == 0
          connection_error(ErrorCode::ProtocolError, "SETTINGS_ENABLE_CONNECT_PROTOCOL went from 1 to 0")
          return
        end
        @peer_enable_connect_protocol = value == 1
      else
        # SETTINGS_NO_RFC7540_PRIORITIES needs no action: Mica ignores
        # RFC 7540 priorities either way.
      end
    end

    private def handle_ping(frame : PingFrame) : Nil
      count_control_frame
      return if @terminated
      opaque = Bytes.new(8)
      IO::ByteFormat::BigEndian.encode(frame.opaque_data, opaque)
      if frame.ack?
        emit PingAcknowledged.new(opaque)
      else
        queue_response(PingFrame.new(frame.opaque_data, ack: true))
        emit PingReceived.new(opaque)
      end
    end

    private def handle_goaway(frame : GoawayFrame) : Nil
      count_control_frame
      return if @terminated
      last = frame.last_stream_id.to_i32
      earlier = @peer_goaway_last_stream_id
      # The last stream id may only go down (section 6.8).
      last = earlier if earlier && earlier < last
      changed = earlier.nil? || last < earlier || frame.error_code_value != @peer_goaway_error_code_value
      @peer_goaway_last_stream_id = last
      @peer_goaway_error_code_value = frame.error_code_value
      return unless changed
      code = frame.error_code || ErrorCode::InternalError
      emit ConnectionTerminated.new(code, last, frame.debug_data, true, frame.error_code_value)
      return unless earlier.nil? || last < earlier
      # Our streams above the last id were never processed: safe to retry.
      list_of_refused_ids = [] of Int32
      @streams.each_key do |stream_id|
        list_of_refused_ids << stream_id unless peer_initiated?(stream_id) || stream_id <= last
      end
      list_of_refused_ids.each do |stream_id|
        if stream = @streams[stream_id]?
          close_stream(stream, ClosedBy::RemoteReset)
          emit StreamReset.new(stream_id, ErrorCode::RefusedStream, true)
        end
      end
    end

    private def handle_window_update(frame : WindowUpdateFrame) : Nil
      stream_id = frame.stream_id.to_i32
      increment = frame.increment.to_i64
      if stream_id == 0
        if @connection_send_window + increment > MAX_WINDOW_SIZE
          connection_error(ErrorCode::FlowControlError, "WINDOW_UPDATE takes the connection window over 2^31-1")
          return
        end
        @connection_send_window += increment
        emit WindowUpdated.new(0, increment.to_i32)
      elsif stream = @streams[stream_id]?
        if stream.send_window + increment > MAX_WINDOW_SIZE
          stream_error(stream_id, ErrorCode::FlowControlError,
            "WINDOW_UPDATE takes stream #{stream_id}'s window over 2^31-1")
          return
        end
        stream.send_window += increment
        emit WindowUpdated.new(stream_id, increment.to_i32) if stream.local_open?
      elsif idle?(stream_id)
        connection_error(ErrorCode::ProtocolError, "WINDOW_UPDATE on idle stream #{stream_id}")
      end
      # On a closed stream it is ignored (section 6.9).
    end

    # --- Stream bookkeeping ---

    private def peer_initiated?(stream_id : Int32) : Bool
      @role.server? ? stream_id.odd? : stream_id.even?
    end

    # Returns true for a peer stream opened after our final GOAWAY: its
    # frames are ignored (section 6.8), with no answer and no count.
    private def discarded?(stream_id : Int32) : Bool
      peer_initiated?(stream_id) && @goaway_last_stream_id < stream_id <= @highest_peer_stream_id &&
        !@streams.has_key?(stream_id)
    end

    # Returns true for a stream id no side has used yet.
    private def idle?(stream_id : Int32) : Bool
      return false if stream_id <= 0
      if peer_initiated?(stream_id)
        stream_id > @highest_peer_stream_id
      else
        stream_id > @highest_local_stream_id
      end
    end

    private def open_local_stream(stream_id : Int32, list_of_headers : Array(HPACK::Header), end_stream : Bool) : Nil
      unless @role.client? && !peer_initiated?(stream_id) && idle?(stream_id)
        raise StreamClosedError.new("Stream #{stream_id} is not open, and this side cannot open it")
      end
      if @goaway_phase.final? || @peer_goaway_last_stream_id
        raise ConnectionClosedError.new("GOAWAY was sent or received; no new streams")
      end
      if (allowed = @peer_max_concurrent_streams) && @streams.size >= allowed
        raise ConnectionStateError.new("The peer allows #{allowed} concurrent streams")
      end
      if !@peer_enable_connect_protocol && list_of_headers.any? { |header| header.name == FieldRules::PROTOCOL_PSEUDO_NAME }
        raise ConnectionStateError.new("The server has not sent SETTINGS_ENABLE_CONNECT_PROTOCOL 1; :protocol cannot be sent")
      end
      result = FieldRules.check_request(list_of_headers, allows_extended_connect: @peer_enable_connect_protocol)
      check_outbound(stream_id, "a request", result)
      declared = sent_content_length_of(result)
      raise_unless_content_length_sent(stream_id, declared, 0_u64) if end_stream
      @highest_local_stream_id = stream_id
      @streams_opened_in_window += 1
      stream = Stream.new(stream_id, end_stream ? StreamState::HalfClosedLocal : StreamState::Open,
        @peer_initial_window_size.to_i64, @local_initial_window_size)
      stream.final_headers_sent = true
      stream.sent_content_length = declared
      if method = list_of_headers.find { |header| header.name == ":method" }
        stream.request_method = method.value
      end
      add_stream(stream)
      write_header_block(stream_id, list_of_headers, end_stream)
    end

    # Puts a newly opened stream in the table; it is the stream used last.
    private def add_stream(stream : Stream) : Nil
      @streams[stream.id] = stream
      @last_used_stream = stream
    end

    # Returns the open stream *stream_id*: the stream used last when its id
    # matches, with no table lookup, or else the table's, which becomes the
    # stream used last. Nil when the stream is not open.
    private def open_stream_used_last_or_looked_up(stream_id : Int32) : Stream?
      last_used_stream = @last_used_stream
      return last_used_stream if last_used_stream && last_used_stream.id == stream_id
      stream = @streams[stream_id]?
      @last_used_stream = stream if stream
      stream
    end

    private def sendable_stream(stream_id : Int32) : Stream
      stream = @streams[stream_id]?
      raise StreamClosedError.new("Stream #{stream_id} is closed for sending") unless stream && stream.local_open?
      stream
    end

    private def flow_control_window(stream : Stream) : Int64
      Math.max(Math.min(stream.send_window, @connection_send_window), 0_i64)
    end

    private def remote_ended(stream : Stream) : Nil
      emit StreamEnded.new(stream.id)
      if stream.state.open?
        stream.state = StreamState::HalfClosedRemote
      else
        close_stream(stream, ClosedBy::EndStream)
      end
    end

    private def local_ended(stream : Stream) : Nil
      if stream.state.open?
        stream.state = StreamState::HalfClosedLocal
      else
        close_stream(stream, ClosedBy::EndStream)
      end
    end

    private def close_stream(stream : Stream, closed_by : ClosedBy) : Nil
      stream.state = StreamState::Closed
      @streams.delete(stream.id)
      # A closed stream's object is reused for the next stream the peer
      # opens, which may never enter the table (a malformed request).
      @last_used_stream = nil if @last_used_stream.same?(stream)
      remember_closed(stream.id, closed_by)
      unacknowledged = stream.unacknowledged_bytes
      # Nothing outside the core holds a stream object; this one is now
      # out of every table, so the next stream the peer opens reuses it.
      @spare_stream = stream
      return if unacknowledged == 0
      if closed_by.end_stream?
        # The application may still acknowledge a body it is reading.
        @closed_unacknowledged[stream.id] = unacknowledged
        if @closed_unacknowledged.size > CLOSED_STREAMS_KEPT
          oldest_id, oldest_bytes = @closed_unacknowledged.first
          @closed_unacknowledged.delete(oldest_id)
          credit_connection(oldest_bytes)
        end
      else
        credit_connection(unacknowledged)
      end
    end

    private def remember_closed(stream_id : Int32, closed_by : ClosedBy) : Nil
      list_of_closed_streams = @list_of_closed_streams
      if list_of_closed_streams.size < CLOSED_STREAMS_KEPT
        list_of_closed_streams << {stream_id, closed_by}
      else
        list_of_closed_streams[@next_closed_stream_slot] = {stream_id, closed_by}
        @next_closed_stream_slot = (@next_closed_stream_slot + 1) % CLOSED_STREAMS_KEPT
      end
    end

    # Returns how *stream_id* closed, or nil when it is not among the last
    # `CLOSED_STREAMS_KEPT` streams closed. Looks from the newest entry
    # back; only frames on a stream that is no longer open come here.
    private def closed_reason(stream_id : Int32) : ClosedBy?
      list_of_closed_streams = @list_of_closed_streams
      count = list_of_closed_streams.size
      count.times do |step|
        closed_id, closed_by = list_of_closed_streams.unsafe_fetch((@next_closed_stream_slot - 1 - step) % count)
        return closed_by if closed_id == stream_id
      end
      nil
    end

    # Returns a stream object for a new peer stream: the spare one, set
    # up as new, or a new one.
    private def take_spare_stream(stream_id : Int32, state : StreamState, send_window : Int64,
                                  receive_window : Int64) : Stream
      if stream = @spare_stream
        @spare_stream = nil
        stream.reopen(stream_id, state, send_window, receive_window)
        stream
      else
        Stream.new(stream_id, state, send_window, receive_window)
      end
    end

    # A stream error the core found: RST_STREAM, a `StreamReset` for a
    # stream the application knows, and a count toward the reset limit.
    private def stream_error(stream_id : Int32, error_code : ErrorCode, detail : String) : Nil
      queue_response(RstStreamFrame.new(stream_id.to_u32, error_code))
      if stream = @streams[stream_id]?
        close_stream(stream, ClosedBy::LocalReset)
        emit StreamReset.new(stream_id, error_code, false)
      end
      count_reset
    end

    # A stream error on the HEADERS that opened the stream.
    private def new_stream_error(stream_id : Int32, error_code : ErrorCode, detail : String) : Nil
      queue_response(RstStreamFrame.new(stream_id.to_u32, error_code))
      remember_closed(stream_id, ClosedBy::LocalReset)
      emit StreamReset.new(stream_id, error_code, false)
      count_reset
    end

    private def content_length_violation(stream : Stream, end_stream : Bool) : String?
      expected = stream.expected_content_length
      return nil if expected.nil? || stream.content_length_unchecked?
      received = stream.received_content_bytes
      if received > expected || (end_stream && received != expected)
        "Stream #{stream.id} declared content-length #{expected} and carried #{received} DATA bytes"
      end
    end

    # Raises `ArgumentError` unless the DATA bytes sent on *stream*, with
    # *more* about to be queued, add up to the `content-length` its final
    # headers declared (RFC 9113 section 8.1.1). Nothing to check when
    # none was declared.
    private def check_sent_content_length_at_end(stream : Stream, more : UInt64 = 0_u64) : Nil
      raise_unless_content_length_sent(stream.id, stream.sent_content_length, stream.sent_content_bytes + more)
    end

    # Raises `ArgumentError` when a message that declared *declared* bytes
    # would end on *stream_id* after *sent*. Nil *declared* passes.
    private def raise_unless_content_length_sent(stream_id : Int32, declared : UInt64?, sent : UInt64) : Nil
      return if declared.nil? || sent == declared
      raise ArgumentError.new("Cannot end stream #{stream_id}: content-length #{declared} declared " \
                              "and #{sent} bytes sent (RFC 9113 section 8.1.1)")
    end

    # The `content-length` a block we send declares, as the count of DATA
    # bytes its message must carry; nil when it declares none.
    private def sent_content_length_of(result : FieldRules::Result) : UInt64?
      if content_length = result.content_length
        content_length.to_u64
      end
    end

    # --- Flow control we grant ---

    private def acknowledge(stream : Stream, byte_count : Int64) : Nil
      credit = Math.min(byte_count, stream.unacknowledged_bytes)
      return if credit <= 0
      stream.unacknowledged_bytes -= credit
      credit_connection(credit)
      return unless stream.remote_open?
      stream.pending_credit += credit
      if stream.pending_credit >= Math.max(@limits.initial_window_size // 2, 1)
        queue_frame(WindowUpdateFrame.new(stream.id.to_u32, stream.pending_credit.to_u32))
        stream.receive_window += stream.pending_credit
        stream.pending_credit = 0_i64
      end
    end

    private def credit_connection(byte_count : Int64) : Nil
      return if byte_count <= 0
      @connection_pending_credit += byte_count
      if @connection_pending_credit >= Math.max(@limits.connection_window_size // 2, 1)
        queue_frame(WindowUpdateFrame.new(0_u32, @connection_pending_credit.to_u32))
        @connection_receive_window += @connection_pending_credit
        @connection_pending_credit = 0_i64
      end
    end

    # --- SETTINGS we send ---

    private def initial_settings : Array(Setting)
      list_of_settings = [] of Setting
      table_bytes = @limits.hpack_limits.max_table_bytes
      if table_bytes != HPACK::DEFAULT_TABLE_SIZE
        list_of_settings << Setting.new(SettingId::HeaderTableSize, table_bytes.to_u32)
      end
      list_of_settings << Setting.new(SettingId::EnablePush, 0_u32) if @role.client?
      list_of_settings << Setting.new(SettingId::MaxConcurrentStreams, @limits.max_concurrent_streams.to_u32)
      if @limits.initial_window_size != DEFAULT_WINDOW_SIZE
        list_of_settings << Setting.new(SettingId::InitialWindowSize, @limits.initial_window_size.to_u32)
      end
      if @limits.frame_limits.max_frame_size != DEFAULT_MAX_FRAME_SIZE
        list_of_settings << Setting.new(SettingId::MaxFrameSize, @limits.frame_limits.max_frame_size.to_u32)
      end
      list_of_settings << Setting.new(SettingId::MaxHeaderListSize, @limits.max_header_list_bytes.to_u32)
      list_of_settings << Setting.new(SettingId::EnableConnectProtocol, 1_u32) if allows_extended_connect?
      list_of_settings
    end

    # Queues our SETTINGS. A raise applies at once, since the peer may use
    # it as soon as it reads the frame; a cut waits for the acknowledgment.
    private def send_settings(list_of_settings : Array(Setting)) : Nil
      queue_frame(SettingsFrame.new(list_of_settings))
      @list_of_unacknowledged_settings << list_of_settings
      list_of_settings.each do |setting|
        case setting.id
        when .header_table_size?
          size = setting.value.to_i32
          @decoder.max_table_size = size if size > @decoder.max_table_size
        when .initial_window_size?
          size = setting.value.to_i64
          adjust_local_initial_window(size) if size > @local_initial_window_size
        end
      end
    end

    private def apply_acknowledged_settings(list_of_settings : Array(Setting)) : Nil
      list_of_settings.each do |setting|
        case setting.id
        when .header_table_size?
          size = setting.value.to_i32
          @decoder.max_table_size = size if size < @decoder.max_table_size
        when .initial_window_size?
          size = setting.value.to_i64
          adjust_local_initial_window(size) if size < @local_initial_window_size
        end
      end
    end

    private def adjust_local_initial_window(size : Int64) : Nil
      delta = size - @local_initial_window_size
      @streams.each_value { |stream| stream.receive_window += delta }
      @local_initial_window_size = size
    end

    # --- GOAWAY and errors ---

    private def send_final_goaway(last_stream_id : Int32) : Nil
      return if @goaway_phase.final?
      queue_frame(GoawayFrame.new(last_stream_id.to_u32, ErrorCode::NoError))
      @goaway_phase = GoawayPhase::Final
      @goaway_last_stream_id = last_stream_id
    end

    # A connection error: GOAWAY with *error_code*, `ConnectionTerminated`,
    # and no more events.
    private def connection_error(error_code : ErrorCode, detail : String) : Nil
      return if @terminated
      debug_data = detail.to_slice
      debug_data = debug_data[0, MAX_DEBUG_DATA_BYTES] if debug_data.size > MAX_DEBUG_DATA_BYTES
      queue_frame(GoawayFrame.new(@highest_peer_stream_id.to_u32, error_code, debug_data))
      @goaway_phase = GoawayPhase::Final
      @goaway_last_stream_id = @highest_peer_stream_id
      @events << ConnectionTerminated.new(error_code, @highest_peer_stream_id, debug_data, false)
      @terminated = true
    end

    private def check_not_terminated : Nil
      raise ConnectionClosedError.new("The connection ended with an error") if @terminated
    end

    # --- Abuse counters ---

    # A window holds `abuse_window_frames` frames: the frame after them
    # starts the next one and counts in it.
    private def count_frame : Nil
      restart_window if !@clock_driven && @frames_in_window >= @limits.abuse_window_frames
      @frames_in_window += 1
    end

    private def restart_window : Nil
      @frames_in_window = 0
      @resets_in_window = 0
      @streams_opened_in_window = 0
      @control_frames_in_window = 0
    end

    private def count_reset : Nil
      @resets_in_window += 1
      if @resets_in_window > @limits.max_resets_per_window
        connection_error(ErrorCode::EnhanceYourCalm, "More than #{@limits.max_resets_per_window} stream resets in a window")
      elsif @resets_in_window > @limits.reset_ratio_floor && @resets_in_window * 2 > @streams_opened_in_window
        connection_error(ErrorCode::EnhanceYourCalm,
          "#{@resets_in_window} stream resets for #{@streams_opened_in_window} streams opened in a window")
      end
    end

    private def count_control_frame : Nil
      @control_frames_in_window += 1
      if @control_frames_in_window > @limits.max_control_frames_per_window
        connection_error(ErrorCode::EnhanceYourCalm,
          "More than #{@limits.max_control_frames_per_window} control frames in a window")
      end
    end

    private def check_response_bytes : Nil
      if @response_bytes_pending > @limits.max_outbound_queue_bytes
        connection_error(ErrorCode::EnhanceYourCalm,
          "The peer left #{@response_bytes_pending} bytes of answers unread")
      end
    end

    # --- Output ---

    private def emit(event : Event) : Nil
      @events << event unless @terminated
    end

    private def queue_frame(frame : Frame) : Nil
      frame.write(outbound, max_frame_size: @peer_max_frame_size)
    end

    # Writes the 9-byte header of a DATA frame into *header*, as
    # `DataFrame#write` writes it.
    private def write_data_frame_header(header : Bytes, stream_id : Int32, payload_bytesize : Int32, end_stream : Bool) : Nil
      header[0] = (payload_bytesize >> 16).to_u8!
      header[1] = (payload_bytesize >> 8).to_u8!
      header[2] = payload_bytesize.to_u8!
      header[3] = FrameType::Data.value
      header[4] = end_stream ? Flags::END_STREAM : 0_u8
      IO::ByteFormat::BigEndian.encode(stream_id.to_u32 & MAX_STREAM_ID, header[5, 4])
    end

    # The buffer frames are queued in, taken from `OutboundBin` when none is.
    private def outbound : IO::Memory
      @outbound ||= OutboundBin::INSTANCE.take
    end

    # Queues a frame the core sends in answer to the peer, which counts
    # toward the unread-answers cap.
    private def queue_response(frame : Frame) : Nil
      return if @terminated
      @response_bytes_pending += FRAME_HEADER_SIZE + frame.payload_size
      queue_frame(frame)
    end

    # Encodes the block into a buffer taken from `OutboundBin` for the
    # call; each frame copies its part into the outbound buffer as it is
    # queued.
    private def write_header_block(stream_id : Int32, list_of_headers : Array(HPACK::Header), end_stream : Bool) : Nil
      header_block = OutboundBin::INSTANCE.take
      begin
        @encoder.encode(list_of_headers, header_block)
        queue_header_block(stream_id, header_block.to_slice, end_stream)
      ensure
        OutboundBin::INSTANCE.give_back(header_block)
      end
    end

    private def queue_header_block(stream_id : Int32, block : Bytes, end_stream : Bool) : Nil
      size = @peer_max_frame_size
      if block.size <= size
        queue_frame(HeadersFrame.new(stream_id.to_u32, block, end_stream: end_stream, end_headers: true))
        return
      end
      queue_frame(HeadersFrame.new(stream_id.to_u32, block[0, size], end_stream: end_stream, end_headers: false))
      offset = size
      while offset < block.size
        chunk = Math.min(size, block.size - offset)
        queue_frame(ContinuationFrame.new(stream_id.to_u32, block[offset, chunk],
          end_headers: offset + chunk == block.size))
        offset += chunk
      end
    end

    private def informational_status?(list_of_headers : Array(HPACK::Header)) : Bool
      status = list_of_headers.find { |header| header.name == ":status" }
      !status.nil? && status.value.starts_with?('1')
    end

    # Raises `ArgumentError` naming the rule *result* reports broken, so a
    # malformed block we would send (RFC 9113 sections 8.2.1 and 8.3) fails
    # here, before anything is queued, instead of at the peer.
    private def check_outbound(stream_id : Int32, kind : String, result : FieldRules::Result) : Nil
      if violation = result.violation
        raise ArgumentError.new("Cannot send #{kind} on stream #{stream_id}: #{violation}")
      end
    end

    # Returns *list_of_headers* with lowercase names and without the
    # connection-specific fields HTTP/2 forbids (section 8.2.2).
    private def outbound_headers(list_of_headers : Array(HPACK::Header)) : Array(HPACK::Header)
      return list_of_headers if list_of_headers.all? { |header| sendable_as_is?(header) }
      list_of_headers.compact_map do |header|
        name = header.name.downcase
        next if FieldRules::CONNECTION_SPECIFIC_NAMES.includes?(name)
        next if name == "te" && header.value != "trailers"
        name == header.name ? header : header.copy_with(name: name)
      end
    end

    private def sendable_as_is?(header : HPACK::Header) : Bool
      name = header.name
      # The block form of each_byte makes no iterator object.
      name.each_byte { |byte| return false if 0x41 <= byte <= 0x5a }
      return false if FieldRules::CONNECTION_SPECIFIC_NAMES.includes?(name)
      !(name == "te" && header.value != "trailers")
    end
  end
end
