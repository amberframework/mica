module Mica::QUIC
  # One frame of RFC 9000, section 19, or a DATAGRAM frame (RFC 9221,
  # section 4). Every frame serializes itself with `write` or `to_slice`,
  # and `FrameParser` reads what `write` produced back to an equal frame.
  # Branch on the type with `is_a?`.
  abstract struct Frame
    # Returns the frame's type, as its first variable-length integer
    # carries it.
    abstract def frame_type : UInt64

    # Writes the frame, type first.
    abstract def write(io : IO) : Nil

    # Returns the frame's bytes.
    def to_slice : Bytes
      io = IO::Memory.new
      write(io)
      io.to_slice
    end

    # Returns the frame's length in bytes.
    def bytesize : Int32
      to_slice.size
    end

    # Returns true when the frame obliges the receiver to acknowledge its
    # packet: every frame but ACK, PADDING and CONNECTION_CLOSE (RFC 9002,
    # section 2).
    def ack_eliciting? : Bool
      true
    end

    # Returns true when Table 3 of RFC 9000 (section 12.4) lets this frame
    # appear in a packet of *packet_type*.
    def allowed_in?(packet_type : PacketType) : Bool
      FrameParser.frame_type_allowed_in?(frame_type, packet_type)
    end

    private def write_integer(io : IO, value : UInt64) : Nil
      VariableLengthInteger.write(io, value)
    end

    private def write_integer(io : IO, value : Int) : Nil
      VariableLengthInteger.write(io, value.to_u64)
    end
  end

  # A run of PADDING bytes (type 0x00), kept as one frame of *bytesize*
  # zero bytes so a parsed payload serializes back to the same bytes.
  struct PaddingFrame < Frame
    getter padding_bytesize : Int32

    def initialize(@padding_bytesize : Int32 = 1)
      raise ArgumentError.new("padding is at least one byte") if @padding_bytesize < 1
    end

    def frame_type : UInt64
      0x00_u64
    end

    def ack_eliciting? : Bool
      false
    end

    def write(io : IO) : Nil
      @padding_bytesize.times { io.write_byte(0_u8) }
    end
  end

  # PING (type 0x01): elicits an acknowledgment and carries nothing.
  struct PingFrame < Frame
    def frame_type : UInt64
      0x01_u64
    end

    def write(io : IO) : Nil
      io.write_byte(0x01_u8)
    end
  end

  # One gap and range after the first range of an ACK frame (RFC 9000,
  # section 19.3.1).
  record AckRange, gap : UInt64, ack_range_length : UInt64

  # The ECN counts an ACK frame of type 0x03 carries (RFC 9000, section
  # 19.3.2).
  record EcnCounts, ect0_count : UInt64, ect1_count : UInt64, ecn_ce_count : UInt64

  # ACK (types 0x02 and 0x03, the latter with ECN counts). The ranges are as
  # the wire carries them; `each_acknowledged_range` yields them as packet
  # numbers, largest first.
  struct AckFrame < Frame
    getter largest_acknowledged : UInt64
    # The encoded ACK Delay, before the ack_delay_exponent is applied.
    getter ack_delay : UInt64
    getter first_ack_range : UInt64
    getter list_of_ack_ranges : Array(AckRange)
    getter ecn_counts : EcnCounts?

    def initialize(@largest_acknowledged : UInt64, @ack_delay : UInt64, @first_ack_range : UInt64,
                   @list_of_ack_ranges : Array(AckRange) = [] of AckRange, @ecn_counts : EcnCounts? = nil)
    end

    # Builds the frame from ranges of packet numbers given largest first and
    # not overlapping or touching, as `{smallest, largest}`.
    def self.from_list_of_packet_number_ranges(list_of_ranges : Array({UInt64, UInt64}), ack_delay : UInt64) : self
      raise ArgumentError.new("an ACK frame acknowledges at least one packet") if list_of_ranges.empty?
      first_smallest, first_largest = list_of_ranges.first
      list_of_ack_ranges = [] of AckRange
      previous_smallest = first_smallest
      (1...list_of_ranges.size).each do |index|
        smallest, largest = list_of_ranges[index]
        list_of_ack_ranges << AckRange.new(previous_smallest - largest - 2, largest - smallest)
        previous_smallest = smallest
      end
      new(first_largest, ack_delay, first_largest - first_smallest, list_of_ack_ranges)
    end

    def frame_type : UInt64
      @ecn_counts ? 0x03_u64 : 0x02_u64
    end

    def ack_eliciting? : Bool
      false
    end

    # Yields each acknowledged range as `smallest, largest`, largest range
    # first. The parser has checked that no range runs below 0.
    def each_acknowledged_range(& : UInt64, UInt64 ->) : Nil
      largest = @largest_acknowledged
      smallest = largest - @first_ack_range
      yield smallest, largest
      @list_of_ack_ranges.each do |range|
        largest = smallest - range.gap - 2
        smallest = largest - range.ack_range_length
        yield smallest, largest
      end
    end

    def write(io : IO) : Nil
      write_integer(io, frame_type)
      write_integer(io, @largest_acknowledged)
      write_integer(io, @ack_delay)
      write_integer(io, @list_of_ack_ranges.size)
      write_integer(io, @first_ack_range)
      @list_of_ack_ranges.each do |range|
        write_integer(io, range.gap)
        write_integer(io, range.ack_range_length)
      end
      if counts = @ecn_counts
        write_integer(io, counts.ect0_count)
        write_integer(io, counts.ect1_count)
        write_integer(io, counts.ecn_ce_count)
      end
    end
  end

  # RESET_STREAM (type 0x04).
  struct ResetStreamFrame < Frame
    getter stream_id : UInt64
    getter application_protocol_error_code : UInt64
    getter final_size : UInt64

    def initialize(@stream_id : UInt64, @application_protocol_error_code : UInt64, @final_size : UInt64)
    end

    def frame_type : UInt64
      0x04_u64
    end

    def write(io : IO) : Nil
      write_integer(io, frame_type)
      write_integer(io, @stream_id)
      write_integer(io, @application_protocol_error_code)
      write_integer(io, @final_size)
    end
  end

  # STOP_SENDING (type 0x05).
  struct StopSendingFrame < Frame
    getter stream_id : UInt64
    getter application_protocol_error_code : UInt64

    def initialize(@stream_id : UInt64, @application_protocol_error_code : UInt64)
    end

    def frame_type : UInt64
      0x05_u64
    end

    def write(io : IO) : Nil
      write_integer(io, frame_type)
      write_integer(io, @stream_id)
      write_integer(io, @application_protocol_error_code)
    end
  end

  # CRYPTO (type 0x06): handshake bytes at *offset* in the crypto stream of
  # the packet's encryption level.
  struct CryptoFrame < Frame
    getter offset : UInt64
    getter crypto_data : Bytes

    def initialize(@offset : UInt64, @crypto_data : Bytes)
    end

    # Returns the frame's length for *data_bytesize* bytes of data at
    # *offset*, for sizing a frame to the room left in a packet.
    def self.overhead_bytesize(offset : UInt64, data_bytesize : Int32) : Int32
      1 + VariableLengthInteger.bytesize_of(offset) + VariableLengthInteger.bytesize_of(data_bytesize.to_u64)
    end

    def frame_type : UInt64
      0x06_u64
    end

    def write(io : IO) : Nil
      write_integer(io, frame_type)
      write_integer(io, @offset)
      write_integer(io, @crypto_data.size)
      io.write(@crypto_data)
    end
  end

  # NEW_TOKEN (type 0x07), sent only by servers.
  struct NewTokenFrame < Frame
    getter token : Bytes

    def initialize(@token : Bytes)
    end

    def frame_type : UInt64
      0x07_u64
    end

    def write(io : IO) : Nil
      write_integer(io, frame_type)
      write_integer(io, @token.size)
      io.write(@token)
    end
  end

  # STREAM (types 0x08 to 0x0f). The type's low bits say whether an Offset
  # field is present (0x04), whether a Length field is (0x02) and whether
  # the frame ends the stream (FIN, 0x01). A frame without a Length field
  # runs to the end of its packet.
  struct StreamFrame < Frame
    getter stream_id : UInt64
    getter offset : UInt64
    getter stream_data : Bytes
    getter? ends_the_stream : Bool
    getter? has_offset_field : Bool
    getter? has_length_field : Bool

    def initialize(@stream_id : UInt64, @offset : UInt64, @stream_data : Bytes, *, @ends_the_stream : Bool = false,
                   @has_offset_field : Bool = offset != 0, @has_length_field : Bool = true)
      raise ArgumentError.new("an offset other than 0 needs the Offset field") if @offset != 0 && !@has_offset_field
    end

    def frame_type : UInt64
      type = 0x08_u64
      type |= 0x04_u64 if @has_offset_field
      type |= 0x02_u64 if @has_length_field
      type |= 0x01_u64 if @ends_the_stream
      type
    end

    def write(io : IO) : Nil
      write_integer(io, frame_type)
      write_integer(io, @stream_id)
      write_integer(io, @offset) if @has_offset_field
      write_integer(io, @stream_data.size) if @has_length_field
      io.write(@stream_data)
    end
  end

  # MAX_DATA (type 0x10).
  struct MaxDataFrame < Frame
    getter maximum_data : UInt64

    def initialize(@maximum_data : UInt64)
    end

    def frame_type : UInt64
      0x10_u64
    end

    def write(io : IO) : Nil
      write_integer(io, frame_type)
      write_integer(io, @maximum_data)
    end
  end

  # MAX_STREAM_DATA (type 0x11).
  struct MaxStreamDataFrame < Frame
    getter stream_id : UInt64
    getter maximum_stream_data : UInt64

    def initialize(@stream_id : UInt64, @maximum_stream_data : UInt64)
    end

    def frame_type : UInt64
      0x11_u64
    end

    def write(io : IO) : Nil
      write_integer(io, frame_type)
      write_integer(io, @stream_id)
      write_integer(io, @maximum_stream_data)
    end
  end

  # MAX_STREAMS (type 0x12 for bidirectional streams, 0x13 for
  # unidirectional), at most 2^60.
  struct MaxStreamsFrame < Frame
    getter? for_bidirectional_streams : Bool
    getter maximum_streams : UInt64

    def initialize(@for_bidirectional_streams : Bool, @maximum_streams : UInt64)
    end

    def frame_type : UInt64
      @for_bidirectional_streams ? 0x12_u64 : 0x13_u64
    end

    def write(io : IO) : Nil
      write_integer(io, frame_type)
      write_integer(io, @maximum_streams)
    end
  end

  # DATA_BLOCKED (type 0x14).
  struct DataBlockedFrame < Frame
    getter maximum_data : UInt64

    def initialize(@maximum_data : UInt64)
    end

    def frame_type : UInt64
      0x14_u64
    end

    def write(io : IO) : Nil
      write_integer(io, frame_type)
      write_integer(io, @maximum_data)
    end
  end

  # STREAM_DATA_BLOCKED (type 0x15).
  struct StreamDataBlockedFrame < Frame
    getter stream_id : UInt64
    getter maximum_stream_data : UInt64

    def initialize(@stream_id : UInt64, @maximum_stream_data : UInt64)
    end

    def frame_type : UInt64
      0x15_u64
    end

    def write(io : IO) : Nil
      write_integer(io, frame_type)
      write_integer(io, @stream_id)
      write_integer(io, @maximum_stream_data)
    end
  end

  # STREAMS_BLOCKED (type 0x16 for bidirectional streams, 0x17 for
  # unidirectional), at most 2^60.
  struct StreamsBlockedFrame < Frame
    getter? for_bidirectional_streams : Bool
    getter maximum_streams : UInt64

    def initialize(@for_bidirectional_streams : Bool, @maximum_streams : UInt64)
    end

    def frame_type : UInt64
      @for_bidirectional_streams ? 0x16_u64 : 0x17_u64
    end

    def write(io : IO) : Nil
      write_integer(io, frame_type)
      write_integer(io, @maximum_streams)
    end
  end

  # NEW_CONNECTION_ID (type 0x18): a connection ID of 1 to 20 bytes and its
  # 16-byte stateless reset token.
  struct NewConnectionIdFrame < Frame
    getter sequence_number : UInt64
    getter retire_prior_to : UInt64
    getter connection_id : Bytes
    getter stateless_reset_token : Bytes

    def initialize(@sequence_number : UInt64, @retire_prior_to : UInt64, @connection_id : Bytes,
                   @stateless_reset_token : Bytes)
      raise ArgumentError.new("a stateless reset token is 16 bytes") unless @stateless_reset_token.size == 16
      unless 1 <= @connection_id.size <= MAXIMUM_CONNECTION_ID_BYTESIZE
        raise ArgumentError.new("a connection ID is 1 to 20 bytes")
      end
    end

    def frame_type : UInt64
      0x18_u64
    end

    def write(io : IO) : Nil
      write_integer(io, frame_type)
      write_integer(io, @sequence_number)
      write_integer(io, @retire_prior_to)
      io.write_byte(@connection_id.size.to_u8)
      io.write(@connection_id)
      io.write(@stateless_reset_token)
    end
  end

  # RETIRE_CONNECTION_ID (type 0x19).
  struct RetireConnectionIdFrame < Frame
    getter sequence_number : UInt64

    def initialize(@sequence_number : UInt64)
    end

    def frame_type : UInt64
      0x19_u64
    end

    def write(io : IO) : Nil
      write_integer(io, frame_type)
      write_integer(io, @sequence_number)
    end
  end

  # PATH_CHALLENGE (type 0x1a), 8 bytes of data.
  struct PathChallengeFrame < Frame
    getter challenge_data : Bytes

    def initialize(@challenge_data : Bytes)
      raise ArgumentError.new("PATH_CHALLENGE data is 8 bytes") unless @challenge_data.size == 8
    end

    def frame_type : UInt64
      0x1a_u64
    end

    def write(io : IO) : Nil
      write_integer(io, frame_type)
      io.write(@challenge_data)
    end
  end

  # PATH_RESPONSE (type 0x1b), echoing a PATH_CHALLENGE's 8 bytes.
  struct PathResponseFrame < Frame
    getter echoed_challenge_data : Bytes

    def initialize(@echoed_challenge_data : Bytes)
      raise ArgumentError.new("PATH_RESPONSE data is 8 bytes") unless @echoed_challenge_data.size == 8
    end

    def frame_type : UInt64
      0x1b_u64
    end

    def write(io : IO) : Nil
      write_integer(io, frame_type)
      io.write(@echoed_challenge_data)
    end
  end

  # CONNECTION_CLOSE: type 0x1c for a transport error, which names the type
  # of the frame that caused it (`offending_frame_type`, 0 when unknown),
  # and type 0x1d for an application error, which does not.
  struct ConnectionCloseFrame < Frame
    getter error_code : UInt64
    getter offending_frame_type : UInt64
    getter reason_phrase : Bytes
    getter? application_error : Bool

    def initialize(@error_code : UInt64, @reason_phrase : Bytes = Bytes.empty, *, @offending_frame_type : UInt64 = 0_u64,
                   @application_error : Bool = false)
    end

    # Returns a transport CONNECTION_CLOSE (type 0x1c) for *error*.
    def self.for_transport_error(error : TransportError) : self
      new(error.error_code.value, error.detail.to_slice, offending_frame_type: error.frame_type)
    end

    def frame_type : UInt64
      @application_error ? 0x1d_u64 : 0x1c_u64
    end

    def ack_eliciting? : Bool
      false
    end

    # Returns the transport error code of a type 0x1c frame, nil for an
    # application close.
    def transport_error_code : TransportErrorCode?
      TransportErrorCode.new(@error_code) unless @application_error
    end

    def write(io : IO) : Nil
      write_integer(io, frame_type)
      write_integer(io, @error_code)
      write_integer(io, @offending_frame_type) unless @application_error
      write_integer(io, @reason_phrase.size)
      io.write(@reason_phrase)
    end
  end

  # HANDSHAKE_DONE (type 0x1e), sent only by servers, once the handshake is
  # confirmed (RFC 9001, section 4.1.2).
  struct HandshakeDoneFrame < Frame
    def frame_type : UInt64
      0x1e_u64
    end

    def write(io : IO) : Nil
      io.write_byte(0x1e_u8)
    end
  end

  # DATAGRAM (RFC 9221, section 4): type 0x31 carries a Length field, type
  # 0x30 runs to the end of its packet.
  struct DatagramFrame < Frame
    getter datagram_payload : Bytes
    getter? has_length_field : Bool

    def initialize(@datagram_payload : Bytes, *, @has_length_field : Bool = true)
    end

    def frame_type : UInt64
      @has_length_field ? 0x31_u64 : 0x30_u64
    end

    def write(io : IO) : Nil
      write_integer(io, frame_type)
      write_integer(io, @datagram_payload.size) if @has_length_field
      io.write(@datagram_payload)
    end
  end
end
