module Mica::QUIC
  # The sending part of one stream (RFC 9000, section 3.1): the bytes the
  # application queued, which of them were sent once, acknowledged or
  # lost, the FIN, the peer's credit for the stream (MAX_STREAM_DATA), and
  # a reset. `StreamMultiplexer` owns one per stream this end can send on.
  #
  # Lost bytes are resent first, in new STREAM frames (RFC 9000, section
  # 13.3); nothing is resent once the stream is reset. Bytes stay buffered
  # until the peer acknowledges them.
  #
  # :nodoc:
  class StreamSendingPart
    getter state : StreamSendState = StreamSendState::Ready
    # The largest MAX_STREAM_DATA the peer has given: no byte at or past
    # this offset is sent (section 4.1).
    getter peer_max_stream_data : UInt64
    # One past the largest offset sent; the bytes below it consumed
    # flow-control credit.
    getter sent_once_end_offset : UInt64 = 0_u64
    # One past the last byte the application queued.
    getter queued_end_offset : UInt64 = 0_u64
    # True once the application has queued the end of the stream.
    getter? has_the_application_finished : Bool = false
    # The application error code of a reset, nil until one.
    getter reset_error_code : UInt64? = nil
    # The final size a RESET_STREAM carries: every byte sent once. It never
    # changes when the frame is sent again (section 13.3).
    getter reset_final_size : UInt64 = 0_u64
    # True when a RESET_STREAM waits to be sent (again).
    property? has_a_reset_waiting : Bool = false

    @storage = Bytes.empty
    # The stream offset of `@storage[0]`; bytes before it were acknowledged.
    @storage_start_offset = 0_u64
    @list_of_acknowledged_ranges = ByteRangeSet.new
    @list_of_ranges_to_resend = ByteRangeSet.new
    @has_the_fin_been_sent = false
    @has_the_fin_been_acknowledged = false
    # The credit at which a STREAM_DATA_BLOCKED was last queued, so one goes
    # out per limit (section 4.1).
    @stream_data_blocked_queued_at : UInt64? = nil
    @has_a_stream_data_blocked_waiting = false

    def initialize(@peer_max_stream_data : UInt64)
    end

    # Appends *stream_data* to the stream, and ends it when *ends_the_stream*.
    # Raises `ArgumentError` once the stream was ended or reset.
    def queue(stream_data : Bytes, ends_the_stream : Bool) : Nil
      raise ArgumentError.new("the stream was reset") unless @state.sends_stream_frames?
      raise ArgumentError.new("the stream was already ended") if @has_the_application_finished
      if @queued_end_offset + stream_data.size > MAXIMUM_VARIABLE_LENGTH_INTEGER
        raise ArgumentError.new("a stream holds at most 2^62 - 1 bytes")
      end
      append_to_storage(stream_data) unless stream_data.empty?
      @has_the_application_finished = ends_the_stream
    end

    # Returns true when a STREAM frame could go out now: data to resend, a
    # FIN to send, or new data within the stream credit and the
    # *connection_credit* (the bytes MAX_DATA still allows).
    def has_stream_data_to_send?(connection_credit : UInt64) : Bool
      return false unless @state.sends_stream_frames?
      return true unless @list_of_ranges_to_resend.empty?
      return true if has_a_fin_to_send?
      new_data_bytesize_allowed(connection_credit) > 0
    end

    # Returns true when lost bytes wait to be resent.
    def has_data_to_resend? : Bool
      @state.sends_stream_frames? && !@list_of_ranges_to_resend.empty?
    end

    # Returns true when new bytes wait and the stream credit stops them.
    def blocked_by_stream_credit? : Bool
      @state.sends_stream_frames? && @queued_end_offset > @sent_once_end_offset &&
        @sent_once_end_offset >= @peer_max_stream_data
    end

    # Returns true when new bytes wait and only the connection's credit
    # stops them.
    def has_new_data_within_stream_credit? : Bool
      @state.sends_stream_frames? && @queued_end_offset > @sent_once_end_offset &&
        @sent_once_end_offset < @peer_max_stream_data
    end

    # Returns the next STREAM frame for *stream_id* that fits in *room*
    # bytes: lost bytes first, then new bytes within the stream credit and
    # *connection_credit*, then a FIN on its own. With
    # *may_omit_the_length_field*, a frame too long for the room fills it
    # to the byte without a Length field (it must be the packet's last
    # frame); otherwise it fills the room as far as a Length field allows.
    # Returns nil when nothing fits or nothing waits.
    def take_stream_frame(stream_id : UInt64, room : Int32, connection_credit : UInt64,
                          may_omit_the_length_field : Bool) : StreamFrame?
      return nil unless @state.sends_stream_frames?
      if range = @list_of_ranges_to_resend.first?
        range_start, range_end = range
        frame = build_stream_frame(stream_id, range_start, range_end - range_start, room, may_omit_the_length_field)
        return nil unless frame
        @list_of_ranges_to_resend.subtract(range_start, range_start + frame.stream_data.size)
        record_frame_sent(frame)
        return frame
      end
      new_bytesize = new_data_bytesize_allowed(connection_credit)
      if new_bytesize > 0 || has_a_fin_to_send?
        frame = build_stream_frame(stream_id, @sent_once_end_offset, new_bytesize, room, may_omit_the_length_field)
        return nil unless frame
        @sent_once_end_offset += frame.stream_data.size
        record_frame_sent(frame)
        return frame
      end
      nil
    end

    # Returns a STREAM_DATA_BLOCKED frame when the stream credit blocks new
    # data and none was queued at this limit yet.
    def take_stream_data_blocked_frame(stream_id : UInt64) : StreamDataBlockedFrame?
      return nil unless blocked_by_stream_credit?
      return nil if @stream_data_blocked_queued_at == @peer_max_stream_data
      @stream_data_blocked_queued_at = @peer_max_stream_data
      @state = StreamSendState::Send if @state.ready?
      StreamDataBlockedFrame.new(stream_id, @peer_max_stream_data)
    end

    # Returns true when a STREAM_DATA_BLOCKED frame would go out.
    def has_a_stream_data_blocked_to_send? : Bool
      blocked_by_stream_credit? && @stream_data_blocked_queued_at != @peer_max_stream_data
    end

    # A STREAM_DATA_BLOCKED frame for *limit* was lost: another goes out
    # only while the stream is still blocked at that limit (section 13.3).
    def on_stream_data_blocked_lost(limit : UInt64) : Nil
      @stream_data_blocked_queued_at = nil if limit == @peer_max_stream_data && blocked_by_stream_credit?
    end

    # Raises the stream credit to *maximum_stream_data*; a smaller value is
    # ignored (section 4.1).
    def raise_peer_max_stream_data(maximum_stream_data : UInt64) : Nil
      @peer_max_stream_data = maximum_stream_data if maximum_stream_data > @peer_max_stream_data
    end

    # The peer acknowledged the bytes at *offset* (and the FIN, when
    # *carried_the_fin*). Returns true when this moved the stream to Data
    # Recvd.
    def on_stream_range_acknowledged(offset : UInt64, length : Int32, carried_the_fin : Bool) : Bool
      return false unless @state.send? || @state.data_sent?
      end_offset = offset + length
      @list_of_acknowledged_ranges.add(offset, end_offset)
      @list_of_ranges_to_resend.subtract(offset, end_offset)
      @has_the_fin_been_acknowledged = true if carried_the_fin
      release_acknowledged_prefix
      return false unless @has_the_fin_been_acknowledged
      return false unless @list_of_acknowledged_ranges.contiguous_prefix_end >= @queued_end_offset
      @state = StreamSendState::DataReceived
      @storage = Bytes.empty
      true
    end

    # The bytes at *offset* (and the FIN, when *carried_the_fin*) were lost:
    # whatever the peer has not acknowledged goes out again, unless the
    # stream was reset (section 13.3).
    def on_stream_range_lost(offset : UInt64, length : Int32, carried_the_fin : Bool) : Nil
      return unless @state.send? || @state.data_sent?
      end_offset = offset + length
      @list_of_ranges_to_resend.add(offset, end_offset)
      @list_of_acknowledged_ranges.list_of_ranges.each do |(acknowledged_start, acknowledged_end)|
        @list_of_ranges_to_resend.subtract(acknowledged_start, acknowledged_end)
      end
      @has_the_fin_been_sent = false if carried_the_fin && !@has_the_fin_been_acknowledged
    end

    # Resets the sending part with *error_code*: Reset Sent from Ready, Send
    # or Data Sent, and a RESET_STREAM waits. Returns false in any other
    # state (already reset, or every byte acknowledged).
    def reset(error_code : UInt64) : Bool
      return false unless @state.sends_stream_frames?
      @state = StreamSendState::ResetSent
      @reset_error_code = error_code
      @reset_final_size = @sent_once_end_offset
      @has_a_reset_waiting = true
      @storage = Bytes.empty
      @list_of_ranges_to_resend.clear
      true
    end

    # Returns the RESET_STREAM frame, the same every time it is sent.
    def reset_stream_frame(stream_id : UInt64) : ResetStreamFrame
      ResetStreamFrame.new(stream_id, @reset_error_code || 0_u64, @reset_final_size)
    end

    # The peer acknowledged the RESET_STREAM: Reset Recvd.
    def on_reset_acknowledged : Nil
      return unless @state.reset_sent?
      @state = StreamSendState::ResetReceived
      @has_a_reset_waiting = false
    end

    # The RESET_STREAM was lost: it goes out again until acknowledged.
    def on_reset_lost : Nil
      @has_a_reset_waiting = true if @state.reset_sent?
    end

    private def has_a_fin_to_send? : Bool
      @has_the_application_finished && !@has_the_fin_been_sent && @sent_once_end_offset == @queued_end_offset &&
        @list_of_ranges_to_resend.empty?
    end

    private def new_data_bytesize_allowed(connection_credit : UInt64) : UInt64
      return 0_u64 if @sent_once_end_offset >= @queued_end_offset || @sent_once_end_offset >= @peer_max_stream_data
      allowed_end = {@queued_end_offset, @peer_max_stream_data}.min
      {allowed_end - @sent_once_end_offset, connection_credit}.min
    end

    # Builds a frame of at most *available_bytesize* bytes from *offset*
    # that fits in *room*; the FIN goes on the frame that reaches the end
    # of a finished stream. A frame whose bytes fill the room exactly
    # without a Length field omits it when *may_omit_the_length_field*
    # (it is then the packet's last frame); otherwise the frame carries a
    # Length field and the most bytes that fit with it. Returns nil when no
    # byte (or, for a bare FIN, no frame) fits.
    private def build_stream_frame(stream_id : UInt64, offset : UInt64, available_bytesize : UInt64, room : Int32,
                                   may_omit_the_length_field : Bool) : StreamFrame?
      header_bytesize = 1 + VariableLengthInteger.bytesize_of(stream_id) +
                        (offset > 0 ? VariableLengthInteger.bytesize_of(offset) : 0)
      return nil if room <= header_bytesize
      room_after_header = (room - header_bytesize).to_u64
      has_length_field = true
      data_bytesize = 0_u64
      if available_bytesize == 0
        # A bare FIN: a Length field of 0 (1 byte).
        return nil if room_after_header < 1
      elsif may_omit_the_length_field && available_bytesize >= room_after_header
        has_length_field = false
        data_bytesize = room_after_header
      else
        data_bytesize = largest_bytesize_with_a_length_field(available_bytesize, room_after_header)
        return nil if data_bytesize < 1
      end
      end_offset = offset + data_bytesize
      ends_the_stream = @has_the_application_finished && end_offset == @queued_end_offset && !@has_the_fin_been_sent
      stream_data = @storage[(offset - @storage_start_offset).to_i32, data_bytesize.to_i32]
      StreamFrame.new(stream_id, offset, stream_data, ends_the_stream: ends_the_stream,
        has_offset_field: offset != 0, has_length_field: has_length_field)
    end

    # Returns the most bytes, at most *available_bytesize*, that fit in
    # *room* bytes together with their Length field; 0 when none do.
    private def largest_bytesize_with_a_length_field(available_bytesize : UInt64, room : UInt64) : UInt64
      return 0_u64 if room < 2
      data_bytesize = {available_bytesize, room - 1}.min
      while data_bytesize > 0 && VariableLengthInteger.bytesize_of(data_bytesize) + data_bytesize > room
        data_bytesize -= 1
      end
      data_bytesize
    end

    private def record_frame_sent(frame : StreamFrame) : Nil
      @state = StreamSendState::Send if @state.ready?
      @has_the_fin_been_sent = true if frame.ends_the_stream?
      if @has_the_fin_been_sent && @sent_once_end_offset == @queued_end_offset && @state.send?
        @state = StreamSendState::DataSent
      end
    end

    private def append_to_storage(stream_data : Bytes) : Nil
      used_bytesize = (@queued_end_offset - @storage_start_offset).to_i32
      if used_bytesize + stream_data.size > @storage.size
        new_capacity = {@storage.size * 2, used_bytesize + stream_data.size, 4_096}.max
        new_storage = Bytes.new(new_capacity)
        new_storage.copy_from(@storage[0, used_bytesize]) if used_bytesize > 0
        @storage = new_storage
      end
      @storage[used_bytesize, stream_data.size].copy_from(stream_data)
      @queued_end_offset += stream_data.size
    end

    # Drops the acknowledged bytes at the front of the storage once they
    # are half of it, so a long stream holds only what is unacknowledged.
    private def release_acknowledged_prefix : Nil
      acknowledged_end = {@list_of_acknowledged_ranges.contiguous_prefix_end, @sent_once_end_offset}.min
      releasable_bytesize = (acknowledged_end - @storage_start_offset).to_i32
      return if releasable_bytesize <= 0 || releasable_bytesize < @storage.size // 2
      used_bytesize = (@queued_end_offset - @storage_start_offset).to_i32
      remaining_bytesize = used_bytesize - releasable_bytesize
      @storage.move_from(@storage[releasable_bytesize, remaining_bytesize]) if remaining_bytesize > 0
      @storage_start_offset = acknowledged_end
    end
  end
end
