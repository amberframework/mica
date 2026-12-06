module Mica::QUIC
  # Reads the frames of one packet's decrypted payload (RFC 9000, sections
  # 12.4 and 19). Every rule a payload can break by itself raises
  # `TransportError`:
  #
  # - an empty payload, a frame type in a packet type Table 3 does not allow
  #   it in, or a frame type not in its shortest encoding: PROTOCOL_VIOLATION;
  # - an unknown frame type, a field cut short, a length past the end of the
  #   payload, or a value the frame's section forbids (an ACK range below 0,
  #   an offset past 2^62 - 1, more than 2^60 streams, an empty NEW_TOKEN, a
  #   connection ID outside 1 to 20 bytes): FRAME_ENCODING_ERROR.
  #
  # ```
  # list_of_frames = Mica::QUIC::FrameParser.parse_list_of_frames(payload, Mica::QUIC::PacketType::Initial)
  # ```
  module FrameParser
    # Returns the frames of *payload*, a packet of *packet_type*.
    def self.parse_list_of_frames(payload : Bytes, packet_type : PacketType) : Array(Frame)
      list_of_frames = [] of Frame
      each_frame(payload, packet_type) { |frame| list_of_frames << frame }
      list_of_frames
    end

    # Yields each frame of *payload*, a packet of *packet_type*, in order.
    def self.each_frame(payload : Bytes, packet_type : PacketType, & : Frame ->) : Nil
      if payload.empty?
        raise TransportError.new("a packet payload holds no frames", TransportErrorCode::ProtocolViolation)
      end
      reader = PayloadReader.new(payload, TransportErrorCode::FrameEncodingError)
      until reader.at_end?
        type_offset = reader.position
        reader.frame_type = 0_u64
        frame_type = reader.read_variable_length_integer
        reader.frame_type = frame_type
        if reader.position - type_offset != VariableLengthInteger.bytesize_of(frame_type)
          raise TransportError.new("frame type #{frame_type} is not in its shortest encoding",
            TransportErrorCode::ProtocolViolation, frame_type)
        end
        frame = read_frame(frame_type, reader)
        unless frame_type_allowed_in?(frame_type, packet_type)
          raise TransportError.new("frame type 0x#{frame_type.to_s(16)} is not allowed in a #{packet_type} packet",
            TransportErrorCode::ProtocolViolation, frame_type)
        end
        yield frame
      end
    end

    # Returns true when Table 3 of RFC 9000 (section 12.4), with DATAGRAM's
    # row from RFC 9221 section 4, lets frames of *frame_type* appear in
    # packets of *packet_type*.
    def self.frame_type_allowed_in?(frame_type : UInt64, packet_type : PacketType) : Bool
      case packet_type
      when .initial?, .handshake?
        frame_type.in?(0x00_u64, 0x01_u64, 0x02_u64, 0x03_u64, 0x06_u64, 0x1c_u64)
      when .zero_rtt?
        !frame_type.in?(0x02_u64, 0x03_u64, 0x06_u64, 0x07_u64, 0x1b_u64, 0x1e_u64)
      when .one_rtt?
        true
      else
        false
      end
    end

    private def self.read_frame(frame_type : UInt64, reader : PayloadReader) : Frame
      case frame_type
      when 0x00 then read_padding(reader)
      when 0x01 then PingFrame.new
      when 0x02, 0x03
        read_ack(reader, with_ecn_counts: frame_type == 0x03)
      when 0x04
        ResetStreamFrame.new(reader.read_variable_length_integer, reader.read_variable_length_integer,
          reader.read_variable_length_integer)
      when 0x05
        StopSendingFrame.new(reader.read_variable_length_integer, reader.read_variable_length_integer)
      when 0x06 then read_crypto(reader)
      when 0x07
        token = reader.read_bytes(reader.read_length)
        reader.fail("NEW_TOKEN carries an empty token") if token.empty?
        NewTokenFrame.new(token)
      when 0x08..0x0f then read_stream(frame_type, reader)
      when 0x10       then MaxDataFrame.new(reader.read_variable_length_integer)
      when 0x11
        MaxStreamDataFrame.new(reader.read_variable_length_integer, reader.read_variable_length_integer)
      when 0x12, 0x13
        MaxStreamsFrame.new(frame_type == 0x12, read_stream_count(reader))
      when 0x14 then DataBlockedFrame.new(reader.read_variable_length_integer)
      when 0x15
        StreamDataBlockedFrame.new(reader.read_variable_length_integer, reader.read_variable_length_integer)
      when 0x16, 0x17
        StreamsBlockedFrame.new(frame_type == 0x16, read_stream_count(reader))
      when 0x18       then read_new_connection_id(reader)
      when 0x19       then RetireConnectionIdFrame.new(reader.read_variable_length_integer)
      when 0x1a       then PathChallengeFrame.new(reader.read_bytes(8))
      when 0x1b       then PathResponseFrame.new(reader.read_bytes(8))
      when 0x1c, 0x1d then read_connection_close(frame_type, reader)
      when 0x1e       then HandshakeDoneFrame.new
      when 0x30       then DatagramFrame.new(reader.read_rest, has_length_field: false)
      when 0x31       then DatagramFrame.new(reader.read_bytes(reader.read_length))
      else
        reader.fail("unknown frame type 0x#{frame_type.to_s(16)}")
      end
    end

    private def self.read_padding(reader : PayloadReader) : PaddingFrame
      padding_bytesize = 1
      while !reader.at_end? && reader.peek_byte == 0
        reader.read_byte
        padding_bytesize += 1
      end
      PaddingFrame.new(padding_bytesize)
    end

    private def self.read_ack(reader : PayloadReader, *, with_ecn_counts : Bool) : AckFrame
      largest_acknowledged = reader.read_variable_length_integer
      ack_delay = reader.read_variable_length_integer
      ack_range_count = reader.read_variable_length_integer
      first_ack_range = reader.read_variable_length_integer
      reader.fail("the first ACK range runs below packet number 0") if first_ack_range > largest_acknowledged
      smallest = largest_acknowledged - first_ack_range
      # Each range takes at least two bytes, so a count past that is cut short.
      reader.fail("ACK Range Count #{ack_range_count} runs past the end") if ack_range_count > reader.remaining_bytesize // 2
      list_of_ack_ranges = Array(AckRange).new(ack_range_count.to_i32) do
        gap = reader.read_variable_length_integer
        ack_range_length = reader.read_variable_length_integer
        reader.fail("an ACK range runs below packet number 0") if smallest < gap + 2
        largest = smallest - gap - 2
        reader.fail("an ACK range runs below packet number 0") if ack_range_length > largest
        smallest = largest - ack_range_length
        AckRange.new(gap, ack_range_length)
      end
      ecn_counts = if with_ecn_counts
                     EcnCounts.new(reader.read_variable_length_integer, reader.read_variable_length_integer,
                       reader.read_variable_length_integer)
                   end
      AckFrame.new(largest_acknowledged, ack_delay, first_ack_range, list_of_ack_ranges, ecn_counts)
    end

    private def self.read_crypto(reader : PayloadReader) : CryptoFrame
      offset = reader.read_variable_length_integer
      crypto_data = reader.read_bytes(reader.read_length)
      check_end_offset(reader, offset, crypto_data.size)
      CryptoFrame.new(offset, crypto_data)
    end

    private def self.read_stream(frame_type : UInt64, reader : PayloadReader) : StreamFrame
      stream_id = reader.read_variable_length_integer
      has_offset_field = frame_type.bit(2) == 1
      has_length_field = frame_type.bit(1) == 1
      offset = has_offset_field ? reader.read_variable_length_integer : 0_u64
      stream_data = has_length_field ? reader.read_bytes(reader.read_length) : reader.read_rest
      check_end_offset(reader, offset, stream_data.size)
      StreamFrame.new(stream_id, offset, stream_data, ends_the_stream: frame_type.bit(0) == 1,
        has_offset_field: has_offset_field, has_length_field: has_length_field)
    end

    private def self.check_end_offset(reader : PayloadReader, offset : UInt64, data_bytesize : Int32) : Nil
      if offset + data_bytesize > MAXIMUM_VARIABLE_LENGTH_INTEGER
        reader.fail("data ends past offset 2^62 - 1")
      end
    end

    private def self.read_stream_count(reader : PayloadReader) : UInt64
      maximum_streams = reader.read_variable_length_integer
      reader.fail("a stream count of #{maximum_streams} is over 2^60") if maximum_streams > MAXIMUM_STREAM_COUNT
      maximum_streams
    end

    private def self.read_new_connection_id(reader : PayloadReader) : NewConnectionIdFrame
      sequence_number = reader.read_variable_length_integer
      retire_prior_to = reader.read_variable_length_integer
      reader.fail("Retire Prior To is larger than the Sequence Number") if retire_prior_to > sequence_number
      connection_id_bytesize = reader.read_byte.to_i32
      unless 1 <= connection_id_bytesize <= MAXIMUM_CONNECTION_ID_BYTESIZE
        reader.fail("a connection ID of #{connection_id_bytesize} bytes is outside 1 to 20")
      end
      connection_id = reader.read_bytes(connection_id_bytesize)
      NewConnectionIdFrame.new(sequence_number, retire_prior_to, connection_id, reader.read_bytes(16))
    end

    private def self.read_connection_close(frame_type : UInt64, reader : PayloadReader) : ConnectionCloseFrame
      error_code = reader.read_variable_length_integer
      application_error = frame_type == 0x1d
      offending_frame_type = application_error ? 0_u64 : reader.read_variable_length_integer
      reason_phrase = reader.read_bytes(reader.read_length)
      ConnectionCloseFrame.new(error_code, reason_phrase, offending_frame_type: offending_frame_type,
        application_error: application_error)
    end
  end
end
