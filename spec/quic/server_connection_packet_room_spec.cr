require "./support"

# Specs for the byte-exact room of a packet: frames that fit with no byte
# to spare go in, frames one byte too long wait for the next packet, and no
# datagram passes 1,200 bytes (RFC 9000, section 14). The client inflates
# the server's ACK frame with gapped packet numbers so the room left after
# it is exactly 0 or 1 byte.

private alias Level = QUIC::EncryptionLevel

private LIMITS_WITH_ROOM_FOR_ACK_RANGES = QUIC::ConnectionLimits.custom(max_ack_ranges: 2_000)

# Returns the packet numbers of the client's PING packets to deliver after
# *first_packet_number*: *count* of them one apart (each gap one packet
# wide), the first after a gap of 65 packets when *with_a_wide_gap*, which
# makes that gap's ACK field 2 bytes instead of 1.
private def gapped_packet_numbers(first_packet_number : UInt64, count : Int32, with_a_wide_gap : Bool) : Array(UInt64)
  next_packet_number = first_packet_number + (with_a_wide_gap ? 66_u64 : 2_u64)
  Array(UInt64).new(count) do
    packet_number = next_packet_number
    next_packet_number += 2
    packet_number
  end
end

# Sends the client's 1-RTT PING packets numbered *list_of_packet_numbers*
# (those between them are built and dropped).
private def deliver_pings(client : QUICSpec::FakeClient, connection : QUIC::ServerConnection,
                          list_of_packet_numbers : Array(UInt64), next_packet_number : UInt64, now : Time::Span) : Nil
  list_of_packet_numbers.each do |packet_number|
    while next_packet_number < packet_number
      client.packet(Level::Application, [QUIC::PingFrame.new] of QUIC::Frame)
      next_packet_number += 1
    end
    connection.receive_datagram(client.packet(Level::Application, [QUIC::PingFrame.new] of QUIC::Frame), now)
    next_packet_number += 1
  end
end

# Returns an ACK frame for *list_of_packet_numbers* (any order).
private def ack_frame_for(list_of_packet_numbers : Array(UInt64), ack_delay : UInt64) : QUIC::AckFrame
  list_of_ranges = [] of {UInt64, UInt64}
  list_of_packet_numbers.uniq.sort!.reverse!.each do |packet_number|
    last_range = list_of_ranges.last?
    if last_range && last_range[0] == packet_number + 1
      list_of_ranges[-1] = {packet_number, last_range[1]}
    else
      list_of_ranges << {packet_number, packet_number}
    end
  end
  QUIC::AckFrame.from_list_of_packet_number_ranges(list_of_ranges, ack_delay)
end

# Finds the number of gapped packets that makes the ACK frame for
# *list_of_received* plus them exactly *target_bytesize* long.
private def gaps_for_ack_bytesize(list_of_received : Array(UInt64), first_packet_number : UInt64, ack_delay : UInt64,
                                  target_bytesize : Int32) : {Int32, Bool}
  (1..1_000).each do |count|
    {false, true}.each do |with_a_wide_gap|
      list_of_packet_numbers = list_of_received + gapped_packet_numbers(first_packet_number, count, with_a_wide_gap)
      return {count, with_a_wide_gap} if ack_frame_for(list_of_packet_numbers, ack_delay).bytesize == target_bytesize
    end
  end
  raise "no gap pattern gives a #{target_bytesize}-byte ACK frame"
end

# The room for frames in the server's 1-RTT packet *packet_number* (its
# first, nothing yet acknowledged): 1,200 bytes less the short header, the
# packet number and the 16-byte tag.
private def one_rtt_room(client : QUICSpec::FakeClient, packet_number : UInt64, largest_acknowledged : UInt64?) : Int32
  1_200 - (1 + client.source_connection_id.size) - QUIC::PacketNumber.bytesize_to_send(packet_number, largest_acknowledged) - 16
end

private def frames_of(list_of_packets : Array(QUICSpec::OpenedPacket)) : Array(QUIC::Frame)
  list_of_packets.flat_map(&.list_of_frames)
end

# Completes the handshake (the client's Finished at 100 ms) without
# sending anything after it, so HANDSHAKE_DONE waits.
private def completed_with_handshake_done_waiting(client : QUICSpec::FakeClient = QUICSpec::FakeClient.new) : {QUICSpec::FakeClient, QUIC::ServerConnection}
  client, connection, _ = QUICSpec.start(LIMITS_WITH_ROOM_FOR_ACK_RANGES, client: client)
  QUICSpec.datagrams(connection).each { |datagram| client.open_datagram(datagram) }
  client.destination_connection_id = QUICSpec::LOCAL_CONNECTION_ID
  connection.receive_datagram(client.packet(Level::Handshake, [QUIC::CryptoFrame.new(0_u64, client.finished)] of QUIC::Frame),
    100.milliseconds)
  connection.handshake_complete?.should be_true
  {client, connection}
