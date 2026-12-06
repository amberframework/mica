require "socket"
require "json"
require "./beryl_crypto_adapter"

# A one-port QUIC server for interop runs (card H3-1). It accepts QUIC v1
# connections over UDP, completes the TLS 1.3 handshake with Beryl, and
# writes one JSON line per datagram and per connection event, so a run's
# log shows every step of the handshake from the server's side.
#
# Since card H3-3 it echoes every client bidirectional stream: each byte
# received is written back on the same stream, and the client's FIN ends
# the echo. The receive windows (`ECHO_LIMITS`) let 64 parallel streams
# carrying 100 MB in total run without waiting for credit.
#
# Usage: quic_interop_server PORT CERTIFICATE_CHAIN_PEM PRIVATE_KEY_PEM LOG_PATH SECONDS_TO_RUN
module QuicInterop
  LOCAL_CONNECTION_ID_BYTESIZE = 8

  # INTERNAL_SERVER's bounds with echo-sized windows: a 32 MiB connection
  # window and 2 MiB per stream (the done-test needs at least 16 MiB and
  # 1 MiB), 128 client bidirectional streams, and sent-packet records for a
  # full window in flight.
  ECHO_LIMITS = Mica::QUIC::ConnectionLimits.new(max_crypto_buffer_bytes: 65_536, max_idle_timeout: 30.seconds,
    handshake_timeout: 10.seconds, max_ack_ranges: 64, max_buffered_early_one_rtt_packets: 16,
    initial_max_data: 33_554_432_u64, initial_max_stream_data: 2_097_152_u64, initial_max_streams_bidi: 128_u64,
    initial_max_streams_uni: 16_u64, max_datagram_frame_size: 1_200, active_connection_id_limit: 4,
    max_udp_payload_size: 1_472, max_sent_packet_records: 32_768, max_stream_reassembly_gaps: 256)

  class InteropServer
    @list_of_connections_by_connection_id = {} of Bytes => Mica::QUIC::ServerConnection
    @peer_address_by_connection = {} of UInt64 => Socket::IPAddress
    @started_at : Time::Instant

    def initialize(@socket : UDPSocket, @tls_context : Beryl::TLS::Context::Server, @log : IO, @seconds_to_run : Int32)
      @started_at = Time.instant
      @receive_buffer = Bytes.new(65_535)
    end

    def perform : Nil
      deadline_to_stop = @started_at + @seconds_to_run.seconds
      while Time.instant < deadline_to_stop
        @socket.read_timeout = time_until_next_wakeup(deadline_to_stop)
        begin
          bytesize, peer_address = @socket.receive(@receive_buffer)
          receive_datagram(@receive_buffer[0, bytesize].dup, peer_address)
        rescue IO::TimeoutError
        end
        handle_every_deadline
        send_every_waiting_datagram
      end
      write_log_line({"event" => "server_stopped", "after_seconds" => @seconds_to_run.to_s})
    end

    private def now : Time::Span
      Time.instant - @started_at
    end

    private def time_until_next_wakeup(deadline_to_stop : Time::Instant) : Time::Span
      earliest = deadline_to_stop - Time.instant
      every_connection.each do |connection|
        if connection_deadline = connection.next_deadline
          earliest = Math.min(earliest, connection_deadline - now)
        end
      end
      Math.max(earliest, 1.millisecond)
    end

    private def every_connection : Array(Mica::QUIC::ServerConnection)
      @list_of_connections_by_connection_id.values.uniq!(&.object_id)
    end

    private def receive_datagram(datagram : Bytes, peer_address : Socket::IPAddress) : Nil
      packet = Mica::QUIC::PacketHeader.parse(datagram, short_header_connection_id_bytesize: LOCAL_CONNECTION_ID_BYTESIZE)
      header = packet.header
      write_log_line({"event" => "datagram_received", "bytes" => datagram.size.to_s, "first_packet_type" => header.packet_type.to_s,
                      "destination_connection_id" => header.destination_connection_id.hexstring, "peer" => peer_address.to_s})
      if connection = @list_of_connections_by_connection_id[header.destination_connection_id]?
        connection.receive_datagram(datagram, now)
        report_events_of(connection)
      elsif header.packet_type.initial?
        open_connection(datagram, peer_address, header.destination_connection_id)
      else
        write_log_line({"event" => "datagram_dropped", "reason" => "no connection for this connection ID"})
      end
    rescue error : Mica::QUIC::MalformedPacketError
      write_log_line({"event" => "datagram_dropped", "reason" => error.message.to_s})
    end

    private def open_connection(datagram : Bytes, peer_address : Socket::IPAddress, client_destination_connection_id : Bytes) : Nil
      local_connection_id = Random::Secure.random_bytes(LOCAL_CONNECTION_ID_BYTESIZE)
      tls_context = @tls_context
      connection = Mica::QUIC::ServerConnection.new(datagram, limits: ECHO_LIMITS, now: now,
        local_connection_id: local_connection_id, initial_keys_provider: BerylInitialKeysProvider.new) do |local_transport_parameters|
        BerylHandshakeDriver.new(tls_context, local_transport_parameters).as(Mica::QUIC::HandshakeDriver)
      end
      @list_of_connections_by_connection_id[local_connection_id] = connection
      # The client's first Destination Connection ID stays mapped until the
      # handshake ends, so a resent first Initial reaches this connection.
      @list_of_connections_by_connection_id[client_destination_connection_id] = connection
      @peer_address_by_connection[connection.object_id] = peer_address
      write_log_line({"event" => "connection_opened", "local_connection_id" => local_connection_id.hexstring,
                      "original_destination_connection_id" => client_destination_connection_id.hexstring})
      report_events_of(connection)
    rescue error : Mica::QUIC::MalformedPacketError
      write_log_line({"event" => "datagram_dropped", "reason" => error.message.to_s})
    end

    private def handle_every_deadline : Nil
      every_connection.each do |connection|
        connection_deadline = connection.next_deadline
        next unless connection_deadline && connection_deadline <= now
        connection.handle_deadline(now)
        report_events_of(connection)
      end
    end

    private def send_every_waiting_datagram : Nil
      every_connection.each do |connection|
        peer_address = @peer_address_by_connection[connection.object_id]
        connection.each_datagram_to_send(now) do |datagram|
          @socket.send(datagram, to: peer_address)
          write_log_line({"event" => "datagram_sent", "bytes" => datagram.size.to_s,
                          "first_packet_type" => first_packet_type_of(datagram)})
        end
        report_events_of(connection)
        forget(connection) if connection.closed?
      end
    end

    private def first_packet_type_of(datagram : Bytes) : String
      Mica::QUIC::PacketHeader.parse(datagram, short_header_connection_id_bytesize: 0).header.packet_type.to_s
    rescue Mica::QUIC::MalformedPacketError
      "unreadable"
    end

    private def report_events_of(connection : Mica::QUIC::ServerConnection) : Nil
      connection.take_list_of_events.each do |event|
        if event.is_a?(Mica::QUIC::HandshakeCompleted)
          write_log_line({"event" => "handshake_completed", "alpn_protocol" => event.alpn_protocol.to_s,
                          "local_connection_id" => connection.local_connection_id.hexstring})
        elsif event.is_a?(Mica::QUIC::StreamOpened)
          write_log_line({"event" => "stream_opened", "stream_id" => event.stream_id.to_s})
        elsif event.is_a?(Mica::QUIC::StreamDataReceived)
          echo(connection, event)
        elsif event.is_a?(Mica::QUIC::StreamReset)
          write_log_line({"event" => "stream_reset", "stream_id" => event.stream_id.to_s,
                          "error_code" => event.application_protocol_error_code.to_s})
        elsif event.is_a?(Mica::QUIC::ConnectionClosed)
          write_log_line({"event" => "connection_closed", "error_code" => "0x#{event.error_code.to_s(16)}",
                          "reason" => event.reason_phrase, "closed_by_peer" => event.closed_by_peer?.to_s,
                          "application_error" => event.application_error?.to_s})
        end
      end
    end

    # Writes the bytes back on the client's bidirectional stream, and the
    # FIN with them; the bytes count as consumed at once, which returns
    # their credit to the client.
    private def echo(connection : Mica::QUIC::ServerConnection, event : Mica::QUIC::StreamDataReceived) : Nil
      stream_type = Mica::QUIC::StreamType.of(event.stream_id)
      if stream_type.client_initiated_bidirectional?
        connection.queue_stream_data(event.stream_id, event.stream_data, ends_the_stream: event.ends_the_stream?)
      end
      connection.mark_stream_data_consumed(event.stream_id, event.stream_data.size)
      return unless event.ends_the_stream?
      write_log_line({"event" => "stream_finished", "stream_id" => event.stream_id.to_s,
                      "bytes" => (event.offset + event.stream_data.size).to_s})
    end

    private def forget(connection : Mica::QUIC::ServerConnection) : Nil
      @list_of_connections_by_connection_id.reject! { |_, held_connection| held_connection.same?(connection) }
      @peer_address_by_connection.delete(connection.object_id)
    end

    private def write_log_line(fields : Hash(String, String)) : Nil
      fields["at_ms"] = now.total_milliseconds.round(3).to_s
      @log.puts(fields.to_json)
      @log.flush
    end
  end
end

port_argument, certificate_chain_path, private_key_path, log_path, seconds_argument = ARGV
tls_context = Beryl::TLS::Context::Server.new
tls_context.certificate_chain = certificate_chain_path
tls_context.private_key = private_key_path
tls_context.alpn_protocols = ["h3"]
socket = UDPSocket.new
socket.bind("127.0.0.1", port_argument.to_i)
File.open(log_path, "w") do |log|
  QuicInterop::InteropServer.new(socket, tls_context, log, seconds_argument.to_i).perform
end
socket.close
