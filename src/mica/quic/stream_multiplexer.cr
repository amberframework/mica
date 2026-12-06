module Mica::QUIC
  # The streams of one connection and the flow control around them (RFC
  # 9000, sections 2 to 4), sans-IO. `ServerConnection` hands it the
  # stream and flow-control frames it receives in 1-RTT packets, asks it
  # for frames to fill packets with, and tells it which of those frames
  # were acknowledged or lost.
  #
  # Receiving:
  #
  # - a frame for a client-initiated stream opens it and every
  #   lower-numbered stream of its type (section 3.2), each with a
  #   `StreamOpened` event; past the stream limit this end advertised it is
  #   STREAM_LIMIT_ERROR (section 4.6);
  # - a frame for a server-initiated stream not yet opened, a STREAM,
  #   RESET_STREAM or STREAM_DATA_BLOCKED for a stream this end only sends
  #   on, and a STOP_SENDING or MAX_STREAM_DATA for a stream it only
  #   receives on are STREAM_STATE_ERROR (sections 19.4 to 19.13);
  # - frames for a stream already closed and forgotten are ignored;
  # - bytes past the stream's or the connection's limit are
  #   FLOW_CONTROL_ERROR (section 4.1), and a change to a known final size
  #   is FINAL_SIZE_ERROR (section 4.5);
  # - STOP_SENDING is answered with RESET_STREAM carrying its error code
  #   (section 3.5).
  #
  # Sending, in each packet: RESET_STREAM, STOP_SENDING, MAX_STREAM_DATA,
  # STREAM_DATA_BLOCKED, MAX_DATA, MAX_STREAMS, DATA_BLOCKED and
  # STREAMS_BLOCKED as they fall due, then STREAM frames, lost bytes
  # first (section 13.3), then new bytes round-robin across the streams
  # that have them, within the peer's stream and connection credit.
  # MAX_DATA and MAX_STREAM_DATA go out once the application has consumed
  # more than half a window (section 4.2), MAX_STREAMS once half the
  # initial stream limit has closed (section 4.6).
  #
  # :nodoc:
  class StreamMultiplexer
    # The connection's limit this end advertised (initial_max_data, then
    # MAX_DATA): the peer may send no more bytes than this in total.
    getter max_data : UInt64
    # The sum of the highest offsets received on every stream, which the
    # connection's limit counts (section 4.1).
    getter bytes_received_against_max_data : UInt64 = 0_u64
    # The largest MAX_DATA the peer has given.
    getter peer_max_data : UInt64 = 0_u64
    # New bytes sent on every stream, which the peer's MAX_DATA counts.
    getter bytes_sent_against_peer_max_data : UInt64 = 0_u64

    # Counts for the streams the client opens, of one type.
    private class ClientStreamCount
      # The stream limit this end advertised (initial_max_streams, then
      # MAX_STREAMS).
      property advertised_max_streams : UInt64
      property opened_count : UInt64 = 0_u64
      property closed_count : UInt64 = 0_u64
      property? has_a_max_streams_waiting : Bool = false

      def initialize(@advertised_max_streams : UInt64)
      end
    end

    # Counts for the streams this end opens, of one type.
    private class ServerStreamCount
      property opened_count : UInt64 = 0_u64
      # The peer's limit (its initial_max_streams, then MAX_STREAMS).
      property peer_max_streams : UInt64 = 0_u64
      # True when the application asked for a stream the limit refused.
      property? was_an_open_refused : Bool = false
      property streams_blocked_queued_at : UInt64? = nil
    end

    @list_of_streams_by_id = {} of UInt64 => Stream
    # Streams that may have STREAM frames to send, in round-robin order.
    @list_of_stream_ids_in_send_order = Deque(UInt64).new
    # Streams that may have RESET_STREAM, STOP_SENDING, MAX_STREAM_DATA or
    # STREAM_DATA_BLOCKED to send.
    @list_of_stream_ids_with_control_frames = Set(UInt64).new
    @consumed_against_max_data = 0_u64
    @has_a_max_data_waiting = false
    @data_blocked_queued_at : UInt64? = nil
    @peer_transport_parameters : TransportParameters? = nil

    def initialize(@limits : ConnectionLimits, @list_of_events : Array(Event))
      @max_data = @limits.initial_max_data
      @client_bidirectional_count = ClientStreamCount.new(@limits.initial_max_streams_bidi)
      @client_unidirectional_count = ClientStreamCount.new(@limits.initial_max_streams_uni)
      @server_bidirectional_count = ServerStreamCount.new
      @server_unidirectional_count = ServerStreamCount.new
    end

    # Takes the credit the client's transport parameters give this end:
    # initial_max_data, initial_max_streams_bidi and _uni, and the
    # initial_max_stream_data values new streams start with (section 18.2).
    def accept_peer_transport_parameters(parameters : TransportParameters) : Nil
      @peer_transport_parameters = parameters
      @peer_max_data = parameters.initial_max_data
      @server_bidirectional_count.peer_max_streams = parameters.initial_max_streams_bidi
      @server_unidirectional_count.peer_max_streams = parameters.initial_max_streams_uni
    end

    # Returns the stream *stream_id*, nil when it was never opened or was
    # closed and forgotten.
    def stream(stream_id : UInt64) : Stream?
      @list_of_streams_by_id[stream_id]?
    end

    # Returns the number of streams open (not yet closed and forgotten).
    def open_stream_count : Int32
      @list_of_streams_by_id.size
    end

    # --- application interface ---

    # Opens the next server-initiated stream (bidirectional when
    # *can_carry_data_both_ways*) and returns its ID, or nil when the
    # peer's stream limit allows none; a STREAMS_BLOCKED then goes out
    # (section 4.6).
    def open_stream(can_carry_data_both_ways : Bool) : UInt64?
      count = can_carry_data_both_ways ? @server_bidirectional_count : @server_unidirectional_count
      stream_type = can_carry_data_both_ways ? StreamType::ServerInitiatedBidirectional : StreamType::ServerInitiatedUnidirectional
      if count.opened_count >= count.peer_max_streams
        count.was_an_open_refused = true
        return nil
      end
      stream_id = stream_type.stream_id_at(count.opened_count)
      count.opened_count += 1
      @list_of_streams_by_id[stream_id] = build_stream(stream_id)
      stream_id
    end

    # Queues *stream_data* on *stream_id*, ending the stream when
    # *ends_the_stream*. Returns false when the stream was reset or closed
    # (the bytes are dropped). Raises `ArgumentError` for a stream this end
    # cannot send on or that was never opened, and for data after the end.
    def queue_stream_data(stream_id : UInt64, stream_data : Bytes, ends_the_stream : Bool) : Bool
      sending_part = sending_part_for_application(stream_id)
      return false unless sending_part
      return false unless sending_part.state.sends_stream_frames?
      sending_part.queue(stream_data, ends_the_stream)
      schedule_stream_frames(stream_id)
      true
    end

    # Records that the application consumed *bytesize* more bytes of
    # *stream_id*; the credit returns to the peer through MAX_STREAM_DATA
    # and MAX_DATA once more than half a window is consumed.
    def mark_stream_data_consumed(stream_id : UInt64, bytesize : UInt64) : Nil
      receiving_part = receiving_part_for_application(stream_id)
      return unless receiving_part
      newly_consumed = receiving_part.mark_consumed(bytesize)
      record_bytes_consumed(newly_consumed)
      @list_of_stream_ids_with_control_frames << stream_id if receiving_part.has_a_max_stream_data_waiting?
    end

    # Resets the sending part of *stream_id* with *error_code*. Returns
    # false when it was already reset or every byte was acknowledged.
    def reset_stream(stream_id : UInt64, error_code : UInt64) : Bool
      sending_part = sending_part_for_application(stream_id)
      return false unless sending_part
      return false unless sending_part.reset(error_code)
      @list_of_stream_ids_with_control_frames << stream_id
      true
    end

    # Asks the peer to stop sending on *stream_id* with *error_code*; bytes
    # that still arrive are discarded and their credit returned. Returns
    # false when the receiving part no longer takes data.
    def stop_sending(stream_id : UInt64, error_code : UInt64) : Bool
      receiving_part = receiving_part_for_application(stream_id)
      return false unless receiving_part
      return false unless receiving_part.request_stop_sending(error_code)
      @list_of_stream_ids_with_control_frames << stream_id
      true
    end

    # --- receiving ---

    # Returns true for the frames this class processes.
    def self.processes?(frame : Frame) : Bool
      frame.is_a?(StreamFrame) || frame.is_a?(ResetStreamFrame) || frame.is_a?(StopSendingFrame) ||
        frame.is_a?(MaxDataFrame) || frame.is_a?(MaxStreamDataFrame) || frame.is_a?(MaxStreamsFrame) ||
        frame.is_a?(DataBlockedFrame) || frame.is_a?(StreamDataBlockedFrame) || frame.is_a?(StreamsBlockedFrame)
    end

    # Processes one stream or flow-control frame from a 1-RTT packet.
    # Raises `TransportError` for every rule the frame breaks.
    def receive_frame(frame : Frame) : Nil
      if frame.is_a?(StreamFrame)
        receive_stream_frame(frame)
      elsif frame.is_a?(ResetStreamFrame)
        receive_reset_stream_frame(frame)
      elsif frame.is_a?(StopSendingFrame)
        receive_stop_sending_frame(frame)
      elsif frame.is_a?(MaxDataFrame)
        # Section 4.1: a MAX_DATA that does not raise the limit is ignored.
        @peer_max_data = frame.maximum_data if frame.maximum_data > @peer_max_data
      elsif frame.is_a?(MaxStreamDataFrame)
        stream = stream_for_received_frame(frame.stream_id, frame.frame_type, needs_a_receiving_part: false)
        if stream && (sending_part = stream.sending_part)
          sending_part.raise_peer_max_stream_data(frame.maximum_stream_data)
          schedule_stream_frames(stream.stream_id)
        end
      elsif frame.is_a?(MaxStreamsFrame)
        receive_max_streams_frame(frame)
      elsif frame.is_a?(StreamDataBlockedFrame)
        stream_for_received_frame(frame.stream_id, frame.frame_type, needs_a_receiving_part: true)
      end
      # DATA_BLOCKED and STREAMS_BLOCKED only inform: credit is raised as
      # the application consumes and as streams close, never on request
      # (sections 4.2 and 4.6).
    end

    private def receive_stream_frame(frame : StreamFrame) : Nil
      stream = stream_for_received_frame(frame.stream_id, frame.frame_type, needs_a_receiving_part: true)
      return unless stream
      receiving_part = stream.receiving_part
      return unless receiving_part
      growth = receiving_part.receive_stream_data(frame.offset, frame.stream_data, frame.ends_the_stream?,
        frame.frame_type) do |delivered_from, delivered_bytes, ends_the_stream|
        unless receiving_part.discards_incoming_data?
          @list_of_events << StreamDataReceived.new(stream.stream_id, delivered_from, delivered_bytes,
            ends_the_stream: ends_the_stream)
        end
      end
      record_bytes_received(growth, frame.frame_type)
      if receiving_part.discards_incoming_data?
        # Section 3.5: data after STOP_SENDING still counts toward flow
        # control; it is discarded, and its credit returned.
        newly_consumed = receiving_part.mark_consumed(receiving_part.delivered_offset - receiving_part.consumed_offset)
        record_bytes_consumed(newly_consumed)
        @list_of_stream_ids_with_control_frames << stream.stream_id if receiving_part.has_a_max_stream_data_waiting?
      end
      forget_stream_if_closed(stream)
    end

    private def receive_reset_stream_frame(frame : ResetStreamFrame) : Nil
      stream = stream_for_received_frame(frame.stream_id, frame.frame_type, needs_a_receiving_part: true)
      return unless stream
      receiving_part = stream.receiving_part
      return unless receiving_part
      growth = receiving_part.receive_reset(frame.final_size, frame.frame_type)
      return unless growth
      record_bytes_received(growth, frame.frame_type)
      # Section 4.5: the final size counts in full toward the connection's
      # limit, and the bytes the application will now never read return
      # their credit.
      record_bytes_consumed(receiving_part.release_unconsumed_bytes)
      @list_of_events << StreamReset.new(stream.stream_id, frame.application_protocol_error_code, frame.final_size)
      forget_stream_if_closed(stream)
    end

    private def receive_stop_sending_frame(frame : StopSendingFrame) : Nil
      stream = stream_for_received_frame(frame.stream_id, frame.frame_type, needs_a_receiving_part: false)
      return unless stream
      sending_part = stream.sending_part
      return unless sending_part
      @list_of_events << StopSendingReceived.new(stream.stream_id, frame.application_protocol_error_code)
      # Section 3.5: in Ready or Send a RESET_STREAM MUST follow; in Data
      # Sent one goes too, with STOP_SENDING's error code.
      @list_of_stream_ids_with_control_frames << stream.stream_id if sending_part.reset(frame.application_protocol_error_code)
    end

    private def receive_max_streams_frame(frame : MaxStreamsFrame) : Nil
      count = frame.for_bidirectional_streams? ? @server_bidirectional_count : @server_unidirectional_count
      # Section 19.11: a MAX_STREAMS that does not raise the limit is ignored.
      return unless frame.maximum_streams > count.peer_max_streams
      count.peer_max_streams = frame.maximum_streams
      count.was_an_open_refused = false
    end

    # Returns the stream a received frame names, opening client-initiated
    # streams up to it; nil for a stream closed and forgotten. Raises
    # `TransportError` for a direction the frame cannot apply to, a
    # server-initiated stream not yet opened, or a client-initiated stream
    # past the advertised limit.
    private def stream_for_received_frame(stream_id : UInt64, frame_type : UInt64, *,
                                          needs_a_receiving_part : Bool) : Stream?
      stream_type = StreamType.of(stream_id)
      if needs_a_receiving_part && stream_type.server_initiated_unidirectional?
        raise TransportError.new("frame type 0x#{frame_type.to_s(16)} for stream #{stream_id}, which this end only sends on",
          TransportErrorCode::StreamStateError, frame_type)
      end
      if !needs_a_receiving_part && stream_type.client_initiated_unidirectional?
        raise TransportError.new("frame type 0x#{frame_type.to_s(16)} for stream #{stream_id}, which this end only receives on",
          TransportErrorCode::StreamStateError, frame_type)
      end
      stream_index = StreamType.index_of(stream_id)
      if stream_type.was_initiated_by_the_client?
        count = client_stream_count_for(stream_type)
        if stream_index >= count.advertised_max_streams
          raise TransportError.new("stream #{stream_id} is past the limit of #{count.advertised_max_streams} streams",
            TransportErrorCode::StreamLimitError, frame_type)
        end
        open_client_streams_through(stream_type, stream_index) if stream_index >= count.opened_count
      else
        count = server_stream_count_for(stream_type)
        if stream_index >= count.opened_count
          raise TransportError.new("frame type 0x#{frame_type.to_s(16)} for stream #{stream_id}, which this end has not opened",
            TransportErrorCode::StreamStateError, frame_type)
        end
      end
      @list_of_streams_by_id[stream_id]?
    end

    # Section 3.2: before a stream is created, every lower-numbered stream
    # of its type is.
    private def open_client_streams_through(stream_type : StreamType, stream_index : UInt64) : Nil
      count = client_stream_count_for(stream_type)
      while count.opened_count <= stream_index
        stream_id = stream_type.stream_id_at(count.opened_count)
        count.opened_count += 1
        @list_of_streams_by_id[stream_id] = build_stream(stream_id)
        @list_of_events << StreamOpened.new(stream_id)
      end
    end

    private def build_stream(stream_id : UInt64) : Stream
      stream_type = StreamType.of(stream_id)
      parameters = @peer_transport_parameters
      sending_part = nil
      unless stream_type.client_initiated_unidirectional?
        # The peer's initial_max_stream_data_bidi_local covers the streams
        # it opens, _bidi_remote the ones this end opens (section 18.2).
        peer_max_stream_data = if parameters.nil?
                                 0_u64
                               elsif stream_type.client_initiated_bidirectional?
                                 parameters.initial_max_stream_data_bidi_local
                               elsif stream_type.server_initiated_bidirectional?
                                 parameters.initial_max_stream_data_bidi_remote
                               else
                                 parameters.initial_max_stream_data_uni
                               end
        sending_part = StreamSendingPart.new(peer_max_stream_data)
      end
      receiving_part = nil
      unless stream_type.server_initiated_unidirectional?
        receiving_part = StreamReceivingPart.new(@limits.initial_max_stream_data, @limits.max_stream_reassembly_gaps)
      end
      Stream.new(stream_id, sending_part, receiving_part)
    end

    private def client_stream_count_for(stream_type : StreamType) : ClientStreamCount
      stream_type.can_carry_data_both_ways? ? @client_bidirectional_count : @client_unidirectional_count
    end

    private def server_stream_count_for(stream_type : StreamType) : ServerStreamCount
      stream_type.can_carry_data_both_ways? ? @server_bidirectional_count : @server_unidirectional_count
    end

    private def record_bytes_received(growth : UInt64, frame_type : UInt64) : Nil
      @bytes_received_against_max_data += growth
      return if @bytes_received_against_max_data <= @max_data
      raise TransportError.new("the connection received #{@bytes_received_against_max_data} bytes, past MAX_DATA #{@max_data}",
        TransportErrorCode::FlowControlError, frame_type)
    end

    # Section 4.2: once the application has consumed more than half the
    # connection window, the limit moves to consumed + window.
    private def record_bytes_consumed(bytesize : UInt64) : Nil
      return if bytesize == 0
      @consumed_against_max_data += bytesize
      window_bytesize = @limits.initial_max_data
      return unless @max_data - @consumed_against_max_data < window_bytesize // 2
      @max_data = @consumed_against_max_data + window_bytesize
      @has_a_max_data_waiting = true
    end

    # Forgets a stream once both its parts are terminal (section 3.3); a
    # closed client stream raises the client's stream limit (section 4.6).
    private def forget_stream_if_closed(stream : Stream) : Nil
      return unless stream.closed?
      @list_of_streams_by_id.delete(stream.stream_id)
      @list_of_stream_ids_with_control_frames.delete(stream.stream_id)
      stream_type = stream.stream_type
      return unless stream_type.was_initiated_by_the_client?
      count = client_stream_count_for(stream_type)
      count.closed_count += 1
      initial_limit = stream_type.can_carry_data_both_ways? ? @limits.initial_max_streams_bidi : @limits.initial_max_streams_uni
      target_limit = {count.closed_count + initial_limit, MAXIMUM_STREAM_COUNT}.min
      raise_step = {initial_limit // 2, 1_u64}.max
      return if target_limit < count.advertised_max_streams + raise_step
      count.advertised_max_streams = target_limit
      count.has_a_max_streams_waiting = true
    end

    private def sending_part_for_application(stream_id : UInt64) : StreamSendingPart?
      stream_type = StreamType.of(stream_id)
      if stream_type.client_initiated_unidirectional?
        raise ArgumentError.new("stream #{stream_id} is the client's unidirectional stream; this end cannot send on it")
      end
      verify_the_application_knows_the_stream(stream_id)
      @list_of_streams_by_id[stream_id]?.try(&.sending_part)
    end

    private def receiving_part_for_application(stream_id : UInt64) : StreamReceivingPart?
      stream_type = StreamType.of(stream_id)
      if stream_type.server_initiated_unidirectional?
        raise ArgumentError.new("stream #{stream_id} is this end's unidirectional stream; it receives nothing")
      end
      verify_the_application_knows_the_stream(stream_id)
      @list_of_streams_by_id[stream_id]?.try(&.receiving_part)
    end

    private def verify_the_application_knows_the_stream(stream_id : UInt64) : Nil
      stream_type = StreamType.of(stream_id)
      opened_count = if stream_type.was_initiated_by_the_client?
                       client_stream_count_for(stream_type).opened_count
                     else
                       server_stream_count_for(stream_type).opened_count
                     end
      return if StreamType.index_of(stream_id) < opened_count
      raise ArgumentError.new("stream #{stream_id} was never opened")
    end

    # --- sending ---

    # Returns true when a frame this class makes could go out now.
    def has_frames_to_send? : Bool
      return true if @has_a_max_data_waiting || has_a_data_blocked_to_send?
      return true if @client_bidirectional_count.has_a_max_streams_waiting? || @client_unidirectional_count.has_a_max_streams_waiting?
      return true if has_a_streams_blocked_to_send?(@server_bidirectional_count) ||
                     has_a_streams_blocked_to_send?(@server_unidirectional_count)
      return true if @list_of_stream_ids_with_control_frames.any? { |stream_id| has_control_frames_waiting?(stream_id) }
      connection_credit = remaining_connection_credit
      @list_of_stream_ids_in_send_order.any? do |stream_id|
        sending_part = @list_of_streams_by_id[stream_id]?.try(&.sending_part)
        sending_part ? sending_part.has_stream_data_to_send?(connection_credit) : false
      end
    end

    # Appends the frames due to *list_of_frames*, using at most *room*
    # bytes, and returns the bytes used. With *may_omit_the_length_field*,
    # a STREAM frame that fills the rest of the room omits its Length field
    # (it is then the packet's last frame).
    def append_frames_to_send(list_of_frames : Array(Frame), room : Int32, may_omit_the_length_field : Bool) : Int32
      used_bytesize = append_control_frames(list_of_frames, room)
      used_bytesize + append_stream_frames(list_of_frames, room - used_bytesize, may_omit_the_length_field)
    end

    private def append_control_frames(list_of_frames : Array(Frame), room : Int32) : Int32
      used_bytesize = 0
      append = ->(frame : Frame) do
        fits = frame.bytesize <= room - used_bytesize
        if fits
          list_of_frames << frame
          used_bytesize += frame.bytesize
        end
        fits
      end
      @list_of_stream_ids_with_control_frames.to_a.each do |stream_id|
        stream = @list_of_streams_by_id[stream_id]?
        unless stream
          @list_of_stream_ids_with_control_frames.delete(stream_id)
          next
        end
        sending_part = stream.sending_part
        receiving_part = stream.receiving_part
        if sending_part && sending_part.has_a_reset_waiting?
          sending_part.has_a_reset_waiting = false if append.call(sending_part.reset_stream_frame(stream_id))
        end
        if receiving_part && receiving_part.has_a_stop_sending_waiting?
          stop_sending_frame = StopSendingFrame.new(stream_id, receiving_part.stop_sending_error_code || 0_u64)
          receiving_part.has_a_stop_sending_waiting = false if append.call(stop_sending_frame)
        end
        if receiving_part && receiving_part.has_a_max_stream_data_waiting?
          max_stream_data_frame = MaxStreamDataFrame.new(stream_id, receiving_part.max_stream_data)
          receiving_part.has_a_max_stream_data_waiting = false if append.call(max_stream_data_frame)
        end
        if sending_part && sending_part.has_a_stream_data_blocked_to_send?
          blocked_frame = StreamDataBlockedFrame.new(stream_id, sending_part.peer_max_stream_data)
          sending_part.take_stream_data_blocked_frame(stream_id) if append.call(blocked_frame)
        end
        @list_of_stream_ids_with_control_frames.delete(stream_id) unless has_control_frames_waiting?(stream_id)
      end
      if @has_a_max_data_waiting
        @has_a_max_data_waiting = false if append.call(MaxDataFrame.new(@max_data))
      end
      {@client_bidirectional_count, @client_unidirectional_count}.each_with_index do |count, index|
        next unless count.has_a_max_streams_waiting?
        count.has_a_max_streams_waiting = false if append.call(MaxStreamsFrame.new(index == 0, count.advertised_max_streams))
      end
      if has_a_data_blocked_to_send?
        @data_blocked_queued_at = @peer_max_data if append.call(DataBlockedFrame.new(@peer_max_data))
      end
      {@server_bidirectional_count, @server_unidirectional_count}.each_with_index do |count, index|
        next unless has_a_streams_blocked_to_send?(count)
        if append.call(StreamsBlockedFrame.new(index == 0, count.peer_max_streams))
          count.streams_blocked_queued_at = count.peer_max_streams
        end
      end
      used_bytesize
    end

    # Lost bytes first, in stream order, then new bytes: one frame per
    # stream per turn, each stream going to the back of the line after its
    # turn, so streams with data share the packets.
    private def append_stream_frames(list_of_frames : Array(Frame), room : Int32, may_omit_the_length_field : Bool) : Int32
      used_bytesize = 0
      @list_of_stream_ids_in_send_order.each do |stream_id|
        sending_part = @list_of_streams_by_id[stream_id]?.try(&.sending_part)
        next unless sending_part
        while sending_part.has_data_to_resend? && room - used_bytesize > 0
          frame = sending_part.take_stream_frame(stream_id, room - used_bytesize, 0_u64, may_omit_the_length_field)
          break unless frame
          list_of_frames << frame
          used_bytesize += frame.bytesize
        end
      end
      @list_of_stream_ids_in_send_order.size.times do
        break if room - used_bytesize <= 0
        stream_id = @list_of_stream_ids_in_send_order.shift
        sending_part = @list_of_streams_by_id[stream_id]?.try(&.sending_part)
        next unless sending_part
        connection_credit = remaining_connection_credit
        unless sending_part.has_stream_data_to_send?(connection_credit)
          keep_waiting_for_credit(stream_id, sending_part)
          next
        end
        sent_once_before = sending_part.sent_once_end_offset
        frame = sending_part.take_stream_frame(stream_id, room - used_bytesize, connection_credit, may_omit_the_length_field)
        unless frame
          @list_of_stream_ids_in_send_order.unshift(stream_id)
          break
        end
        list_of_frames << frame
        used_bytesize += frame.bytesize
        @bytes_sent_against_peer_max_data += sending_part.sent_once_end_offset - sent_once_before
        if sending_part.has_stream_data_to_send?(remaining_connection_credit)
          @list_of_stream_ids_in_send_order.push(stream_id)
        else
          keep_waiting_for_credit(stream_id, sending_part)
        end
      end
      used_bytesize
    end

    # A stream whose new bytes wait for credit stays in line (for the
    # connection's credit) and gets a STREAM_DATA_BLOCKED (for its own).
    private def keep_waiting_for_credit(stream_id : UInt64, sending_part : StreamSendingPart) : Nil
      if sending_part.has_new_data_within_stream_credit?
        @list_of_stream_ids_in_send_order.push(stream_id)
      elsif sending_part.blocked_by_stream_credit?
        @list_of_stream_ids_with_control_frames << stream_id
      end
    end

    private def remaining_connection_credit : UInt64
      return 0_u64 if @bytes_sent_against_peer_max_data >= @peer_max_data
      @peer_max_data - @bytes_sent_against_peer_max_data
    end

    private def schedule_stream_frames(stream_id : UInt64) : Nil
      @list_of_stream_ids_in_send_order.push(stream_id) unless @list_of_stream_ids_in_send_order.includes?(stream_id)
    end

    private def has_control_frames_waiting?(stream_id : UInt64) : Bool
      stream = @list_of_streams_by_id[stream_id]?
      return false unless stream
      sending_part = stream.sending_part
      receiving_part = stream.receiving_part
      return true if sending_part && (sending_part.has_a_reset_waiting? || sending_part.has_a_stream_data_blocked_to_send?)
      return true if receiving_part && (receiving_part.has_a_stop_sending_waiting? || receiving_part.has_a_max_stream_data_waiting?)
      false
    end

    # Section 4.1: a sender blocked by the connection's limit sends
    # DATA_BLOCKED, once per limit.
    private def has_a_data_blocked_to_send? : Bool
      return false unless remaining_connection_credit == 0
      return false if @data_blocked_queued_at == @peer_max_data
      @list_of_stream_ids_in_send_order.any? do |stream_id|
        sending_part = @list_of_streams_by_id[stream_id]?.try(&.sending_part)
        sending_part ? sending_part.has_new_data_within_stream_credit? : false
      end
    end

    private def has_a_streams_blocked_to_send?(count : ServerStreamCount) : Bool
      count.was_an_open_refused? && count.opened_count >= count.peer_max_streams &&
        count.streams_blocked_queued_at != count.peer_max_streams
    end

    # --- acknowledgment and loss of the frames sent ---

    def on_stream_range_acknowledged(stream_id : UInt64, offset : UInt64, length : Int32, carried_the_fin : Bool) : Nil
      stream = @list_of_streams_by_id[stream_id]?
      return unless stream
      sending_part = stream.sending_part
      return unless sending_part
      forget_stream_if_closed(stream) if sending_part.on_stream_range_acknowledged(offset, length, carried_the_fin)
    end

    def on_stream_range_lost(stream_id : UInt64, offset : UInt64, length : Int32, carried_the_fin : Bool) : Nil
      sending_part = @list_of_streams_by_id[stream_id]?.try(&.sending_part)
      return unless sending_part
      sending_part.on_stream_range_lost(offset, length, carried_the_fin)
      schedule_stream_frames(stream_id) if sending_part.has_data_to_resend? || sending_part.has_stream_data_to_send?(0_u64)
    end

    def on_reset_stream_acknowledged(stream_id : UInt64) : Nil
      stream = @list_of_streams_by_id[stream_id]?
      return unless stream
      sending_part = stream.sending_part
      return unless sending_part
      sending_part.on_reset_acknowledged
      forget_stream_if_closed(stream)
    end

    def on_reset_stream_lost(stream_id : UInt64) : Nil
      sending_part = @list_of_streams_by_id[stream_id]?.try(&.sending_part)
      return unless sending_part
      sending_part.on_reset_lost
      @list_of_stream_ids_with_control_frames << stream_id if sending_part.has_a_reset_waiting?
    end

    def on_stop_sending_lost(stream_id : UInt64) : Nil
      receiving_part = @list_of_streams_by_id[stream_id]?.try(&.receiving_part)
      return unless receiving_part
      receiving_part.on_stop_sending_lost
      @list_of_stream_ids_with_control_frames << stream_id if receiving_part.has_a_stop_sending_waiting?
    end

    def on_max_stream_data_lost(stream_id : UInt64, maximum_stream_data : UInt64) : Nil
      receiving_part = @list_of_streams_by_id[stream_id]?.try(&.receiving_part)
      return unless receiving_part
      receiving_part.on_max_stream_data_lost(maximum_stream_data)
      @list_of_stream_ids_with_control_frames << stream_id if receiving_part.has_a_max_stream_data_waiting?
    end

    def on_stream_data_blocked_lost(stream_id : UInt64, limit : UInt64) : Nil
      sending_part = @list_of_streams_by_id[stream_id]?.try(&.sending_part)
      return unless sending_part
      sending_part.on_stream_data_blocked_lost(limit)
      @list_of_stream_ids_with_control_frames << stream_id if sending_part.has_a_stream_data_blocked_to_send?
    end

    # Section 13.3: the current limit goes out again when the lost frame
    # carried the latest one.
    def on_max_data_lost(maximum_data : UInt64) : Nil
      @has_a_max_data_waiting = true if maximum_data == @max_data
    end

    def on_max_streams_lost(for_bidirectional_streams : Bool, maximum_streams : UInt64) : Nil
      count = for_bidirectional_streams ? @client_bidirectional_count : @client_unidirectional_count
      count.has_a_max_streams_waiting = true if maximum_streams == count.advertised_max_streams
    end

    # Section 13.3: a blocked signal goes out again only while this end is
    # still blocked at the same limit.
    def on_data_blocked_lost(limit : UInt64) : Nil
      @data_blocked_queued_at = nil if limit == @peer_max_data
    end

    def on_streams_blocked_lost(for_bidirectional_streams : Bool, limit : UInt64) : Nil
      count = for_bidirectional_streams ? @server_bidirectional_count : @server_unidirectional_count
      count.streams_blocked_queued_at = nil if limit == count.peer_max_streams
    end
  end
end
