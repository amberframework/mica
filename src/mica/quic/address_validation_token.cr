module Mica::QUIC
  # The two kinds of address-validation token (RFC 9000, section 8.1):
  # one a server puts in a Retry packet, and one it sends in a NEW_TOKEN
  # frame for a later connection.
  enum AddressValidationTokenKind : UInt8
    Retry    = 1
    NewToken = 2
  end

  # The plaintext of an address-validation token, which `ServerEndpoint`
  # hands to `EndpointSecrets#seal_token` (RFC 9000, section 8.1). It names
  # its kind, the client's IP address and the wall-clock time it was
  # issued; a Retry token also carries the Destination Connection ID of the
  # client's first Initial and the Source Connection ID of the Retry, which
  # the connection needs for its transport parameters (section 7.3).
  #
  # A Retry token is valid for `RETRY_TOKEN_LIFETIME` and a NEW_TOKEN token
  # for `NEW_TOKEN_LIFETIME`; a token presented from another IP address,
  # issued in the future, or past its lifetime is invalid. Issue times are
  # wall-clock `Time`, because tokens outlive the process and its monotonic
  # clock. The port is not bound: a NAT may move the client to a new port
  # between connections.
  #
  # Encoding: the kind byte; the address length (4 or 16) and address; the
  # issue time as signed 64-bit big-endian Unix milliseconds; for a Retry
  # token, the original Destination Connection ID (8 to 20 bytes) and the
  # Retry Source Connection ID (1 to 20 bytes), each after a length byte.
  # `decode` accepts exactly this and nothing else.
  #
  # ```
  # token = Mica::QUIC::AddressValidationToken.for_new_token(client_ip_address_bytes: Bytes[192, 0, 2, 1], issued_at: Time.utc)
  # Mica::QUIC::AddressValidationToken.decode(token.encode) == token # => true
  # ```
  struct AddressValidationToken
    # How long a Retry token is accepted: long enough for one round trip,
    # short enough that a captured token is soon useless.
    RETRY_TOKEN_LIFETIME = 10.seconds
    # How long a NEW_TOKEN token is accepted.
    NEW_TOKEN_LIFETIME = 24.hours

    getter token_kind : AddressValidationTokenKind
    getter client_ip_address_bytes : Bytes
    getter issued_at : Time
    # Empty in a NEW_TOKEN token.
    getter original_destination_connection_id : Bytes
    # Empty in a NEW_TOKEN token.
    getter retry_source_connection_id : Bytes

    private def initialize(@token_kind : AddressValidationTokenKind, @client_ip_address_bytes : Bytes, @issued_at : Time,
                           @original_destination_connection_id : Bytes, @retry_source_connection_id : Bytes)
    end

    # Returns the token a Retry carries.
    def self.for_retry(*, client_ip_address_bytes : Bytes, issued_at : Time, original_destination_connection_id : Bytes,
                       retry_source_connection_id : Bytes) : self
      check_ip_address_bytesize(client_ip_address_bytes.size)
      unless MINIMUM_ORIGINAL_DESTINATION_CONNECTION_ID_BYTESIZE <= original_destination_connection_id.size <= MAXIMUM_CONNECTION_ID_BYTESIZE
        raise ArgumentError.new("an original Destination Connection ID is 8 to 20 bytes")
      end
      unless 1 <= retry_source_connection_id.size <= MAXIMUM_CONNECTION_ID_BYTESIZE
        raise ArgumentError.new("a Retry Source Connection ID is 1 to 20 bytes")
      end
      new(AddressValidationTokenKind::Retry, client_ip_address_bytes.dup, issued_at,
        original_destination_connection_id.dup, retry_source_connection_id.dup)
    end

    # Returns the token a NEW_TOKEN frame carries.
    def self.for_new_token(*, client_ip_address_bytes : Bytes, issued_at : Time) : self
      check_ip_address_bytesize(client_ip_address_bytes.size)
      new(AddressValidationTokenKind::NewToken, client_ip_address_bytes.dup, issued_at, Bytes.empty, Bytes.empty)
    end

    private def self.check_ip_address_bytesize(bytesize : Int32) : Nil
      raise ArgumentError.new("an IP address is 4 or 16 bytes, not #{bytesize}") unless bytesize == 4 || bytesize == 16
    end

    # Returns how long tokens of this kind are accepted.
    def lifetime : Time::Span
      @token_kind.retry? ? RETRY_TOKEN_LIFETIME : NEW_TOKEN_LIFETIME
    end

    # Returns true when this token, presented from *client_ip_address_bytes*
    # at *now*, names that address and is no older than its lifetime.
    def valid_for_client_at?(client_ip_address_bytes : Bytes, now : Time) : Bool
      return false unless client_ip_address_bytes == @client_ip_address_bytes
      age = now - @issued_at
      !age.negative? && age <= lifetime
    end

    # Returns the token's plaintext bytes.
    def encode : Bytes
      io = IO::Memory.new
      io.write_byte(@token_kind.value)
      io.write_byte(@client_ip_address_bytes.size.to_u8)
      io.write(@client_ip_address_bytes)
      io.write_bytes(@issued_at.to_unix_ms, IO::ByteFormat::BigEndian)
      if @token_kind.retry?
        io.write_byte(@original_destination_connection_id.size.to_u8)
        io.write(@original_destination_connection_id)
        io.write_byte(@retry_source_connection_id.size.to_u8)
        io.write(@retry_source_connection_id)
      end
      io.to_slice
    end

    # Returns the token *bytes* encode, or nil when they are not exactly one
    # well-formed token.
    def self.decode(bytes : Bytes) : self?
      reader = TokenReader.new(bytes)
      token_kind = AddressValidationTokenKind.from_value?(reader.read_byte || return nil)
      return nil unless token_kind
      address_bytesize = reader.read_byte || return nil
      return nil unless address_bytesize == 4 || address_bytesize == 16
      client_ip_address_bytes = reader.read_bytes(address_bytesize.to_i32) || return nil
      issued_at_bytes = reader.read_bytes(8) || return nil
      issued_at_unix_milliseconds = IO::ByteFormat::BigEndian.decode(Int64, issued_at_bytes)
      issued_at = Time.unix_ms(issued_at_unix_milliseconds)
      if token_kind.retry?
        original_destination_connection_id = reader.read_connection_id(MINIMUM_ORIGINAL_DESTINATION_CONNECTION_ID_BYTESIZE) || return nil
        retry_source_connection_id = reader.read_connection_id(1) || return nil
        return nil unless reader.at_end?
        new(token_kind, client_ip_address_bytes.dup, issued_at, original_destination_connection_id.dup,
          retry_source_connection_id.dup)
      else
        return nil unless reader.at_end?
        new(token_kind, client_ip_address_bytes.dup, issued_at, Bytes.empty, Bytes.empty)
      end
    rescue ArgumentError | OverflowError
      # Time.unix_ms raises for a time outside Time's range.
      nil
    end

    def ==(other : AddressValidationToken) : Bool
      @token_kind == other.token_kind && @client_ip_address_bytes == other.client_ip_address_bytes &&
        @issued_at == other.issued_at && @original_destination_connection_id == other.original_destination_connection_id &&
        @retry_source_connection_id == other.retry_source_connection_id
    end

    # :nodoc:
    # Reads bounded fields and returns nil, never raises, when the bytes run
    # out.
    struct TokenReader
      def initialize(@bytes : Bytes)
        @position = 0
      end

      def at_end? : Bool
        @position == @bytes.size
      end

      def read_byte : UInt8?
        return nil if @position >= @bytes.size
        byte = @bytes[@position]
        @position += 1
        byte
      end

      def read_bytes(count : Int32) : Bytes?
        return nil if count > @bytes.size - @position
        slice = @bytes[@position, count]
        @position += count
        slice
      end

      def read_connection_id(minimum_bytesize : Int32) : Bytes?
        bytesize = read_byte || return nil
        return nil unless minimum_bytesize <= bytesize <= MAXIMUM_CONNECTION_ID_BYTESIZE
        read_bytes(bytesize.to_i32)
      end
    end
  end
end
