require "./support"

private alias Level = QUIC::EncryptionLevel

# Runs a handshake between the fake client and a server connection over a
# simulated path with a 20 ms round trip that drops every
# *drop_every*-th datagram in each direction (each direction counts its
# own datagrams; the client's first datagram, number 1, always arrives).
#
# The client acknowledges every packet it opens, sends Finished once it
# holds the server's whole flight, and sends Finished again every 60 ms
# until HANDSHAKE_DONE arrives, as a client's own loss recovery would.
private class LossyHandshakeSimulation
  ONE_WAY_DELAY              = 10.milliseconds
  CLIENT_RESEND_INTERVAL     = 60.milliseconds
  SIMULATED_TIME_LIMIT       = 5.seconds
  SERVER_INITIAL_CRYPTO_SIZE = 94
  # A 5,000-byte certificate (with its 4-byte message header), so the
  # server's flight spans several datagrams and loses some of them.
  CERTIFICATE_BYTESIZE    = 5_000
  SERVER_HANDSHAKE_CRYPTO = CERTIFICATE_BYTESIZE + 4

  getter client : QUICSpec::FakeClient
  getter connection : QUIC::ServerConnection
  getter now : Time::Span = Time::Span.zero
  getter dropped_toward_server = 0
  getter dropped_toward_client = 0
  getter? client_received_handshake_done : Bool = false
  getter list_of_events = [] of QUIC::Event

  @datagrams_toward_server = 1
  @datagrams_toward_client = 0
  @list_of_datagrams_in_transit = [] of {Time::Span, Bool, Bytes}
  @client_resend_at : Time::Span? = nil
  @has_sent_finished = false

  def initialize(@drop_every : Int32)
    @client = QUICSpec::FakeClient.new
    @client.accepts_reordered_crypto = true
    @client, @connection, _ = QUICSpec.start(certificate_bytesize: CERTIFICATE_BYTESIZE, client: @client)
    @client.destination_connection_id = QUICSpec::LOCAL_CONNECTION_ID
  end

  # Runs until the client has HANDSHAKE_DONE and the server has completed,
  # or the time limit passes; returns true on success.
  def run : Bool
    until @now > SIMULATED_TIME_LIMIT
      send_server_datagrams
      @list_of_events.concat(@connection.take_list_of_events)
      return true if @client_received_handshake_done && @connection.handshake_complete?
      return false if @connection.closed?
      next_time = next_event_time
      return false unless next_time
      @now = {next_time, @now}.max
      deliver_datagrams_due
      if deadline = @connection.next_deadline
        @connection.handle_deadline(@now) if deadline <= @now
      end
      resend_at = @client_resend_at
      if resend_at && resend_at <= @now
        send_client_flight
      end
    end
    false
  end

  private def next_event_time : Time::Span?
    list_of_times = @list_of_datagrams_in_transit.map(&.[0])
    if deadline = @connection.next_deadline
      list_of_times << deadline
    end
    if resend_at = @client_resend_at
      list_of_times << resend_at
    end
    list_of_times.min?
  end

  private def send_server_datagrams : Nil
    @connection.each_datagram_to_send(@now) do |datagram|
      @datagrams_toward_client += 1
      if @datagrams_toward_client % @drop_every == 0
        @dropped_toward_client += 1
      else
        @list_of_datagrams_in_transit << {@now + ONE_WAY_DELAY, true, datagram.dup}
      end
    end
  end

  private def send_toward_server(datagram : Bytes) : Nil
    @datagrams_toward_server += 1
    if @datagrams_toward_server % @drop_every == 0
      @dropped_toward_server += 1
    else
      @list_of_datagrams_in_transit << {@now + ONE_WAY_DELAY, false, datagram}
    end
  end

  private def deliver_datagrams_due : Nil
    list_of_due, @list_of_datagrams_in_transit = @list_of_datagrams_in_transit.partition { |(arrival, _, _)| arrival <= @now }
    list_of_due.each do |(_, toward_client, datagram)|
      if toward_client
        receive_at_client(datagram)
      else
        @connection.receive_datagram(datagram, @now)
      end
    end
  end

  private def receive_at_client(datagram : Bytes) : Nil
    list_of_packets = @client.open_datagram(datagram)
    list_of_levels_to_acknowledge = list_of_packets.select(&.list_of_frames.any?(&.ack_eliciting?)).compact_map do |packet|
      packet.packet_type.encryption_level
    end
    if list_of_packets.any?(&.list_of_frames.any?(QUIC::HandshakeDoneFrame))
      @client_received_handshake_done = true
      @client_resend_at = nil
    end
    if list_of_levels_to_acknowledge.includes?(Level::Initial)
      send_toward_server(@client.initial_datagram([@client.ack_frame_for!(Level::Initial)] of QUIC::Frame))
    end
    if list_of_levels_to_acknowledge.includes?(Level::Handshake) || holds_the_server_flight?
      send_client_flight
    end
    if list_of_levels_to_acknowledge.includes?(Level::Application)
      send_toward_server(@client.packet(Level::Application, [@client.ack_frame_for!(Level::Application)] of QUIC::Frame))
    end
  end

  private def holds_the_server_flight? : Bool
    @client.list_of_received_crypto_bytes[Level::Initial].size >= SERVER_INITIAL_CRYPTO_SIZE &&
      @client.list_of_received_crypto_bytes[Level::Handshake].size >= SERVER_HANDSHAKE_CRYPTO
  end

  # Sends a Handshake packet with the client's acknowledgments and, once
  # it holds the server's flight and lacks HANDSHAKE_DONE, its Finished.
  private def send_client_flight : Nil
    return if @client_received_handshake_done
    list_of_frames = [] of QUIC::Frame
    if ack = @client.ack_frame_for(Level::Handshake)
      list_of_frames << ack
    end
    if holds_the_server_flight?
      list_of_frames << QUIC::CryptoFrame.new(0_u64, @client.finished)
      @client_resend_at = @now + CLIENT_RESEND_INTERVAL
    end
    return if list_of_frames.empty?
    send_toward_server(@client.packet(Level::Handshake, list_of_frames))
  end
end

describe "Mica::QUIC::ServerConnection over a lossy path" do
  [5, 3].each do |drop_every|
    it_satisfies "QUIC-9002-6-lossy-handshake", "completes the handshake with every #{drop_every}th datagram dropped in both directions at a 20 ms RTT" do
      simulation = LossyHandshakeSimulation.new(drop_every)
      simulation.run.should be_true
      simulation.dropped_toward_client.should be > 0
      simulation.dropped_toward_server.should be > 0
      simulation.connection.closed?.should be_false
      simulation.list_of_events.any?(QUIC::ConnectionClosed).should be_false
      simulation.list_of_events.any?(QUIC::HandshakeCompleted).should be_true
      simulation.now.should be < 3.seconds
      rtt = simulation.connection.round_trip_time_estimator
      rtt.has_a_sample?.should be_true
      rtt.minimum_round_trip_time.should be >= 20.milliseconds
    end
  end
end
