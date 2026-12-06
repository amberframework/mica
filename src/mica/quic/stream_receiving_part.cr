module Mica::QUIC
  # The receiving part of one stream (RFC 9000, section 3.2): reassembly of
  # STREAM frames that arrive out of order into the in-order bytes the
  # application reads (section 2.2), the final size rules (section 4.5),
  # the stream's receive window and the MAX_STREAM_DATA that raises it
  # (section 4.1), and a STOP_SENDING the application asked for.
  #
  # Bytes held out of order are bounded by the receive window, and the
  # holes between them by *max_reassembly_gaps* (section 21.7); a frame
  # that would open one hole more closes the connection with
  # INTERNAL_ERROR.
  #
  # :nodoc:
  class StreamReceivingPart
    getter state : StreamReceiveState = StreamReceiveState::Receive
    # The largest MAX_STREAM_DATA this end has advertised (or the initial
    # window); the peer may send no byte at or past it.
    getter max_stream_data : UInt64
    # One past the largest offset received, which flow control counts.
    getter highest_received_offset : UInt64 = 0_u64
    # The final size, once a FIN or a RESET_STREAM set it.
    getter final_size : UInt64? = nil
    # One past the last byte handed to the application in order.
    getter delivered_offset : UInt64 = 0_u64
    # One past the last byte the application has said it consumed.
    getter consumed_offset : UInt64 = 0_u64
    # True when a MAX_STREAM_DATA with a raised limit waits to be sent.
    property? has_a_max_stream_data_waiting : Bool = false
    # The application error code of a STOP_SENDING the application asked
    # for, nil until then. Bytes that arrive after it are discarded.
    getter stop_sending_error_code : UInt64? = nil
    # True when a STOP_SENDING waits to be sent (again).
    property? has_a_stop_sending_waiting : Bool = false

    # Out-of-order bytes as {offset, bytes}, sorted, disjoint, all past
    # `delivered_offset`.
    @list_of_fragments = [] of {UInt64, Bytes}

    def initialize(@window_bytesize : UInt64, @max_reassembly_gaps : Int32)
      @max_stream_data = @window_bytesize
    end

    # Takes a STREAM frame's bytes and yields, at most once, the bytes that
    # became contiguous (`delivered_from` is their offset) and whether they
    # end the stream. Returns how far the frame moved the highest received
    # offset, which the connection's flow control counts.
    #
    # Raises `TransportError` with FINAL_SIZE_ERROR when the frame changes
    # a known final size or sends past it, or ends the stream below bytes
    # already received; with FLOW_CONTROL_ERROR past `max_stream_data`.
    def receive_stream_data(offset : UInt64, stream_data : Bytes, ends_the_stream : Bool, frame_type : UInt64,
                            & : UInt64, Bytes, Bool ->) : UInt64
      end_offset = offset + stream_data.size
      check_final_size(end_offset, ends_the_stream, frame_type)
      if end_offset > @max_stream_data
        raise TransportError.new("stream data ends at #{end_offset}, past the stream limit #{@max_stream_data}",
          TransportErrorCode::FlowControlError, frame_type)
      end
      growth = end_offset > @highest_received_offset ? end_offset - @highest_received_offset : 0_u64
      @highest_received_offset += growth
      return growth unless @state.still_receiving?
      if ends_the_stream
        @final_size = end_offset
        @state = StreamReceiveState::SizeKnown
        @has_a_max_stream_data_waiting = false
      end
      delivered_from = @delivered_offset
      list_of_chunks = take_contiguous_chunks(offset, stream_data, frame_type)
      if final_size = @final_size
        if @delivered_offset == final_size
          @state = StreamReceiveState::DataRead
          @list_of_fragments.clear
          yield delivered_from, join(list_of_chunks), true
          return growth
        end
      end
      yield delivered_from, join(list_of_chunks), false unless list_of_chunks.empty?
      growth
    end

    # Takes a RESET_STREAM's final size. Returns how far it moved the
    # highest received offset, and nil when the reset is ignored because
    # every byte already arrived (Data Read or a reset already taken).
    #
    # Raises `TransportError` with FINAL_SIZE_ERROR when *final_size*
    # differs from a known final size or is below bytes received, with
    # FLOW_CONTROL_ERROR past `max_stream_data`.
    def receive_reset(final_size : UInt64, frame_type : UInt64) : UInt64?
      known_final_size = @final_size
      if known_final_size && known_final_size != final_size
        raise TransportError.new("RESET_STREAM changes the final size from #{known_final_size} to #{final_size}",
          TransportErrorCode::FinalSizeError, frame_type)
      end
      if final_size < @highest_received_offset
        raise TransportError.new("RESET_STREAM's final size #{final_size} is below #{@highest_received_offset} bytes received",
          TransportErrorCode::FinalSizeError, frame_type)
      end
      if final_size > @max_stream_data
        raise TransportError.new("RESET_STREAM's final size #{final_size} is past the stream limit #{@max_stream_data}",
          TransportErrorCode::FlowControlError, frame_type)
      end
      growth = final_size - @highest_received_offset
      @highest_received_offset = final_size
      return nil unless @state.still_receiving?
      @final_size = final_size
      # The application is told at once, so Reset Recvd moves on to Reset
      # Read in the same step.
      @state = StreamReceiveState::ResetRead
      @list_of_fragments.clear
      @has_a_max_stream_data_waiting = false
      @has_a_stop_sending_waiting = false
      growth
    end

    # Records that the application consumed *bytesize* more delivered
    # bytes; returns how many were newly consumed (at most what was
    # delivered). When the window is more than half used, the limit is
    # raised to consumed + window and a MAX_STREAM_DATA waits (section 4.2).
    def mark_consumed(bytesize : UInt64) : UInt64
      newly_consumed = {bytesize, @delivered_offset - @consumed_offset}.min
      @consumed_offset += newly_consumed
      if @state.receive? && @max_stream_data - @consumed_offset < @window_bytesize // 2
        @max_stream_data = @consumed_offset + @window_bytesize
        @has_a_max_stream_data_waiting = true
      end
      newly_consumed
    end

    # Returns the bytes of credit a reset or a STOP_SENDING leaves unused
    # by the application: the final (or highest received) offset past what
    # it consumed, which the connection's window takes back.
    def release_unconsumed_bytes : UInt64
      end_offset = @final_size || @highest_received_offset
      released = end_offset > @consumed_offset ? end_offset - @consumed_offset : 0_u64
      @consumed_offset += released
      @delivered_offset = {@delivered_offset, @consumed_offset}.max
      released
    end

    # Asks the peer to stop sending, with *error_code* (section 3.5): only
    # in Recv and Size Known. Returns false in any other state.
    def request_stop_sending(error_code : UInt64) : Bool
      return false unless @state.still_receiving?
      return false if @stop_sending_error_code
      @stop_sending_error_code = error_code
      @has_a_stop_sending_waiting = true
      true
    end

    # Returns true when bytes that arrive are discarded unread, after the
    # application asked to stop sending.
    def discards_incoming_data? : Bool
      !@stop_sending_error_code.nil?
    end

    # A STOP_SENDING was lost: it is sent again while data may still
    # arrive (section 13.3).
    def on_stop_sending_lost : Nil
      @has_a_stop_sending_waiting = true if @state.still_receiving? && @stop_sending_error_code
    end

    # A MAX_STREAM_DATA carrying *maximum_stream_data* was lost: the
    # current limit goes out again when that was the latest one and the
    # stream is still in Recv (section 13.3).
    def on_max_stream_data_lost(maximum_stream_data : UInt64) : Nil
      @has_a_max_stream_data_waiting = true if @state.receive? && maximum_stream_data == @max_stream_data
    end

    private def check_final_size(end_offset : UInt64, ends_the_stream : Bool, frame_type : UInt64) : Nil
      if known_final_size = @final_size
        if end_offset > known_final_size || (ends_the_stream && end_offset != known_final_size)
          raise TransportError.new("stream data ends at #{end_offset}, the final size is #{known_final_size}",
            TransportErrorCode::FinalSizeError, frame_type)
        end
      elsif ends_the_stream && end_offset < @highest_received_offset
        raise TransportError.new("a FIN at #{end_offset} is below #{@highest_received_offset} bytes received",
          TransportErrorCode::FinalSizeError, frame_type)
      end
    end

    # Returns the bytes this frame makes contiguous with what was
    # delivered (its own and buffered fragments after it), advancing
    # `delivered_offset`; buffers the frame's new bytes when they start
    # past a hole.
    private def take_contiguous_chunks(offset : UInt64, stream_data : Bytes, frame_type : UInt64) : Array(Bytes)
      list_of_chunks = [] of Bytes
      end_offset = offset + stream_data.size
      return list_of_chunks if end_offset <= @delivered_offset
      if offset > @delivered_offset
        buffer_fragment(offset, stream_data, frame_type)
        return list_of_chunks
      end
      list_of_chunks << stream_data[(@delivered_offset - offset).to_i32..]
      @delivered_offset = end_offset
      while (fragment = @list_of_fragments.first?) && fragment[0] <= @delivered_offset
        @list_of_fragments.shift
        fragment_offset, fragment_bytes = fragment
        fragment_end = fragment_offset + fragment_bytes.size
        next if fragment_end <= @delivered_offset
        list_of_chunks << fragment_bytes[(@delivered_offset - fragment_offset).to_i32..]
        @delivered_offset = fragment_end
      end
      list_of_chunks
    end

    # Stores the parts of [offset, offset + size) no fragment holds yet.
    private def buffer_fragment(offset : UInt64, stream_data : Bytes, frame_type : UInt64) : Nil
      end_offset = offset + stream_data.size
      list_of_new_pieces = [] of {UInt64, Bytes}
      cursor = offset
      @list_of_fragments.each do |(fragment_offset, fragment_bytes)|
        fragment_end = fragment_offset + fragment_bytes.size
        next if fragment_end <= cursor
        break if fragment_offset >= end_offset
        if fragment_offset > cursor
          list_of_new_pieces << {cursor, stream_data[(cursor - offset).to_i32, (fragment_offset - cursor).to_i32].dup}
        end
        cursor = {cursor, fragment_end}.max
      end
      if cursor < end_offset
        list_of_new_pieces << {cursor, stream_data[(cursor - offset).to_i32..].dup}
      end
      return if list_of_new_pieces.empty?
      list_of_new_pieces.each do |piece|
        index = @list_of_fragments.bsearch_index { |fragment| fragment[0] > piece[0] } || @list_of_fragments.size
        @list_of_fragments.insert(index, piece)
      end
      gap_count = count_gaps
      if gap_count > @max_reassembly_gaps
        raise TransportError.new("stream data leaves more than #{@max_reassembly_gaps} holes to reassemble",
          TransportErrorCode::InternalError, frame_type)
      end
    end

    # Counts the holes between `delivered_offset` and the last fragment.
    private def count_gaps : Int32
      gap_count = 0
      previous_end = @delivered_offset
      @list_of_fragments.each do |(fragment_offset, fragment_bytes)|
        gap_count += 1 if fragment_offset > previous_end
        previous_end = fragment_offset + fragment_bytes.size
      end
      gap_count
    end

    private def join(list_of_chunks : Array(Bytes)) : Bytes
      return Bytes.empty if list_of_chunks.empty?
      return list_of_chunks.first if list_of_chunks.size == 1
      joined = Bytes.new(list_of_chunks.sum(&.size))
      position = 0
      list_of_chunks.each do |chunk|
        joined[position, chunk.size].copy_from(chunk)
        position += chunk.size
      end
      joined
    end
  end
end
