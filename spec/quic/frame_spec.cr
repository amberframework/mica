require "./support"

# RFC 9001, Appendix A.2: the CRYPTO frame (with the ClientHello) of the
# client's Initial; PADDING fills the payload to 1,162 bytes.
RFC9001_CLIENT_INITIAL_CRYPTO_FRAME = QUICSpec.hex(<<-HEX)
  060040f1010000ed0303ebf8fa56f12939b9584a3896472ec40bb863cfd3e868
  04fe3a47f06a2b69484c00000413011302010000c000000010000e00000b6578
  616d706c652e636f6dff01000100000a00080006001d00170018001000070005
  04616c706e000500050100000000003300260024001d00209370b2c9caa47fba
  baf4559fedba753de171fa71f50f1ce15d43e994ec74d748002b000302030400
  0d0010000e0403050306030203080408050806002d00020101001c0002400100
  3900320408ffffffffffffffff05048000ffff07048000ffff08011001048000
  75300901100f088394c8f03e51570806048000ffff
  HEX

private def every_frame : Array(QUIC::Frame)
  [
    QUIC::PaddingFrame.new(3),
    QUIC::PingFrame.new,
    QUIC::AckFrame.new(1_000_u64, 25_u64, 3_u64),
    QUIC::AckFrame.new(1_000_u64, 25_u64, 3_u64, [QUIC::AckRange.new(2_u64, 10_u64), QUIC::AckRange.new(0_u64, 0_u64)]),
    QUIC::AckFrame.new(70_000_u64, 0_u64, 0_u64, [] of QUIC::AckRange, QUIC::EcnCounts.new(1_u64, 2_u64, 300_u64)),
    QUIC::ResetStreamFrame.new(4_u64, 0x10c_u64, 70_000_u64),
    QUIC::StopSendingFrame.new(8_u64, 0x10b_u64),
    QUIC::CryptoFrame.new(0_u64, "client hello".to_slice),
    QUIC::CryptoFrame.new(17_000_u64, Bytes.new(300, 7)),
    QUIC::NewTokenFrame.new("a token".to_slice),
    QUIC::StreamFrame.new(0_u64, 0_u64, "GET /".to_slice),
    QUIC::StreamFrame.new(4_u64, 1_000_u64, "body".to_slice, ends_the_stream: true),
    QUIC::StreamFrame.new(4_u64, 0_u64, Bytes.empty, ends_the_stream: true, has_offset_field: true),
    QUIC::MaxDataFrame.new(1_048_576_u64),
    QUIC::MaxStreamDataFrame.new(4_u64, 65_536_u64),
    QUIC::MaxStreamsFrame.new(true, 100_u64),
    QUIC::MaxStreamsFrame.new(false, QUIC::MAXIMUM_STREAM_COUNT),
    QUIC::DataBlockedFrame.new(9_u64),
    QUIC::StreamDataBlockedFrame.new(4_u64, 9_u64),
    QUIC::StreamsBlockedFrame.new(true, 3_u64),
    QUIC::StreamsBlockedFrame.new(false, 4_u64),
    QUIC::NewConnectionIdFrame.new(2_u64, 1_u64, Bytes[1, 2, 3, 4, 5, 6, 7, 8], Bytes.new(16, 0xee)),
    QUIC::RetireConnectionIdFrame.new(1_u64),
    QUIC::PathChallengeFrame.new(Bytes[1, 2, 3, 4, 5, 6, 7, 8]),
    QUIC::PathResponseFrame.new(Bytes[8, 7, 6, 5, 4, 3, 2, 1]),
    QUIC::ConnectionCloseFrame.new(0x0a_u64, "bad frame".to_slice, offending_frame_type: 0x08_u64),
    QUIC::ConnectionCloseFrame.new(0x100_u64, "app".to_slice, application_error: true),
    QUIC::HandshakeDoneFrame.new,
    QUIC::DatagramFrame.new("position".to_slice),
  ] of QUIC::Frame
end

private def frame_error(bytes : Bytes, packet_type : QUIC::PacketType = QUIC::PacketType::OneRtt) : QUIC::TransportError
  expect_raises(QUIC::TransportError) { QUIC::FrameParser.parse_list_of_frames(bytes, packet_type) }
end

private def expect_frame_encoding_error(bytes : Bytes) : Nil
  frame_error(bytes).error_code.should eq QUIC::TransportErrorCode::FrameEncodingError
end

