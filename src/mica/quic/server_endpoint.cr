module Mica::QUIC
  # The server side of a UDP port, sans-IO: it routes each datagram to its
  # connection by Destination Connection ID and answers, without any
  # connection state, the packets no connection takes (RFC 9000, sections
  # 5.2, 6, 8.1 and 10.3).
  #
  # What `receive_datagram` does with a datagram:
  #
  # - a long-header packet of a version other than 1: a Version
  #   Negotiation packet when the datagram is at least 1,200 bytes,
  #   otherwise nothing (sections 5.2.2 and 6.1);
  # - a packet whose Destination Connection ID is routed: it goes to that
  #   `ServerConnection#receive_datagram`. The Destination Connection ID of
  #   a client's first Initial stays routed until the handshake completes,
  #   so a resent first Initial never starts a second connection (section
  #   7.2);
  # - a client Initial for an unknown Destination Connection ID, in a
  #   datagram of at least 1,200 bytes with a Destination Connection ID of
  #   at least 8 bytes: its token is checked (section 8.1.3). A valid
  #   Retry token starts the connection with its address validated and
  #   original_destination_connection_id and retry_source_connection_id set
  #   (section 7.3); an invalid Retry token is answered with CONNECTION_CLOSE
  #   carrying INVALID_TOKEN and no connection (section 8.1.2); a valid
  #   NEW_TOKEN token validates the address; any other token is ignored.
  #   Without a validated address, when `retry_policy` asks for validation,
  #   the client gets a Retry and no connection; otherwise the connection
  #   factory starts the connection;
  # - a short-header packet whose connection ID is not routed: a stateless
  #   reset smaller than it, or nothing when it is 21 bytes or less
  #   (section 10.3.3);
  # - anything else: nothing.
  #
  # Connectionless packets come out of `each_datagram_to_send`; each
  # connection's own datagrams come out of its `each_datagram_to_send`.
  #
  # ```
  # endpoint = Mica::QUIC::ServerEndpoint.new(endpoint_secrets: secrets, initial_keys_provider: provider,
  #   retry_policy: Mica::QUIC::RetryPolicy.always) do |request|
  #   request.start_server_connection(limits: Mica::QUIC::ConnectionLimits::PUBLIC_SERVER,
  #     initial_keys_provider: provider) { |local_transport_parameters| driver_for(local_transport_parameters) }
  # end
  # connection = endpoint.receive_datagram(bytes, peer_address, now, Time.utc)
  # endpoint.each_datagram_to_send(now) { |datagram, peer_address| socket.send(datagram, to: peer_address) }
  # ```
  class ServerEndpoint
    # The connection ID length this endpoint issues. At least 8 bytes, so
    # a Retry's Source Connection ID can serve as the client's next
    # Destination Connection ID (RFC 9000, section 7.2).
    getter local_connection_id_bytesize : Int32
    getter limits : EndpointLimits
    property retry_policy : RetryPolicy

    @endpoint_secrets : EndpointSecrets
    @initial_keys_provider : InitialKeysProvider
    @random : Random
    @connection_factory : NewConnectionRequest -> ServerConnection
    @route_by_connection_id = {} of Bytes => ConnectionRoute
    @route_by_connection = {} of ServerConnection => ConnectionRoute
    @queue_of_endpoint_datagrams = Deque({Bytes, PeerAddress}).new

    # *endpoint_secrets* seals tokens and gives reset tokens and Retry
    # integrity tags; *initial_keys_provider* seals the INVALID_TOKEN close
    # with the client's Initial keys. The block starts a connection from a
    # `NewConnectionRequest` (usually with
    # `NewConnectionRequest#start_server_connection`); a
    # `MalformedPacketError` it raises drops the datagram. *random* gives
    # connection IDs and the unpredictable bits of resets and greasing.
    def initialize(*, endpoint_secrets : EndpointSecrets, initial_keys_provider : InitialKeysProvider,
                   @local_connection_id_bytesize : Int32 = 8, @limits : EndpointLimits = EndpointLimits::PUBLIC_SERVER,
                   @retry_policy : RetryPolicy = RetryPolicy.never, random : Random = Random::Secure,
                   &connection_factory : NewConnectionRequest -> ServerConnection)
      unless MINIMUM_ORIGINAL_DESTINATION_CONNECTION_ID_BYTESIZE <= @local_connection_id_bytesize <= MAXIMUM_CONNECTION_ID_BYTESIZE
        raise ArgumentError.new("a server endpoint's connection IDs are 8 to 20 bytes")
      end
      @endpoint_secrets = endpoint_secrets
      @initial_keys_provider = initial_keys_provider
      @random = random
      @connection_factory = connection_factory
    end

    # Takes one datagram from *peer_address* and returns the connection it
    # went to (a new one included), nil when the endpoint answered or
    # dropped it. *now* is the monotonic clock the connections use;
    # *wall_clock_time* dates and checks tokens, which outlive the process.
    def receive_datagram(bytes : Bytes, peer_address : PeerAddress, now : Time::Span, wall_clock_time : Time) : ServerConnection?
      return nil if bytes.empty?
      if bytes[0].bit(7) == 1
        receive_long_header_datagram(bytes, peer_address, now, wall_clock_time)
      else
        receive_short_header_datagram(bytes, peer_address, now)
      end
    end

    # Yields each connectionless datagram waiting to be sent with the
    # address it goes to, at most `EndpointLimits#max_endpoint_datagrams_per_send_call`
    # of them, then returns. *now* matches `ServerConnection#each_datagram_to_send`;
    # connectionless packets are not paced, so it does not change what is sent.
    def each_datagram_to_send(now : Time::Span, & : Bytes, PeerAddress ->) : Nil
      @limits.max_endpoint_datagrams_per_send_call.times do
        entry = @queue_of_endpoint_datagrams.shift?
        break unless entry
        datagram, peer_address = entry
        yield datagram, peer_address
      end
    end

    # Returns true while connectionless datagrams wait to be sent.
    def has_endpoint_datagrams_to_send? : Bool
      !@queue_of_endpoint_datagrams.empty?
    end

    # Returns the connection *connection_id* routes to, nil when none.
    def connection_for(connection_id : Bytes) : ServerConnection?
      @route_by_connection_id[connection_id]?.try(&.connection)
    end

    # Returns the address *connection*'s first datagram came from, nil for
    # a connection this endpoint does not route.
    def peer_address_for(connection : ServerConnection) : PeerAddress?
      @route_by_connection[connection]?.try(&.peer_address)
    end

    # Returns the number of connections routed.
    def connection_count : Int32
      @route_by_connection.size
    end

    # Yields every connection routed.
    def each_connection(& : ServerConnection ->) : Nil
      @route_by_connection.each_key { |connection| yield connection }
    end

    # Routes *connection_id* to *connection* (for a connection ID the
    # connection issued in NEW_CONNECTION_ID). Raises `ArgumentError` when
    # the ID is not `local_connection_id_bytesize` bytes, the connection is
    # not routed here, or the ID already routes elsewhere.
    def register_connection_id(connection_id : Bytes, connection : ServerConnection) : Nil
      unless connection_id.size == @local_connection_id_bytesize
        raise ArgumentError.new("this endpoint's connection IDs are #{@local_connection_id_bytesize} bytes")
      end
      route = @route_by_connection[connection]? || raise ArgumentError.new("the connection is not routed by this endpoint")
      if existing_route = @route_by_connection_id[connection_id]?
        return if existing_route.same?(route)
        raise ArgumentError.new("the connection ID already routes to another connection")
      end
      routed_connection_id = connection_id.dup
      @route_by_connection_id[routed_connection_id] = route
      route.list_of_connection_ids << routed_connection_id
    end

    # Stops routing *connection_id* (a connection ID the peer retired).
    def retire_connection_id(connection_id : Bytes) : Nil
      route = @route_by_connection_id.delete(connection_id)
      return unless route
      route.list_of_connection_ids.reject! { |routed_connection_id| routed_connection_id == connection_id }
    end

    # Stops routing every connection that has closed and returns them.
    def forget_closed_connections : Array(ServerConnection)
      list_of_closed_connections = @route_by_connection.keys.select(&.closed?)
      list_of_closed_connections.each { |connection| forget_connection(connection) }
      list_of_closed_connections
    end

    private def forget_connection(connection : ServerConnection) : Nil
      route = @route_by_connection.delete(connection)
      return unless route
      route.list_of_connection_ids.each { |connection_id| @route_by_connection_id.delete(connection_id) }
      route.list_of_connection_ids.clear
    end

    private def receive_long_header_datagram(bytes : Bytes, peer_address : PeerAddress, now : Time::Span,
                                             wall_clock_time : Time) : ServerConnection?
      packet = begin
        PacketHeader.parse(bytes, short_header_connection_id_bytesize: @local_connection_id_bytesize)
      rescue MalformedPacketError
        return nil
      end
      header = packet.header
      if header.packet_type.unsupported_version?
        answer_with_version_negotiation(header, bytes.size, peer_address)
        return nil
      end
      if route = @route_by_connection_id[header.destination_connection_id]?
        return deliver_to_connection(route, bytes, now)
      end
      return nil unless header.packet_type.initial?
      start_connection_for_client_initial(header, bytes, peer_address, now, wall_clock_time)
    end

    private def receive_short_header_datagram(bytes : Bytes, peer_address : PeerAddress, now : Time::Span) : ServerConnection?
      return nil if bytes.size < 1 + @local_connection_id_bytesize
      destination_connection_id = bytes[1, @local_connection_id_bytesize]
      if route = @route_by_connection_id[destination_connection_id]?
        return deliver_to_connection(route, bytes, now)
      end
      answer_with_stateless_reset(destination_connection_id, bytes.size, peer_address)
      nil
    end

    private def deliver_to_connection(route : ConnectionRoute, bytes : Bytes, now : Time::Span) : ServerConnection
      connection = route.connection
      connection.receive_datagram(bytes, now)
      # RFC 9000, section 7.2: the client's original Destination Connection
      # ID routes only until the handshake completes.
      forget_original_destination_route(route) if connection.handshake_complete?
      connection
    end

    private def forget_original_destination_route(route : ConnectionRoute) : Nil
      original_destination_connection_id = route.original_destination_connection_id
      return unless original_destination_connection_id
      route.original_destination_connection_id = nil
      retire_connection_id(original_destination_connection_id)
    end

    # RFC 9000, sections 5.2.2 and 6.1: Version Negotiation answers only a
    # datagram large enough to have been a client's first Initial, so it
    # never amplifies.
    private def answer_with_version_negotiation(header : PacketHeader, datagram_bytesize : Int32,
                                                peer_address : PeerAddress) : Nil
      return if datagram_bytesize < MINIMUM_INITIAL_DATAGRAM_BYTESIZE
      packet = EndpointPacketBuilder.version_negotiation_packet(
        client_destination_connection_id: header.destination_connection_id,
        client_source_connection_id: header.source_connection_id, random: @random)
      queue_endpoint_datagram(packet, peer_address)
    end

    private def answer_with_stateless_reset(destination_connection_id : Bytes, datagram_bytesize : Int32,
                                            peer_address : PeerAddress) : Nil
      reset_token = @endpoint_secrets.stateless_reset_token(destination_connection_id)
      packet = EndpointPacketBuilder.stateless_reset_packet(triggering_packet_bytesize: datagram_bytesize,
        stateless_reset_token: reset_token, random: @random)
      queue_endpoint_datagram(packet, peer_address) if packet
    end

    private def start_connection_for_client_initial(header : PacketHeader, bytes : Bytes, peer_address : PeerAddress,
                                                    now : Time::Span, wall_clock_time : Time) : ServerConnection?
      # RFC 9000, section 14.1: an Initial in a datagram under 1,200 bytes
      # is discarded; section 7.2: so is a first Initial whose Destination
      # Connection ID is under 8 bytes.
      return nil if bytes.size < MINIMUM_INITIAL_DATAGRAM_BYTESIZE
      return nil if header.destination_connection_id.size < MINIMUM_ORIGINAL_DESTINATION_CONNECTION_ID_BYTESIZE
      return nil if @route_by_connection.size >= @limits.max_connections
      token_outcome = check_token(header, peer_address, wall_clock_time)
      if token_outcome.is_an_invalid_retry_token?
        answer_with_invalid_token_close(header, peer_address)
        return nil
      end
      retry_token = token_outcome.valid_retry_token
      address_validated = token_outcome.validates_the_address?
      if !address_validated && @retry_policy.requires_address_validation?(peer_address, now)
        answer_with_retry(header, peer_address, wall_clock_time)
        return nil
      end
      local_connection_id = retry_token ? retry_token.retry_source_connection_id : unused_connection_id
      request = NewConnectionRequest.new(first_datagram: bytes, peer_address: peer_address, now: now,
        local_connection_id: local_connection_id,
        original_destination_connection_id: retry_token.try(&.original_destination_connection_id),
        retry_source_connection_id: retry_token.try(&.retry_source_connection_id),
        address_validated: address_validated, endpoint_secrets: @endpoint_secrets)
      connection = begin
        @connection_factory.call(request)
      rescue MalformedPacketError
        return nil
      end
      route_new_connection(connection, peer_address, local_connection_id,
        retry_token ? nil : header.destination_connection_id)
      forget_original_destination_route(@route_by_connection[connection]) if connection.handshake_complete?
      connection
    end

    private def route_new_connection(connection : ServerConnection, peer_address : PeerAddress, local_connection_id : Bytes,
                                     original_destination_connection_id : Bytes?) : Nil
      route = ConnectionRoute.new(connection, peer_address)
      @route_by_connection[connection] = route
      register_connection_id(local_connection_id, connection)
      if original_destination_connection_id
        # The client's own Destination Connection ID may be of any length
        # from 8 to 20 bytes, so it is routed without the length check.
        routed_connection_id = original_destination_connection_id.dup
        unless @route_by_connection_id.has_key?(routed_connection_id)
          @route_by_connection_id[routed_connection_id] = route
          route.list_of_connection_ids << routed_connection_id
          route.original_destination_connection_id = routed_connection_id
        end
      end
    end

    # RFC 9000, section 8.1.3: a token that cannot be opened or decoded was
    # not issued here (or no longer can be checked) and is ignored; a NEW_TOKEN
    # token that does not validate is ignored too; a Retry token that does
    # not validate is invalid.
    private def check_token(header : PacketHeader, peer_address : PeerAddress, wall_clock_time : Time) : TokenOutcome
      return TokenOutcome.new if header.token.empty?
      plaintext = @endpoint_secrets.open_token(header.token)
      return TokenOutcome.new unless plaintext
      token = AddressValidationToken.decode(plaintext)
      return TokenOutcome.new unless token
      is_the_token_valid = token.valid_for_client_at?(peer_address.ip_address_bytes, wall_clock_time)
      if token.token_kind.retry?
        # A Retry token is good only in the Initial that answers its Retry,
        # which carries the Retry's Source Connection ID (section 17.2.5.2).
        if is_the_token_valid && token.retry_source_connection_id == header.destination_connection_id
          TokenOutcome.new(valid_retry_token: token)
        else
          TokenOutcome.new(is_an_invalid_retry_token: true)
        end
      else
        TokenOutcome.new(validates_the_address: is_the_token_valid)
      end
    end

    private def answer_with_retry(header : PacketHeader, peer_address : PeerAddress, wall_clock_time : Time) : Nil
      retry_source_connection_id = unused_connection_id
      token = AddressValidationToken.for_retry(client_ip_address_bytes: peer_address.ip_address_bytes,
        issued_at: wall_clock_time, original_destination_connection_id: header.destination_connection_id,
        retry_source_connection_id: retry_source_connection_id)
      packet = EndpointPacketBuilder.retry_packet(client_source_connection_id: header.source_connection_id,
        retry_source_connection_id: retry_source_connection_id, token: @endpoint_secrets.seal_token(token.encode),
        original_destination_connection_id: header.destination_connection_id, endpoint_secrets: @endpoint_secrets,
        unused_bits: @random.rand(0x10).to_u8)
      queue_endpoint_datagram(packet, peer_address)
    end

    # RFC 9000, section 8.1.2: a client whose Retry token is invalid will
    # not take another Retry, so the server closes at once with
    # INVALID_TOKEN, sealed with the client's Initial keys; it keeps no
    # state, so there is no closing period.
    private def answer_with_invalid_token_close(header : PacketHeader, peer_address : PeerAddress) : Nil
      initial_keys = @initial_keys_provider.initial_keys_for(header.destination_connection_id)
      packet = EndpointPacketBuilder.initial_connection_close_packet(
        client_source_connection_id: header.source_connection_id, server_source_connection_id: unused_connection_id,
        write_protector: initial_keys.write_protector, error_code: TransportErrorCode::InvalidToken,
        reason_phrase: "invalid Retry token")
      queue_endpoint_datagram(packet, peer_address)
    end

    private def queue_endpoint_datagram(datagram : Bytes, peer_address : PeerAddress) : Nil
      return if @queue_of_endpoint_datagrams.size >= @limits.max_queued_endpoint_datagrams
      @queue_of_endpoint_datagrams << {datagram, peer_address}
    end

    private def unused_connection_id : Bytes
      loop do
        connection_id = @random.random_bytes(@local_connection_id_bytesize)
        return connection_id unless @route_by_connection_id.has_key?(connection_id)
      end
    end

    # :nodoc:
    # One routed connection: where its first datagram came from and every
    # connection ID that routes to it.
    class ConnectionRoute
      getter connection : ServerConnection
      getter peer_address : PeerAddress
      getter list_of_connection_ids = [] of Bytes
      # The client's original Destination Connection ID while it is still
      # routed.
      property original_destination_connection_id : Bytes? = nil

      def initialize(@connection : ServerConnection, @peer_address : PeerAddress)
      end
    end

    # :nodoc:
    # What the token of a client Initial established.
    record TokenOutcome, valid_retry_token : AddressValidationToken? = nil, is_an_invalid_retry_token : Bool = false,
      validates_the_address : Bool = false do
      def is_an_invalid_retry_token? : Bool
        @is_an_invalid_retry_token
      end

      def validates_the_address? : Bool
        @validates_the_address || !@valid_retry_token.nil?
      end
    end
  end
end