end

# Completes the handshake, then has the client send gapped PINGs at 100 ms
# so the server's first 1-RTT packet starts with an ACK frame that leaves
# *room_left* bytes; returns what the server sends then.
private def handshake_done_after_an_ack_leaving(room_left : Int32) : {QUICSpec::FakeClient, Array(Bytes)}
  client, connection = completed_with_handshake_done_waiting
  target_bytesize = one_rtt_room(client, 0_u64, nil) - room_left
  count, with_a_wide_gap = gaps_for_ack_bytesize([0_u64], 0_u64, 0_u64, target_bytesize)
  list_of_packet_numbers = [0_u64] + gapped_packet_numbers(0_u64, count, with_a_wide_gap)
  deliver_pings(client, connection, list_of_packet_numbers, 0_u64, 100.milliseconds)
  {client, QUICSpec.datagrams(connection, 100.milliseconds)}
end

# The client's side of a PTO probe that carries an ACK frame: stream data
# in packet A, a first PTO's probe B with the same bytes, the client's
# acknowledgment of A alone (B stays in flight, its bytes already
# acknowledged), then *list_of_extra_packet_numbers* of gapped PINGs. The
# second PTO finds nothing to resend in B and sends a PING. Returns the
# datagrams of the second PTO.
private def second_probe_after(list_of_extra_packet_numbers : Array(UInt64)) : {QUICSpec::FakeClient, Array(Bytes), QUIC::ServerConnection}
  client = QUICSpec::FakeClient.new
  client.initial_max_stream_data = 65_536_u64
  client.initial_max_streams_bidi = 4_u64
  client, connection = QUICSpec.complete_handshake(LIMITS_WITH_ROOM_FOR_ACK_RANGES, client)
  # Packet 0 (client) acknowledges HANDSHAKE_DONE.
  connection.receive_datagram(client.packet(Level::Application, [client.ack_frame_for!(Level::Application)] of QUIC::Frame),
    150.milliseconds)
  stream_id = connection.open_bidirectional_stream || raise "no stream"
  connection.queue_stream_data(stream_id, Bytes.new(100, 0x41), ends_the_stream: true)
  packet_a = QUICSpec.datagrams(connection, 160.milliseconds).flat_map { |datagram| client.open_datagram(datagram) }.first
  first_probe_at = connection.next_deadline || raise "no PTO"
  connection.handle_deadline(first_probe_at)
  QUICSpec.datagrams(connection, first_probe_at).each { |datagram| client.open_datagram(datagram) }
  acknowledged_at = first_probe_at + 10.milliseconds
  # Packet 1 (client) acknowledges A alone and elicits an acknowledgment.
  ack_of_a = QUIC::AckFrame.from_list_of_packet_number_ranges([{packet_a.packet_number, packet_a.packet_number}], 0_u64)
  connection.receive_datagram(client.packet(Level::Application, [ack_of_a, QUIC::PingFrame.new] of QUIC::Frame), acknowledged_at)
  deliver_pings(client, connection, list_of_extra_packet_numbers, 2_u64, acknowledged_at)
  second_probe_at = connection.next_deadline || raise "no second PTO"
  connection.handle_deadline(second_probe_at)
  {client, QUICSpec.datagrams(connection, second_probe_at), connection}
end

# Returns the ACK frame of the second probe without extra PINGs and the
# room its packet has for frames.
private def calibrated_second_probe : {QUIC::AckFrame, Int32}
  client, list_of_datagrams, _ = second_probe_after([] of UInt64)
  first_datagram = list_of_datagrams.first
  list_of_frames = frames_of(client.open_datagram(first_datagram))
  ack_frame = list_of_frames.compact_map(&.as?(QUIC::AckFrame)).first
  list_of_frames.any?(QUIC::PingFrame).should be_true
  overhead = first_datagram.size - list_of_frames.sum(&.bytesize)
  {ack_frame, 1_200 - overhead}
end

private def received_packet_numbers_of(ack_frame : QUIC::AckFrame) : Array(UInt64)
  list_of_packet_numbers = [] of UInt64
  ack_frame.each_acknowledged_range { |smallest, largest| (smallest..largest).each { |packet_number| list_of_packet_numbers << packet_number } }
  list_of_packet_numbers
