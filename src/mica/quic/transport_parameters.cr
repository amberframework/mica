module Mica::QUIC
  # The server's preferred address (RFC 9000, section 18.2, parameter 0x0d).
  record PreferredAddress, ipv4_address : Bytes, ipv4_port : UInt16, ipv6_address : Bytes, ipv6_port : UInt16,
    connection_id : Bytes, stateless_reset_token : Bytes

  # The transport parameters one endpoint sends in the TLS
  # quic_transport_parameters extension (RFC 9000, section 18), plus
  # max_datagram_frame_size (RFC 9221, section 3). Each parameter missing
  # from the bytes takes the RFC's default.
  #
  # `encode` writes every parameter that is set and differs from its
  # default; `decode` reads them back and applies section 18.2's rules,
  # raising `TransportError` with TRANSPORT_PARAMETER_ERROR for a
  # duplicate, a malformed value, a server-only parameter from a client,
  # and a missing initial_source_connection_id (section 7.3). Parameters
  # with unknown ids, reserved ones included, are ignored.
  #
  # ```
  # parameters = Mica::QUIC::TransportParameters.new(initial_source_connection_id: local_connection_id, initial_max_data: 1_048_576_u64)
  # Mica::QUIC::TransportParameters.decode(parameters.encode, sent_by: Mica::QUIC::Role::Client) == parameters # => true
  # ```
  struct TransportParameters
    ORIGINAL_DESTINATION_CONNECTION_ID  = 0x00_u64
    MAX_IDLE_TIMEOUT                    = 0x01_u64
    STATELESS_RESET_TOKEN               = 0x02_u64
    MAX_UDP_PAYLOAD_SIZE                = 0x03_u64
    INITIAL_MAX_DATA                    = 0x04_u64
    INITIAL_MAX_STREAM_DATA_BIDI_LOCAL  = 0x05_u64
    INITIAL_MAX_STREAM_DATA_BIDI_REMOTE = 0x06_u64
    INITIAL_MAX_STREAM_DATA_UNI         = 0x07_u64
    INITIAL_MAX_STREAMS_BIDI            = 0x08_u64
    INITIAL_MAX_STREAMS_UNI             = 0x09_u64
    ACK_DELAY_EXPONENT                  = 0x0a_u64
    MAX_ACK_DELAY                       = 0x0b_u64
    DISABLE_ACTIVE_MIGRATION            = 0x0c_u64
    PREFERRED_ADDRESS                   = 0x0d_u64
    ACTIVE_CONNECTION_ID_LIMIT          = 0x0e_u64
    INITIAL_SOURCE_CONNECTION_ID        = 0x0f_u64
    RETRY_SOURCE_CONNECTION_ID          = 0x10_u64
    MAX_DATAGRAM_FRAME_SIZE             = 0x20_u64

    # The parameters only a server may send (section 18.2).
    LIST_OF_SERVER_ONLY_PARAMETER_IDS = [ORIGINAL_DESTINATION_CONNECTION_ID, STATELESS_RESET_TOKEN, PREFERRED_ADDRESS,
                                         RETRY_SOURCE_CONNECTION_ID]

    DEFAULT_MAX_UDP_PAYLOAD_SIZE       = 65_527_u64
    DEFAULT_ACK_DELAY_EXPONENT         =      3_u64
    DEFAULT_MAX_ACK_DELAY_MILLISECONDS =     25_u64
    DEFAULT_ACTIVE_CONNECTION_ID_LIMIT =      2_u64

    getter original_destination_connection_id : Bytes?
    # 0 means no idle timeout from this endpoint.
    getter max_idle_timeout_milliseconds : UInt64
    getter stateless_reset_token : Bytes?
    getter max_udp_payload_size : UInt64
    getter initial_max_data : UInt64
    getter initial_max_stream_data_bidi_local : UInt64
    getter initial_max_stream_data_bidi_remote : UInt64
    getter initial_max_stream_data_uni : UInt64
    getter initial_max_streams_bidi : UInt64
    getter initial_max_streams_uni : UInt64
    getter ack_delay_exponent : UInt64
    getter max_ack_delay_milliseconds : UInt64
    getter? disables_active_migration : Bool
    getter preferred_address : PreferredAddress?
    getter active_connection_id_limit : UInt64
    getter initial_source_connection_id : Bytes?
    getter retry_source_connection_id : Bytes?
    # nil when the endpoint does not take DATAGRAM frames (RFC 9221).
    getter max_datagram_frame_size : UInt64?

    def initialize(*, @original_destination_connection_id : Bytes? = nil, @max_idle_timeout_milliseconds : UInt64 = 0_u64,
                   @stateless_reset_token : Bytes? = nil, @max_udp_payload_size : UInt64 = DEFAULT_MAX_UDP_PAYLOAD_SIZE,
                   @initial_max_data : UInt64 = 0_u64, @initial_max_stream_data_bidi_local : UInt64 = 0_u64,
                   @initial_max_stream_data_bidi_remote : UInt64 = 0_u64, @initial_max_stream_data_uni : UInt64 = 0_u64,
                   @initial_max_streams_bidi : UInt64 = 0_u64, @initial_max_streams_uni : UInt64 = 0_u64,
                   @ack_delay_exponent : UInt64 = DEFAULT_ACK_DELAY_EXPONENT,
                   @max_ack_delay_milliseconds : UInt64 = DEFAULT_MAX_ACK_DELAY_MILLISECONDS,
                   @disables_active_migration : Bool = false, @preferred_address : PreferredAddress? = nil,
                   @active_connection_id_limit : UInt64 = DEFAULT_ACTIVE_CONNECTION_ID_LIMIT,
                   @initial_source_connection_id : Bytes? = nil, @retry_source_connection_id : Bytes? = nil,
                   @max_datagram_frame_size : UInt64? = nil)
    end

    # Returns the parameters as the extension carries them.
    def encode : Bytes
      io = IO::Memory.new
      write_bytes_parameter(io, ORIGINAL_DESTINATION_CONNECTION_ID, @original_destination_connection_id)
      write_integer_parameter(io, MAX_IDLE_TIMEOUT, @max_idle_timeout_milliseconds, 0_u64)
      write_bytes_parameter(io, STATELESS_RESET_TOKEN, @stateless_reset_token)
      write_integer_parameter(io, MAX_UDP_PAYLOAD_SIZE, @max_udp_payload_size, DEFAULT_MAX_UDP_PAYLOAD_SIZE)
      write_integer_parameter(io, INITIAL_MAX_DATA, @initial_max_data, 0_u64)
      write_integer_parameter(io, INITIAL_MAX_STREAM_DATA_BIDI_LOCAL, @initial_max_stream_data_bidi_local, 0_u64)
      write_integer_parameter(io, INITIAL_MAX_STREAM_DATA_BIDI_REMOTE, @initial_max_stream_data_bidi_remote, 0_u64)
      write_integer_parameter(io, INITIAL_MAX_STREAM_DATA_UNI, @initial_max_stream_data_uni, 0_u64)
      write_integer_parameter(io, INITIAL_MAX_STREAMS_BIDI, @initial_max_streams_bidi, 0_u64)
      write_integer_parameter(io, INITIAL_MAX_STREAMS_UNI, @initial_max_streams_uni, 0_u64)
      write_integer_parameter(io, ACK_DELAY_EXPONENT, @ack_delay_exponent, DEFAULT_ACK_DELAY_EXPONENT)
      write_integer_parameter(io, MAX_ACK_DELAY, @max_ack_delay_milliseconds, DEFAULT_MAX_ACK_DELAY_MILLISECONDS)
      write_bytes_parameter(io, DISABLE_ACTIVE_MIGRATION, Bytes.empty) if @disables_active_migration
      if address = @preferred_address
        write_bytes_parameter(io, PREFERRED_ADDRESS, encode_preferred_address(address))
      end
      write_integer_parameter(io, ACTIVE_CONNECTION_ID_LIMIT, @active_connection_id_limit, DEFAULT_ACTIVE_CONNECTION_ID_LIMIT)
      write_bytes_parameter(io, INITIAL_SOURCE_CONNECTION_ID, @initial_source_connection_id)
      write_bytes_parameter(io, RETRY_SOURCE_CONNECTION_ID, @retry_source_connection_id)
      if maximum = @max_datagram_frame_size
        write_bytes_parameter(io, MAX_DATAGRAM_FRAME_SIZE, VariableLengthInteger.encode(maximum))
      end
      io.to_slice
    end

    private def write_integer_parameter(io : IO, id : UInt64, value : UInt64, default : UInt64) : Nil
      write_bytes_parameter(io, id, VariableLengthInteger.encode(value)) unless value == default
    end

    private def write_bytes_parameter(io : IO, id : UInt64, value : Bytes?) : Nil
      return unless value
      VariableLengthInteger.write(io, id)
      VariableLengthInteger.write(io, value.size.to_u64)
      io.write(value)
    end

    private def encode_preferred_address(address : PreferredAddress) : Bytes
      io = IO::Memory.new
      io.write(address.ipv4_address)
      io.write_bytes(address.ipv4_port, IO::ByteFormat::BigEndian)
      io.write(address.ipv6_address)
      io.write_bytes(address.ipv6_port, IO::ByteFormat::BigEndian)
      io.write_byte(address.connection_id.size.to_u8)
      io.write(address.connection_id)
      io.write(address.stateless_reset_token)
      io.to_slice
    end

    # Decodes the parameters an endpoint of role *sent_by* sent.
    def self.decode(bytes : Bytes, *, sent_by : Role) : self
      ParameterDecoder.new(bytes, sent_by).decode
    end

    # :nodoc:
    class ParameterDecoder
      @original_destination_connection_id : Bytes? = nil
      @max_idle_timeout_milliseconds = 0_u64
      @stateless_reset_token : Bytes? = nil
      @max_udp_payload_size = DEFAULT_MAX_UDP_PAYLOAD_SIZE
      @initial_max_data = 0_u64
      @initial_max_stream_data_bidi_local = 0_u64
      @initial_max_stream_data_bidi_remote = 0_u64
      @initial_max_stream_data_uni = 0_u64
      @initial_max_streams_bidi = 0_u64
      @initial_max_streams_uni = 0_u64
      @ack_delay_exponent = DEFAULT_ACK_DELAY_EXPONENT
      @max_ack_delay_milliseconds = DEFAULT_MAX_ACK_DELAY_MILLISECONDS
      @disables_active_migration = false
      @preferred_address : PreferredAddress? = nil
      @active_connection_id_limit = DEFAULT_ACTIVE_CONNECTION_ID_LIMIT
      @initial_source_connection_id : Bytes? = nil
      @retry_source_connection_id : Bytes? = nil
      @max_datagram_frame_size : UInt64? = nil

      def initialize(bytes : Bytes, @sent_by : Role)
        @reader = PayloadReader.new(bytes, TransportErrorCode::TransportParameterError)
        @set_of_seen_ids = Set(UInt64).new
      end

      def decode : TransportParameters
        until @reader.at_end?
          id = @reader.read_variable_length_integer
          value = @reader.read_bytes(@reader.read_length)
          fail("transport parameter 0x#{id.to_s(16)} appears twice") unless @set_of_seen_ids.add?(id)
          if @sent_by.client? && LIST_OF_SERVER_ONLY_PARAMETER_IDS.includes?(id)
            fail("a client sent the server-only transport parameter 0x#{id.to_s(16)}")
          end
          read_parameter(id, value)
        end
        fail("initial_source_connection_id is missing") unless @initial_source_connection_id
        if @sent_by.server? && !@original_destination_connection_id
          fail("original_destination_connection_id is missing")
        end
        TransportParameters.new(original_destination_connection_id: @original_destination_connection_id,
          max_idle_timeout_milliseconds: @max_idle_timeout_milliseconds,
          stateless_reset_token: @stateless_reset_token, max_udp_payload_size: @max_udp_payload_size,
          initial_max_data: @initial_max_data,
          initial_max_stream_data_bidi_local: @initial_max_stream_data_bidi_local,
          initial_max_stream_data_bidi_remote: @initial_max_stream_data_bidi_remote,
          initial_max_stream_data_uni: @initial_max_stream_data_uni,
          initial_max_streams_bidi: @initial_max_streams_bidi, initial_max_streams_uni: @initial_max_streams_uni,
          ack_delay_exponent: @ack_delay_exponent, max_ack_delay_milliseconds: @max_ack_delay_milliseconds,
          disables_active_migration: @disables_active_migration, preferred_address: @preferred_address,
          active_connection_id_limit: @active_connection_id_limit,
          initial_source_connection_id: @initial_source_connection_id,
          retry_source_connection_id: @retry_source_connection_id,
          max_datagram_frame_size: @max_datagram_frame_size)
      end

      private def read_parameter(id : UInt64, value : Bytes) : Nil
        case id
        when ORIGINAL_DESTINATION_CONNECTION_ID then @original_destination_connection_id = connection_id(id, value)
        when MAX_IDLE_TIMEOUT                   then @max_idle_timeout_milliseconds = integer(id, value)
        when STATELESS_RESET_TOKEN
          fail("stateless_reset_token is not 16 bytes") unless value.size == 16
          @stateless_reset_token = value
        when MAX_UDP_PAYLOAD_SIZE
          @max_udp_payload_size = integer(id, value)
          fail("max_udp_payload_size is below 1200") if @max_udp_payload_size < MINIMUM_INITIAL_DATAGRAM_BYTESIZE
        when INITIAL_MAX_DATA                    then @initial_max_data = integer(id, value)
        when INITIAL_MAX_STREAM_DATA_BIDI_LOCAL  then @initial_max_stream_data_bidi_local = integer(id, value)
        when INITIAL_MAX_STREAM_DATA_BIDI_REMOTE then @initial_max_stream_data_bidi_remote = integer(id, value)
        when INITIAL_MAX_STREAM_DATA_UNI         then @initial_max_stream_data_uni = integer(id, value)
        when INITIAL_MAX_STREAMS_BIDI            then @initial_max_streams_bidi = stream_count(id, value)
        when INITIAL_MAX_STREAMS_UNI             then @initial_max_streams_uni = stream_count(id, value)
        when ACK_DELAY_EXPONENT
          @ack_delay_exponent = integer(id, value)
          fail("ack_delay_exponent is above 20") if @ack_delay_exponent > 20
        when MAX_ACK_DELAY
          @max_ack_delay_milliseconds = integer(id, value)
          fail("max_ack_delay is 2^14 or more") if @max_ack_delay_milliseconds >= (1_u64 << 14)
        when DISABLE_ACTIVE_MIGRATION
          fail("disable_active_migration carries a value") unless value.empty?
          @disables_active_migration = true
        when PREFERRED_ADDRESS then @preferred_address = preferred_address(value)
        when ACTIVE_CONNECTION_ID_LIMIT
          @active_connection_id_limit = integer(id, value)
          fail("active_connection_id_limit is below 2") if @active_connection_id_limit < 2
        when INITIAL_SOURCE_CONNECTION_ID then @initial_source_connection_id = connection_id(id, value)
        when RETRY_SOURCE_CONNECTION_ID   then @retry_source_connection_id = connection_id(id, value)
        when MAX_DATAGRAM_FRAME_SIZE      then @max_datagram_frame_size = integer(id, value)
        else
          # Unknown and reserved (31 * N + 27) ids are ignored (section 18.1).
        end
      end

      private def integer(id : UInt64, value : Bytes) : UInt64
        reader = PayloadReader.new(value, TransportErrorCode::TransportParameterError)
        integer = reader.read_variable_length_integer
        fail("transport parameter 0x#{id.to_s(16)} has bytes after its integer") unless reader.at_end?
        integer
      end

      private def stream_count(id : UInt64, value : Bytes) : UInt64
        count = integer(id, value)
        fail("transport parameter 0x#{id.to_s(16)} allows more than 2^60 streams") if count > MAXIMUM_STREAM_COUNT
        count
      end

      private def connection_id(id : UInt64, value : Bytes) : Bytes
        if value.size > MAXIMUM_CONNECTION_ID_BYTESIZE
          fail("transport parameter 0x#{id.to_s(16)} holds a connection ID over 20 bytes")
        end
        value
      end

      private def preferred_address(value : Bytes) : PreferredAddress
        reader = PayloadReader.new(value, TransportErrorCode::TransportParameterError)
        ipv4_address = reader.read_bytes(4)
        ipv4_port = IO::ByteFormat::BigEndian.decode(UInt16, reader.read_bytes(2))
        ipv6_address = reader.read_bytes(16)
        ipv6_port = IO::ByteFormat::BigEndian.decode(UInt16, reader.read_bytes(2))
        connection_id_bytesize = reader.read_byte.to_i32
        unless 1 <= connection_id_bytesize <= MAXIMUM_CONNECTION_ID_BYTESIZE
          fail("preferred_address holds a connection ID of #{connection_id_bytesize} bytes")
        end
        connection_id = reader.read_bytes(connection_id_bytesize)
        stateless_reset_token = reader.read_bytes(16)
        fail("preferred_address has bytes after its reset token") unless reader.at_end?
        PreferredAddress.new(ipv4_address, ipv4_port, ipv6_address, ipv6_port, connection_id, stateless_reset_token)
      end

      private def fail(detail : String) : NoReturn
        raise TransportError.new(detail, TransportErrorCode::TransportParameterError)
      end
    end
  end
end