describe Mica::QUIC::FrameParser do
  it_satisfies "QUIC-9000-19-frames", "round-trips every frame of RFC 9000 section 19 and DATAGRAM to identical bytes" do
    every_frame.each do |frame|
      bytes = frame.to_slice
      parsed = QUIC::FrameParser.parse_list_of_frames(bytes, QUIC::PacketType::OneRtt)
      parsed.should eq [frame]
      parsed.first.to_slice.should eq bytes
      frame.bytesize.should eq bytes.size
    end
    # The same frames back to back in one payload. A frame without a Length
    # field runs to the end, so it goes last.
    io = IO::Memory.new
    every_frame.each(&.write(io))
    io.write(QUIC::StreamFrame.new(8_u64, 5_u64, "rest".to_slice, has_length_field: false).to_slice)
    parsed = QUIC::FrameParser.parse_list_of_frames(io.to_slice, QUIC::PacketType::OneRtt)
    parsed.size.should eq every_frame.size + 1
    serialized = IO::Memory.new
    parsed.each(&.write(serialized))
    serialized.to_slice.should eq io.to_slice
    datagram = QUIC::DatagramFrame.new("tail".to_slice, has_length_field: false)
    QUIC::FrameParser.parse_list_of_frames(datagram.to_slice, QUIC::PacketType::OneRtt).should eq [datagram]
  end

  it_satisfies "QUIC-9000-19-frames", "reports the frame type numbers and which frames are ack-eliciting" do
    every_frame.map(&.frame_type).should eq [0x00, 0x01, 0x02, 0x02, 0x03, 0x04, 0x05, 0x06, 0x06, 0x07, 0x0a, 0x0f, 0x0f,
                                             0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1c,
                                             0x1d, 0x1e, 0x31].map(&.to_u64)
    every_frame.reject(&.ack_eliciting?).map(&.frame_type).uniq.should eq [0x00, 0x02, 0x03, 0x1c, 0x1d].map(&.to_u64)
  end

  it_satisfies "QUIC-9001-A.2-client-initial", "parses the unprotected payload of the RFC 9001 Appendix A.2 client Initial" do
    payload = Bytes.new(1_162)
    payload.copy_from(RFC9001_CLIENT_INITIAL_CRYPTO_FRAME)
    frames = QUIC::FrameParser.parse_list_of_frames(payload, QUIC::PacketType::Initial)
    frames.size.should eq 2
    crypto = frames[0].as(QUIC::CryptoFrame)
    crypto.offset.should eq 0
    crypto.crypto_data.size.should eq 241
    crypto.crypto_data[0].should eq 0x01 # ClientHello
    frames[1].as(QUIC::PaddingFrame).padding_bytesize.should eq 1_162 - RFC9001_CLIENT_INITIAL_CRYPTO_FRAME.size
    crypto.to_slice.should eq RFC9001_CLIENT_INITIAL_CRYPTO_FRAME
    # The ClientHello's quic_transport_parameters extension (0x39, 50 bytes)
    # is its last; it decodes as a client's parameters.
    parameters = QUIC::TransportParameters.decode(crypto.crypto_data[241 - 0x32, 0x32], sent_by: QUIC::Role::Client)
    parameters.initial_source_connection_id.should eq QUICSpec.hex("8394c8f03e515708")
    parameters.max_idle_timeout_milliseconds.should eq 30_000
    parameters.initial_max_data.should eq QUIC::MAXIMUM_VARIABLE_LENGTH_INTEGER
    parameters.initial_max_stream_data_bidi_local.should eq 0xffff
    parameters.initial_max_streams_bidi.should eq 16
    parameters.initial_max_streams_uni.should eq 16
  end

  it_satisfies "QUIC-9000-12.4-frame-types-table", "enforces Table 3 with PROTOCOL_VIOLATION" do
    allowed_in_initial = [0x00, 0x01, 0x02, 0x03, 0x06, 0x1c].map(&.to_u64)
    every_frame.each do |frame|
      {QUIC::PacketType::Initial, QUIC::PacketType::Handshake}.each do |packet_type|
        if allowed_in_initial.includes?(frame.frame_type)
          QUIC::FrameParser.parse_list_of_frames(frame.to_slice, packet_type).should eq [frame]
        else
          error = frame_error(frame.to_slice, packet_type)
          error.error_code.should eq QUIC::TransportErrorCode::ProtocolViolation
          error.frame_type.should eq frame.frame_type
        end
      end
      forbidden_in_zero_rtt = [0x02, 0x03, 0x06, 0x07, 0x1b, 0x1e].map(&.to_u64).includes?(frame.frame_type)
      frame.allowed_in?(QUIC::PacketType::ZeroRtt).should eq !forbidden_in_zero_rtt
      frame.allowed_in?(QUIC::PacketType::OneRtt).should be_true
    end
  end

  it_satisfies "QUIC-9000-12.4-empty-payload", "treats an empty payload and a frame type not in its shortest encoding as PROTOCOL_VIOLATION" do
    frame_error(Bytes.empty).error_code.should eq QUIC::TransportErrorCode::ProtocolViolation
    error = frame_error(Bytes[0x40, 0x01])
    error.error_code.should eq QUIC::TransportErrorCode::ProtocolViolation
    error.frame_type.should eq 0x01
  end

  it_satisfies "QUIC-9000-12.4-unknown-frame", "treats an unknown frame type as FRAME_ENCODING_ERROR" do
    [Bytes[0x1f], Bytes[0x21], Bytes[0x40, 0x40]].each do |bytes|
      expect_frame_encoding_error(bytes)
    end
  end

  it_satisfies "QUIC-9000-19-frame-encoding", "raises FRAME_ENCODING_ERROR, never an index error, for every truncation of every frame" do
    every_frame.each do |frame|
      bytes = frame.to_slice
      next if frame.is_a?(QUIC::PaddingFrame) || bytes.size == 1
      (1...bytes.size).each do |cut|
        begin
          QUIC::FrameParser.parse_list_of_frames(bytes[0, cut], QUIC::PacketType::OneRtt)
          fail "#{frame.class} cut to #{cut} bytes parsed"
        rescue error : QUIC::TransportError
          error.error_code.should eq QUIC::TransportErrorCode::FrameEncodingError
          error.frame_type.should eq frame.frame_type
        end
      end
    end
  end

  it_satisfies "QUIC-9000-19-frame-encoding", "raises FRAME_ENCODING_ERROR for lengths that run past the payload" do
    expect_frame_encoding_error(Bytes[0x06, 0x00, 0x7f, 0xff, 0x01])             # CRYPTO
    expect_frame_encoding_error(Bytes[0x0a, 0x00, 0x05, 0x01])                   # STREAM with LEN
    expect_frame_encoding_error(Bytes[0x1c, 0x0a, 0x00, 0x20, 0x41])             # CONNECTION_CLOSE reason
    expect_frame_encoding_error(Bytes[0x31, 0x09, 0x01])                         # DATAGRAM
    expect_frame_encoding_error(Bytes[0x02, 0x05, 0x00, 0xbf, 0xff, 0xff, 0xff]) # ACK Range Count
  end

  it_satisfies "QUIC-9000-19.3-ack-ranges", "rejects ACK ranges that run below packet number 0" do
    expect_frame_encoding_error(Bytes[0x02, 0x05, 0x00, 0x00, 0x06])
    expect_frame_encoding_error(Bytes[0x02, 0x05, 0x00, 0x01, 0x01, 0x03, 0x00])
    expect_frame_encoding_error(Bytes[0x02, 0x05, 0x00, 0x01, 0x01, 0x00, 0x03])
    ack = QUIC::AckFrame.from_list_of_packet_number_ranges([{90_u64, 100_u64}, {50_u64, 80_u64}, {0_u64, 10_u64}], 7_u64)
    ranges = [] of {UInt64, UInt64}
    ack.each_acknowledged_range { |smallest, largest| ranges << {smallest, largest} }
    ranges.should eq [{90_u64, 100_u64}, {50_u64, 80_u64}, {0_u64, 10_u64}]
    QUIC::FrameParser.parse_list_of_frames(ack.to_slice, QUIC::PacketType::Initial).should eq [ack]
  end

  it_satisfies "QUIC-9000-19.8-stream-offset", "rejects STREAM and CRYPTO data that ends past 2^62 - 1" do
    near_end = QUIC::MAXIMUM_VARIABLE_LENGTH_INTEGER - 1
    expect_frame_encoding_error(QUIC::StreamFrame.new(0_u64, near_end, Bytes[1, 2]).to_slice)
    expect_frame_encoding_error(QUIC::CryptoFrame.new(near_end, Bytes[1, 2]).to_slice)
    QUIC::FrameParser.parse_list_of_frames(QUIC::StreamFrame.new(0_u64, near_end, Bytes[1]).to_slice,
      QUIC::PacketType::OneRtt).size.should eq 1
  end

  it_satisfies "QUIC-9000-19.11-max-streams", "rejects MAX_STREAMS and STREAMS_BLOCKED over 2^60" do
    over = QUIC::VariableLengthInteger.encode(QUIC::MAXIMUM_STREAM_COUNT + 1)
    [0x12_u8, 0x13_u8, 0x16_u8, 0x17_u8].each do |type|
      bytes = Bytes.new(1 + over.size)
      bytes[0] = type
      bytes[1, over.size].copy_from(over)
      expect_frame_encoding_error(bytes)
    end
  end

  it_satisfies "QUIC-9000-19.7-new-token", "rejects an empty NEW_TOKEN" do
    expect_frame_encoding_error(Bytes[0x07, 0x00])
  end

  it_satisfies "QUIC-9000-19.15-new-connection-id", "rejects NEW_CONNECTION_ID with a bad length or Retire Prior To past its sequence number" do
    valid = QUIC::NewConnectionIdFrame.new(2_u64, 1_u64, Bytes[1, 2, 3, 4], Bytes.new(16)).to_slice
    zero_length = valid.dup
    zero_length[3] = 0_u8
    expect_frame_encoding_error(zero_length)
    too_long = IO::Memory.new
    too_long.write(Bytes[0x18, 0x02, 0x01, 21])
    too_long.write(Bytes.new(21 + 16))
    expect_frame_encoding_error(too_long.to_slice)
    retire_past = valid.dup
    retire_past[2] = 3_u8
    expect_frame_encoding_error(retire_past)
  end
end