end

describe "Mica::QUIC::ServerConnection packet room" do
  it_satisfies "QUIC-9000-14-datagram-room", "puts HANDSHAKE_DONE in the last byte an ACK frame leaves" do
    client, list_of_datagrams = handshake_done_after_an_ack_leaving(1)
    list_of_datagrams.first.size.should eq 1_200
    list_of_frames = frames_of(client.open_datagram(list_of_datagrams.first))
    list_of_frames.map(&.class).should eq [QUIC::AckFrame, QUIC::HandshakeDoneFrame]
  end

  it_satisfies "QUIC-9000-14-datagram-room", "holds HANDSHAKE_DONE for the next packet when an ACK frame fills the room" do
    client, list_of_datagrams = handshake_done_after_an_ack_leaving(0)
    list_of_datagrams.each(&.size.should(be <= 1_200))
    list_of_datagrams.first.size.should eq 1_200
    frames_of(client.open_datagram(list_of_datagrams.first)).map(&.class).should eq [QUIC::AckFrame]
    later_frames = list_of_datagrams[1..].flat_map { |datagram| frames_of(client.open_datagram(datagram)) }
    later_frames.any?(QUIC::HandshakeDoneFrame).should be_true
  end

  it_satisfies({"QUIC-9000-14-datagram-room", "QUIC-9000-19.8-stream-frames-fill-packets"},
    "counts HANDSHAKE_DONE's byte when STREAM data fills the rest of its packet") do
    client = QUICSpec::FakeClient.new
    client.initial_max_stream_data = 65_536_u64
    client.initial_max_streams_bidi = 4_u64
    client, connection = completed_with_handshake_done_waiting(client)
    stream_id = connection.open_bidirectional_stream.should_not be_nil
    connection.queue_stream_data(stream_id, Bytes.new(5_000, 0x42))
    list_of_datagrams = QUICSpec.datagrams(connection, 100.milliseconds)
    list_of_datagrams.first.size.should eq 1_200
    list_of_frames = frames_of(client.open_datagram(list_of_datagrams.first))
    list_of_frames.map(&.class).should eq [QUIC::HandshakeDoneFrame, QUIC::StreamFrame]
    stream_frame = list_of_frames.last.as(QUIC::StreamFrame)
    stream_frame.has_length_field?.should be_false
    stream_frame.stream_data.size.should eq one_rtt_room(client, 0_u64, nil) - 1 - 2
  end

  it_satisfies({"QUIC-9000-14-datagram-room", "QUIC-9002-6.2.4-probe-packets"},
    "puts a probe's PING in the last byte an ACK frame leaves") do
    calibration_ack, room = calibrated_second_probe
    list_of_received = received_packet_numbers_of(calibration_ack)
    count, with_a_wide_gap = gaps_for_ack_bytesize(list_of_received, calibration_ack.largest_acknowledged,
      calibration_ack.ack_delay, room - 1)
    extra = gapped_packet_numbers(calibration_ack.largest_acknowledged, count, with_a_wide_gap)
    client, list_of_datagrams, _ = second_probe_after(extra)
    list_of_datagrams.first.size.should eq 1_200
    frames_of(client.open_datagram(list_of_datagrams.first)).map(&.class).should eq [QUIC::AckFrame, QUIC::PingFrame]
  end

  it_satisfies({"QUIC-9000-14-datagram-room", "QUIC-9002-6.2.4-probe-packets"},
    "holds a probe's PING for the next packet when an ACK frame fills the room") do
    calibration_ack, room = calibrated_second_probe
    list_of_received = received_packet_numbers_of(calibration_ack)
    count, with_a_wide_gap = gaps_for_ack_bytesize(list_of_received, calibration_ack.largest_acknowledged,
      calibration_ack.ack_delay, room)
    extra = gapped_packet_numbers(calibration_ack.largest_acknowledged, count, with_a_wide_gap)
    client, list_of_datagrams, _ = second_probe_after(extra)
    list_of_datagrams.each(&.size.should(be <= 1_200))
    list_of_datagrams.first.size.should eq 1_200
    frames_of(client.open_datagram(list_of_datagrams.first)).map(&.class).should eq [QUIC::AckFrame]
    later_frames = list_of_datagrams[1..].flat_map { |datagram| frames_of(client.open_datagram(datagram)) }
    later_frames.any?(QUIC::PingFrame).should be_true
  end
end
