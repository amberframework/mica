require "./support"

private def full_server_parameters : QUIC::TransportParameters
  QUIC::TransportParameters.new(
    original_destination_connection_id: Bytes[1, 2, 3, 4, 5, 6, 7, 8],
    max_idle_timeout_milliseconds: 30_000_u64,
    stateless_reset_token: Bytes.new(16, 0xab),
    max_udp_payload_size: 1_472_u64,
    initial_max_data: 1_048_576_u64,
    initial_max_stream_data_bidi_local: 1_u64,
    initial_max_stream_data_bidi_remote: 2_u64,
    initial_max_stream_data_uni: 3_u64,
    initial_max_streams_bidi: 100_u64,
    initial_max_streams_uni: 3_u64,
    ack_delay_exponent: 10_u64,
    max_ack_delay_milliseconds: 50_u64,
    disables_active_migration: true,
    preferred_address: QUIC::PreferredAddress.new(Bytes[192, 0, 2, 1], 443_u16, Bytes.new(16, 0x20), 8443_u16,
      Bytes[9, 9, 9, 9], Bytes.new(16, 0x11)),
    active_connection_id_limit: 4_u64,
    initial_source_connection_id: Bytes[0x5e, 1],
    retry_source_connection_id: Bytes[7, 7],
    max_datagram_frame_size: 1_200_u64)
end

private def parameter(id : UInt64, value : Bytes) : Bytes
  io = IO::Memory.new
  QUIC::VariableLengthInteger.write(io, id)
  QUIC::VariableLengthInteger.write(io, value.size.to_u64)
  io.write(value)
  io.to_slice
end

private def with_source_id(*list_of_parameters : Bytes) : Bytes
  io = IO::Memory.new
  list_of_parameters.each { |bytes| io.write(bytes) }
  io.write(parameter(QUIC::TransportParameters::INITIAL_SOURCE_CONNECTION_ID, Bytes[1]))
  io.to_slice
end

private def expect_parameter_error(bytes : Bytes, sent_by : QUIC::Role = QUIC::Role::Client) : Nil
  error = expect_raises(QUIC::TransportError) { QUIC::TransportParameters.decode(bytes, sent_by: sent_by) }
  error.error_code.should eq QUIC::TransportErrorCode::TransportParameterError
end

describe Mica::QUIC::TransportParameters do
  it_satisfies "QUIC-9000-18-transport-parameters", "round-trips every parameter, max_datagram_frame_size included" do
    parameters = full_server_parameters
    bytes = parameters.encode
    decoded = QUIC::TransportParameters.decode(bytes, sent_by: QUIC::Role::Server)
    decoded.should eq parameters
    decoded.encode.should eq bytes
    minimal = QUIC::TransportParameters.new(initial_source_connection_id: Bytes.empty)
    QUIC::TransportParameters.decode(minimal.encode, sent_by: QUIC::Role::Client).should eq minimal
    minimal.max_udp_payload_size.should eq 65_527
    minimal.ack_delay_exponent.should eq 3
    minimal.max_ack_delay_milliseconds.should eq 25
    minimal.active_connection_id_limit.should eq 2
    minimal.max_datagram_frame_size.should be_nil
  end

  it_satisfies "QUIC-9000-18-transport-parameters", "ignores unknown and reserved parameter ids" do
    bytes = with_source_id(parameter(27_u64 + 31_u64 * 5, Bytes[1, 2, 3]), parameter(0x4000_u64, Bytes.empty))
    QUIC::TransportParameters.decode(bytes, sent_by: QUIC::Role::Client).initial_source_connection_id.should eq Bytes[1]
  end

  it_satisfies "QUIC-9000-18.2-duplicate", "rejects a parameter sent twice" do
    idle = parameter(QUIC::TransportParameters::MAX_IDLE_TIMEOUT, Bytes[0x10])
    expect_parameter_error(with_source_id(idle, idle))
    unknown = parameter(0x4000_u64, Bytes.empty)
    expect_parameter_error(with_source_id(unknown, unknown))
  end

  it_satisfies "QUIC-9000-18.2-server-only", "rejects server-only parameters from a client" do
    [{QUIC::TransportParameters::ORIGINAL_DESTINATION_CONNECTION_ID, Bytes[1]},
     {QUIC::TransportParameters::STATELESS_RESET_TOKEN, Bytes.new(16)},
     {QUIC::TransportParameters::PREFERRED_ADDRESS, Bytes.empty},
     {QUIC::TransportParameters::RETRY_SOURCE_CONNECTION_ID, Bytes[1]}].each do |(id, value)|
      expect_parameter_error(with_source_id(parameter(id, value)))
    end
    # A server must send original_destination_connection_id.
    expect_parameter_error(with_source_id(Bytes.empty), sent_by: QUIC::Role::Server)
  end

  it_satisfies "QUIC-9000-7.3-initial-source-connection-id", "rejects parameters without initial_source_connection_id" do
    expect_parameter_error(Bytes.empty)
    expect_parameter_error(parameter(QUIC::TransportParameters::MAX_IDLE_TIMEOUT, Bytes[0x10]))
  end

  it_satisfies "QUIC-9000-18.2-values", "rejects malformed and out-of-range values" do
    [
      parameter(QUIC::TransportParameters::MAX_UDP_PAYLOAD_SIZE, QUIC::VariableLengthInteger.encode(1_199_u64)),
      parameter(QUIC::TransportParameters::ACK_DELAY_EXPONENT, Bytes[21]),
      parameter(QUIC::TransportParameters::MAX_ACK_DELAY, QUIC::VariableLengthInteger.encode(16_384_u64)),
      parameter(QUIC::TransportParameters::ACTIVE_CONNECTION_ID_LIMIT, Bytes[1]),
      parameter(QUIC::TransportParameters::INITIAL_MAX_STREAMS_BIDI,
        QUIC::VariableLengthInteger.encode(QUIC::MAXIMUM_STREAM_COUNT + 1)),
      parameter(QUIC::TransportParameters::DISABLE_ACTIVE_MIGRATION, Bytes[0]),
      parameter(QUIC::TransportParameters::INITIAL_MAX_DATA, Bytes[0x10, 0x00]),
      parameter(QUIC::TransportParameters::INITIAL_MAX_DATA, Bytes[0x40]),
      parameter(QUIC::TransportParameters::INITIAL_MAX_DATA, Bytes.empty),
      parameter(QUIC::TransportParameters::INITIAL_SOURCE_CONNECTION_ID, Bytes.new(21)),
    ].each { |bad| expect_parameter_error(with_source_id(bad)) }
    expect_parameter_error(with_source_id(parameter(QUIC::TransportParameters::STATELESS_RESET_TOKEN, Bytes.new(15))),
      sent_by: QUIC::Role::Server)
    # A length that runs past the end.
    expect_parameter_error(Bytes[0x01, 0x05, 0x01])
    # A truncation of a full set either ends on a parameter boundary (and
    # decodes) or raises TRANSPORT_PARAMETER_ERROR, never an index error.
    bytes = full_server_parameters.encode
    (0...bytes.size).each do |cut|
      begin
        QUIC::TransportParameters.decode(bytes[0, cut], sent_by: QUIC::Role::Server)
      rescue error : QUIC::TransportError
        error.error_code.should eq QUIC::TransportErrorCode::TransportParameterError
      end
    end
  end
end
