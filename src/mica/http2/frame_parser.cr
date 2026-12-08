module Mica::HTTP2
  # Turns the bytes one peer sends into frames, without I/O: feed it chunks
  # of any size as they arrive and take the frames that are complete. A
  # stream fed one byte at a time gives the same frames as the same stream
  # fed at once.
  #
  # ```
  # parser = Mica::HTTP2::FrameParser.new(limits: Mica::HTTP2::FrameLimits::PUBLIC_SERVER, expect_preface: true)
  # parser.feed(chunk) { |frame| handle(frame) }
  # ```
  #
  # A server parser (*expect_preface* true) first checks the 24-byte
  # client preface, failing on the first byte that differs. A frame whose
  # header declares more than `FrameLimits#max_frame_size` fails as soon as
  # its header arrives. The parser holds the bytes it was fed but has not
  # yet turned into frames: at most one frame plus the last chunk.
  # `#feed_in_place` parses a chunk where it lies and keeps only the part
  # of a frame still waiting for bytes, so a parser fed whole frames that
  # way holds no buffer at all, and one fed a frame in pieces holds that
  # frame alone: at most `#max_retained_bytesize`.
  #
  # Every rule is described with the `FrameError` it raises; see
  # `FrameError` for what the parser does after one.
  #
  # WARNING: A parser is not concurrency-safe; one fiber owns it.
  class FrameParser
    # The limits this parser enforces.
    getter limits : FrameLimits

    # The least `#max_retained_bytesize` reports. A drained buffer of any
    # size is let go (see `#feed_in_place`); `#feed` keeps its own.
    RETAINED_BUFFER_BYTESIZE = 4_096

    # The input being parsed: the parser's own storage, or the chunk
    # `#feed_in_place` lends while its block runs.
    @buffer : Bytes = Bytes.empty
    # The parser's own storage, set aside while `#feed_in_place` parses a
    # lent chunk.
    @owned_buffer : Bytes = Bytes.empty
    @is_parsing_in_place = false
    # True while `@buffer` is the chunk `#feed_in_place` lends.
    @is_lending_input = false
    # The part of a `#feed_in_place` chunk left after the bytes copied to
    # complete a frame that was waiting; lent once that frame is parsed.
    @rest_to_lend : Bytes = Bytes.empty
    @start = 0
    @end = 0
    # Bytes consumed before `@buffer[@start]`, for error offsets.
    @consumed = 0_i64
    @preface_left : Int32
    # The stream whose header block is open (waiting for CONTINUATION),
    # or nil.
    @open_block_stream : UInt32? = nil
    @open_block_bytes = 0_i64
    @continuation_frames = 0
    @failure : Exception? = nil

    #
    # With *lends_field_blocks* the field block of a HEADERS or
    # CONTINUATION frame is a view of the parser's own buffer instead of a
    # copy: it is valid only until the next `feed`, so the caller must
    # decode or copy it first. The connection core, which decodes each
    # block (or copies a partial one) before it feeds more bytes, lends;
    # every other caller gets copies.
    #
    # With *lends_data_payloads* the payload of a DATA frame parsed from a
    # chunk `#feed_in_place` lends is a view of that chunk instead of a
    # copy: it stays valid as long as the caller leaves the chunk unchanged,
    # after the block too. A DATA frame completed from the parser's own
    # buffer (one that arrived in pieces, or through `#feed`) still gets a
    # copy, since that buffer is reused. The connection core turns it on
    # for the block form of `Connection#receive_data` only (see
    # `#lends_data_payloads=`).
    def initialize(*, @limits : FrameLimits, expect_preface : Bool, @lends_field_blocks : Bool = false,
                   @lends_data_payloads : Bool = false)
      @preface_left = expect_preface ? PREFACE.size : 0
    end

    # Whether the payload of a DATA frame parsed from a lent chunk views
    # that chunk (see `.new`); set it to change that for the frames parsed
    # from then on.
    property? lends_data_payloads : Bool

    # Returns true once the client preface has arrived (always true for a
    # parser that does not expect one).
    def preface_received? : Bool
      @preface_left == 0
    end

    # Returns true while the parser holds bytes it has not turned into a
    # frame yet: part of the preface or of a frame (`next_frame` returned
    # nil with input left over).
    def partial_input_buffered? : Bool
      @end > @start || (0 < @preface_left < PREFACE.size)
    end

    # Returns true while a header block waits for CONTINUATION frames.
    def inside_header_block? : Bool
      !@open_block_stream.nil?
    end

    # Counts *bytes* as parsed and returns `true` when they are exactly one
    # whole, non-empty DATA frame on *stream_id* with no flag set (no
    # padding, no END_STREAM) and the parser stands between frames:
    # `#feed_in_place` would parse that one frame and leave nothing. The
    # caller takes the payload, which follows the `FRAME_HEADER_SIZE` bytes
    # of the header, itself. Returns `false`, changing nothing, otherwise.
    def skip_lone_data_frame(bytes : Bytes, stream_id : Int32) : Bool
      payload_bytesize = bytes.size - FRAME_HEADER_SIZE
      return false unless 0 < payload_bytesize <= @limits.max_frame_size
      # A parser that failed still holds the bytes of the frame it failed on.
      return false if @end > @start || @preface_left > 0 || @is_parsing_in_place || @open_block_stream
      # The length (24 bits) and the type (0 for DATA), then the flags, then
      # the stream id, whose top bit is reserved and ignored.
      length_and_type = IO::ByteFormat::BigEndian.decode(UInt32, bytes[0, 4])
      return false unless length_and_type == payload_bytesize.to_u32 << 8 && bytes[4] == 0
      return false unless IO::ByteFormat::BigEndian.decode(UInt32, bytes[5, 4]) & MAX_STREAM_ID == stream_id
      @consumed += bytes.size
      true
    end

    # Adds *bytes* to the input.
    def feed(bytes : Bytes) : Nil
      raise ArgumentError.new("feed cannot run inside feed_in_place") if @is_parsing_in_place
      return if bytes.empty?
      if @buffer.size - @end < bytes.size
        kept = @end - @start
        if @buffer.size < kept + bytes.size
          grown = Bytes.new(Math.max(@buffer.size * 2, kept + bytes.size))
          grown.copy_from(@buffer[@start, kept])
          @buffer = grown
        else
          @buffer.to_unsafe.move_from(@buffer.to_unsafe + @start, kept)
        end
        @start = 0
        @end = kept
      end
      @buffer[@end, bytes.size].copy_from(bytes)
      @end += bytes.size
    end

    # Adds *bytes* to the input without copying them, for the length of the
    # block: inside it, `#next_frame` returns the frames they complete,
    # viewing *bytes* themselves. When the block returns (or raises), the
    # bytes of a frame still incomplete are copied into the parser's own
    # buffer, so the caller may reuse *bytes* afterward; frames, and field
    # blocks lent with *lends_field_blocks*, must not be kept past the block.
    # When earlier bytes still wait for the rest of their frame, only the
    # bytes that complete it are copied after them; that frame is parsed
    # from the parser's own buffer and the rest of *bytes* where it lies.
    #
    # The parser's own buffer is sized to the one frame it waits for, not
    # grown by doubling, and is let go once its frame is parsed, so the
    # parser holds a buffer only while a frame is incomplete. Between calls
    # it keeps at most `#max_retained_bytesize`.
    def feed_in_place(bytes : Bytes, &) : Nil
      raise ArgumentError.new("feed_in_place cannot be nested") if @is_parsing_in_place
      rest = bytes
      if @end > @start
        while !rest.empty? && (missing = bytes_missing_from(@buffer[@start, @end - @start])) > 0
          count = Math.min(missing, rest.size)
          hold(rest[0, count], room_for: missing)
          rest = rest[count, rest.size - count]
        end
      end
      @rest_to_lend = rest
      @is_parsing_in_place = true
      lend_rest_once_drained
      begin
        yield
      ensure
        if @is_lending_input
          leftover = @buffer[@start, @end - @start]
          @buffer = @owned_buffer
          @owned_buffer = Bytes.empty
          @start = 0
          @end = 0
        else
          leftover = @rest_to_lend
        end
        @rest_to_lend = Bytes.empty
        @is_parsing_in_place = false
        @is_lending_input = false
        unless leftover.empty?
          room_for = leftover.size + bytes_missing_from(leftover)
          # A drained buffer larger than the frame now waiting needs is let
          # go; one big enough for it (an upload's next full-size frame) is
          # reused.
          @buffer = Bytes.empty if @start == @end && @buffer.size > room_for
          hold(leftover, room_for: room_for)
        end
        release_drained_buffer
      end
    end

    # :nodoc:
    #
    # Returns the capacity, in bytes, of the buffer the parser keeps between
    # calls: zero once every frame fed through `#feed_in_place` was whole.
    def retained_bytesize : Int32
      (@is_lending_input ? @owned_buffer : @buffer).size
    end

    # :nodoc:
    #
    # Returns the most bytes `#retained_bytesize` reaches between calls of
    # `#feed_in_place` on a parser that has not failed:
    # `RETAINED_BUFFER_BYTESIZE`, or one whole frame of the largest size
    # the limits allow while that frame arrives in pieces, whichever is
    # larger.
    def max_retained_bytesize : Int32
      Math.max(RETAINED_BUFFER_BYTESIZE, FRAME_HEADER_SIZE + @limits.max_frame_size)
    end

    # Adds *bytes* to the input and yields every frame now complete.
    def feed(bytes : Bytes, & : Frame ->) : Nil
      feed(bytes)
      while frame = next_frame
        yield frame
      end
    end

    # Returns the next complete frame, or nil when more bytes are needed.
    # Skips frames of unknown types.
    def next_frame : Frame?
      if failure = @failure
        raise failure
      end
      lend_rest_once_drained
      return nil unless check_preface
      loop do
        lend_rest_once_drained
        available = @end - @start
        return nil if available < FRAME_HEADER_SIZE
        header = @buffer[@start, FRAME_HEADER_SIZE]
        length = (header[0].to_i32 << 16) | (header[1].to_i32 << 8) | header[2].to_i32
        type_value = header[3]
        flags = header[4]
        stream_id = IO::ByteFormat::BigEndian.decode(UInt32, header[5, 4]) & MAX_STREAM_ID
        if length > @limits.max_frame_size
          connection_error(ErrorCode::FrameSizeError,
            "Frame of #{length} bytes is over SETTINGS_MAX_FRAME_SIZE (#{@limits.max_frame_size})")
        end
        return nil if available < FRAME_HEADER_SIZE + length
        payload = @buffer[@start + FRAME_HEADER_SIZE, length]
        type = FrameType.from_value?(type_value)
        check_header_block_sequence(type, stream_id)
        unless type
          advance(FRAME_HEADER_SIZE + length)
          next
        end
        frame = begin
          parse(type, flags, stream_id, payload)
        rescue error : FrameError
          if error.connection_error?
            @failure = error
          else
            advance(FRAME_HEADER_SIZE + length)
          end
          raise error
        end
        advance(FRAME_HEADER_SIZE + length)
        return frame
      end
    end

    # Inside `#feed_in_place`, once the frame completed from the parser's
    # own buffer is parsed, parses the rest of the chunk where it lies.
    private def lend_rest_once_drained : Nil
      return if @rest_to_lend.empty? || @end > @start
      @owned_buffer = @buffer
      @buffer = @rest_to_lend
      @rest_to_lend = Bytes.empty
      @start = 0
      @end = @buffer.size
      @is_lending_input = true
    end

    # Returns how many bytes past *held*, input not yet parsed, complete the
    # preface or the frame *held* ends inside: 0 when it ends on a frame
    # boundary, or when its last header declares a frame over
    # `FrameLimits#max_frame_size` (that frame fails once it is parsed).
    private def bytes_missing_from(held : Bytes) : Int32
      return @preface_left - held.size if held.size < @preface_left
      index = @preface_left
      loop do
        left = held.size - index
        return 0 if left == 0
        return FRAME_HEADER_SIZE - left if left < FRAME_HEADER_SIZE
        length = (held[index].to_i32 << 16) | (held[index + 1].to_i32 << 8) | held[index + 2].to_i32
        return 0 if length > @limits.max_frame_size
        return FRAME_HEADER_SIZE + length - left if left < FRAME_HEADER_SIZE + length
        index += FRAME_HEADER_SIZE + length
      end
    end

    # Copies *chunk* after the input the parser holds, first making room for
    # *room_for* bytes there. A buffer too small is replaced by one sized to
    # what it must hold, not doubled: the carry-over of one incomplete frame.
    private def hold(chunk : Bytes, *, room_for : Int32) : Nil
      kept = @end - @start
      needed = kept + room_for
      if @buffer.size < needed
        grown = Bytes.new(needed)
        grown.copy_from(@buffer[@start, kept])
        @buffer = grown
        @start = 0
        @end = kept
      elsif @buffer.size - @start < needed
        @buffer.to_unsafe.move_from(@buffer.to_unsafe + @start, kept)
        @start = 0
        @end = kept
      end
      @buffer[@end, chunk.size].copy_from(chunk)
      @end += chunk.size
    end

    # Lets go of the parser's own buffer once every byte in it was parsed,
    # so a connection between frames holds none.
    private def release_drained_buffer : Nil
      @buffer = Bytes.empty if @start == @end && !@buffer.empty?
    end

    private def advance(count : Int32) : Nil
      @start += count
      @consumed += count
      if @start == @end
        @start = 0
        @end = 0
      end
    end

    private def check_preface : Bool
      return true if @preface_left == 0
      offset = PREFACE.size - @preface_left
      count = Math.min(@preface_left, @end - @start)
      count.times do |index|
        next if @buffer[@start + index] == PREFACE[offset + index]
        @consumed += index
        error = FrameError.new("Connection preface does not match at byte #{offset + index}", position,
          ErrorCode::ProtocolError, true)
        @failure = error
        raise error
      end
      advance(count)
      @preface_left -= count
      @preface_left == 0
    end

    private def position : Core::Position
      Core::Position.new(@consumed)
    end

    private def connection_error(code : ErrorCode, detail : String) : NoReturn
      error = FrameError.new(detail, position, code, true)
      @failure = error
      raise error
    end

    # RFC 9113 section 6.10: a header block is one HEADERS or PUSH_PROMISE
    # frame followed only by CONTINUATION frames on its stream.
    private def check_header_block_sequence(type : FrameType?, stream_id : UInt32) : Nil
      if open_stream = @open_block_stream
        unless type == FrameType::Continuation && stream_id == open_stream
          connection_error(ErrorCode::ProtocolError,
            "Expected CONTINUATION on stream #{open_stream}, got #{type || "an unknown frame type"} on stream #{stream_id}")
        end
      elsif type == FrameType::Continuation
        connection_error(ErrorCode::ProtocolError, "CONTINUATION on stream #{stream_id} outside a header block")
      end
    end

    private def open_block(stream_id : UInt32, fragment_size : Int32, end_headers : Bool) : Nil
      @open_block_bytes = 0_i64
      @continuation_frames = 0
      add_block_bytes(fragment_size)
      @open_block_stream = end_headers ? nil : stream_id
    end

    private def add_block_bytes(count : Int32) : Nil
      @open_block_bytes += count
      if @open_block_bytes > @limits.max_header_block_bytes
        error = FrameLimitError.new("Header block of #{@open_block_bytes} bytes so far is over max_header_block_bytes " \
                                    "(#{@limits.max_header_block_bytes})", position, "max_header_block_bytes")
        @failure = error
        raise error
      end
    end

    private def parse(type : FrameType, flags : UInt8, stream_id : UInt32, payload : Bytes) : Frame
      case type
      in .data?          then parse_data(flags, stream_id, payload)
      in .headers?       then parse_headers(flags, stream_id, payload)
      in .priority?      then parse_priority(stream_id, payload)
      in .rst_stream?    then parse_rst_stream(stream_id, payload)
      in .settings?      then parse_settings(flags, stream_id, payload)
      in .push_promise?  then parse_push_promise(flags, stream_id, payload)
      in .ping?          then parse_ping(flags, stream_id, payload)
      in .goaway?        then parse_goaway(stream_id, payload)
      in .window_update? then parse_window_update(stream_id, payload)
      in .continuation?  then parse_continuation(flags, stream_id, payload)
      end
    end

    private def require_stream(type : FrameType, stream_id : UInt32) : Nil
      connection_error(ErrorCode::ProtocolError, "#{type} frame on stream 0") if stream_id == 0
    end

    private def require_connection(type : FrameType, stream_id : UInt32) : Nil
      connection_error(ErrorCode::ProtocolError, "#{type} frame on stream #{stream_id}, not 0") if stream_id != 0
    end

    # Splits off the pad length byte and the padding (RFC 9113, sections
    # 6.1, 6.2 and 6.6). *fixed* is the size of the fields between the pad
    # length and the content. Returns the content after those fields and the
    # padding length.
    private def unpad(type : FrameType, flags : UInt8, payload : Bytes, fixed : Int32) : {Bytes, UInt8?}
      unless flags & Flags::PADDED != 0
        if payload.size < fixed
          connection_error(ErrorCode::FrameSizeError, "#{type} frame of #{payload.size} bytes is too short")
        end
        return {payload, nil}
      end
      if payload.size < 1 + fixed
        connection_error(ErrorCode::FrameSizeError, "Padded #{type} frame of #{payload.size} bytes is too short")
      end
      padding = payload[0]
      if padding.to_i32 > payload.size - 1 - fixed
        connection_error(ErrorCode::ProtocolError,
          "#{type} frame padding of #{padding} bytes fills its #{payload.size}-byte payload")
      end
      {payload[1, payload.size - 1 - padding], padding}
    end

    private def parse_data(flags : UInt8, stream_id : UInt32, payload : Bytes) : Frame
      require_stream(FrameType::Data, stream_id)
      content, padding = unpad(FrameType::Data, flags, payload, 0)
      DataFrame.new(stream_id, data_payload_of(content), end_stream: flags & Flags::END_STREAM != 0, padding: padding)
    end

    private def parse_headers(flags : UInt8, stream_id : UInt32, payload : Bytes) : Frame
      require_stream(FrameType::Headers, stream_id)
      prioritized = flags & Flags::PRIORITY != 0
      content, padding = unpad(FrameType::Headers, flags, payload, prioritized ? 5 : 0)
      priority = nil
      if prioritized
        priority = read_priority(content)
        content = content[5, content.size - 5]
      end
      end_headers = flags & Flags::END_HEADERS != 0
      open_block(stream_id, content.size, end_headers)
      frame = HeadersFrame.new(stream_id, field_block_of(content), end_stream: flags & Flags::END_STREAM != 0,
        end_headers: end_headers, priority: priority, padding: padding)
      if priority && priority.stream_dependency == stream_id
        raise FrameError.new("HEADERS frame makes stream #{stream_id} depend on itself", position,
          ErrorCode::ProtocolError, false, stream_id, frame)
      end
      frame
    end

    private def read_priority(bytes : Bytes) : Priority
      word = IO::ByteFormat::BigEndian.decode(UInt32, bytes[0, 4])
      Priority.new(word & MAX_STREAM_ID, bytes[4], word & 0x8000_0000_u32 != 0)
    end

    private def parse_priority(stream_id : UInt32, payload : Bytes) : Frame
      require_stream(FrameType::Priority, stream_id)
      if payload.size != 5
        raise FrameError.new("PRIORITY frame of #{payload.size} bytes, not 5", position,
          ErrorCode::FrameSizeError, false, stream_id)
      end
      priority = read_priority(payload)
      if priority.stream_dependency == stream_id
        raise FrameError.new("PRIORITY frame makes stream #{stream_id} depend on itself", position,
          ErrorCode::ProtocolError, false, stream_id)
      end
      PriorityFrame.new(stream_id, priority)
    end

    private def parse_rst_stream(stream_id : UInt32, payload : Bytes) : Frame
      require_stream(FrameType::RstStream, stream_id)
      if payload.size != 4
        connection_error(ErrorCode::FrameSizeError, "RST_STREAM frame of #{payload.size} bytes, not 4")
      end
      RstStreamFrame.new(stream_id, IO::ByteFormat::BigEndian.decode(UInt32, payload))
    end

    private def parse_settings(flags : UInt8, stream_id : UInt32, payload : Bytes) : Frame
      require_connection(FrameType::Settings, stream_id)
      if flags & Flags::ACK != 0
        connection_error(ErrorCode::FrameSizeError, "SETTINGS acknowledgment with a #{payload.size}-byte payload") unless payload.empty?
        return SettingsFrame.new(ack: true)
      end
      if payload.size % 6 != 0
        connection_error(ErrorCode::FrameSizeError, "SETTINGS frame of #{payload.size} bytes, not a multiple of 6")
      end
      list_of_settings = [] of Setting
      (payload.size // 6).times do |index|
        entry = payload[index * 6, 6]
        id = SettingId.from_value?(IO::ByteFormat::BigEndian.decode(UInt16, entry[0, 2]))
        next unless id
        value = IO::ByteFormat::BigEndian.decode(UInt32, entry[2, 4])
        check_setting(id, value)
        list_of_settings << Setting.new(id, value)
      end
      SettingsFrame.new(list_of_settings)
    end

    private def check_setting(id : SettingId, value : UInt32) : Nil
      case id
      when .enable_push?, .enable_connect_protocol?, .no_rfc7540_priorities?
        connection_error(ErrorCode::ProtocolError, "SETTINGS #{id} of #{value}, not 0 or 1") if value > 1
      when .initial_window_size?
        if value > MAX_WINDOW_SIZE
          connection_error(ErrorCode::FlowControlError, "SETTINGS_INITIAL_WINDOW_SIZE of #{value} is over 2^31-1")
        end
      when .max_frame_size?
        unless DEFAULT_MAX_FRAME_SIZE <= value <= LARGEST_MAX_FRAME_SIZE
          connection_error(ErrorCode::ProtocolError, "SETTINGS_MAX_FRAME_SIZE of #{value} is outside " \
                                                     "#{DEFAULT_MAX_FRAME_SIZE} to #{LARGEST_MAX_FRAME_SIZE}")
        end
      else
        # HEADER_TABLE_SIZE, MAX_CONCURRENT_STREAMS and MAX_HEADER_LIST_SIZE
        # take any 32-bit value.
      end
    end

    private def parse_push_promise(flags : UInt8, stream_id : UInt32, payload : Bytes) : Frame
      require_stream(FrameType::PushPromise, stream_id)
      content, padding = unpad(FrameType::PushPromise, flags, payload, 4)
      promised = IO::ByteFormat::BigEndian.decode(UInt32, content[0, 4]) & MAX_STREAM_ID
      block = content[4, content.size - 4]
      end_headers = flags & Flags::END_HEADERS != 0
      open_block(stream_id, block.size, end_headers)
      PushPromiseFrame.new(stream_id, promised, block.dup, end_headers: end_headers, padding: padding)
    end

    private def parse_ping(flags : UInt8, stream_id : UInt32, payload : Bytes) : Frame
      require_connection(FrameType::Ping, stream_id)
      connection_error(ErrorCode::FrameSizeError, "PING frame of #{payload.size} bytes, not 8") if payload.size != 8
      PingFrame.new(IO::ByteFormat::BigEndian.decode(UInt64, payload), ack: flags & Flags::ACK != 0)
    end

    private def parse_goaway(stream_id : UInt32, payload : Bytes) : Frame
      require_connection(FrameType::Goaway, stream_id)
      connection_error(ErrorCode::FrameSizeError, "GOAWAY frame of #{payload.size} bytes, under 8") if payload.size < 8
      last_stream_id = IO::ByteFormat::BigEndian.decode(UInt32, payload[0, 4]) & MAX_STREAM_ID
      code = IO::ByteFormat::BigEndian.decode(UInt32, payload[4, 4])
      GoawayFrame.new(last_stream_id, code, payload[8, payload.size - 8].dup)
    end

    private def parse_window_update(stream_id : UInt32, payload : Bytes) : Frame
      if payload.size != 4
        connection_error(ErrorCode::FrameSizeError, "WINDOW_UPDATE frame of #{payload.size} bytes, not 4")
      end
      increment = IO::ByteFormat::BigEndian.decode(UInt32, payload) & MAX_STREAM_ID
      frame = WindowUpdateFrame.new(stream_id, increment)
      if increment == 0
        connection_error(ErrorCode::ProtocolError, "WINDOW_UPDATE with a zero increment on stream 0") if stream_id == 0
        raise FrameError.new("WINDOW_UPDATE with a zero increment on stream #{stream_id}", position,
          ErrorCode::ProtocolError, false, stream_id, frame)
      end
      frame
    end

    private def parse_continuation(flags : UInt8, stream_id : UInt32, payload : Bytes) : Frame
      @continuation_frames += 1
      if @continuation_frames > @limits.max_continuation_frames
        error = FrameLimitError.new("Header block has more than #{@limits.max_continuation_frames} CONTINUATION frames",
          position, "max_continuation_frames")
        @failure = error
        raise error
      end
      add_block_bytes(payload.size)
      end_headers = flags & Flags::END_HEADERS != 0
      @open_block_stream = nil if end_headers
      ContinuationFrame.new(stream_id, field_block_of(payload), end_headers: end_headers)
    end

    # Returns *bytes* itself when this parser lends DATA payloads and
    # *bytes* lie in the chunk `#feed_in_place` lends, otherwise a copy the
    # frame owns.
    private def data_payload_of(bytes : Bytes) : Bytes
      @lends_data_payloads && @is_lending_input ? bytes : bytes.dup
    end

    # Returns *bytes* itself when this parser lends field blocks, otherwise
    # a copy the frame owns.
    private def field_block_of(bytes : Bytes) : Bytes
      @lends_field_blocks ? bytes : bytes.dup
    end
  end
end
