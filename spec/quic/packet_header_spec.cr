require "./support"

private def parse(bytes : Bytes, connection_id_bytesize : Int32 = 8) : QUIC::ParsedPacket
  QUIC::PacketHeader.parse(bytes, short_header_connection_id_bytesize: connection_id_bytesize)
end

# RFC 9001, Appendix A.2: the client's protected Initial packet.
RFC9001_PROTECTED_CLIENT_INITIAL_HEADER = QUICSpec.hex("c000000001088394c8f03e5157080000449e7b9aec34")

describe Mica::QUIC::PacketHeader do
  it_satisfies "QUIC-9000-17.2-long-header", "reads the RFC 9001 Appendix A.2 client Initial header" do
    datagram = Bytes.new(1_200)
    datagram.copy_from(RFC9001_PROTECTED_CLIENT_INITIAL_HEADER)
    packet = parse(datagram)
    header = packet.header
    header.packet_type.should eq QUIC::PacketType::Initial
    header.version.should eq QUIC::VERSION_1
    header.destination_connection_id.should eq QUICSpec.hex("8394c8f03e515708")
    header.source_connection_id.should eq Bytes.empty
    header.token.should eq Bytes.empty
    header.length.should eq 1_182
    packet.packet_number_offset.should eq 18
    packet.bytesize.should eq 1_200
    # The unprotected header of the same packet: packet number 2 in 4 bytes.
    unprotected = QUICSpec.hex("c300000001088394c8f03e5157080000449e00000002")
    header.with_first_byte(0xc3_u8).packet_number_bytesize.should eq 4
    header.with_first_byte(0xc3_u8).to_slice.should eq unprotected[0, 18]
    QUIC::PacketNumber.read_truncated(unprotected[18, 4]).should eq 2
  end

  it_satisfies "QUIC-9000-17.2-long-header", "round-trips Initial, 0-RTT and Handshake headers" do
    [QUIC::PacketType::Initial, QUIC::PacketType::ZeroRtt, QUIC::PacketType::Handshake].each do |type|
      token = type.initial? ? Bytes[9, 9, 9] : Bytes.empty
      header = QUIC::PacketHeader.long(type, destination_connection_id: Bytes[1, 2, 3, 4],
        source_connection_id: Bytes[5, 6], packet_number_bytesize: 2, length: 40_u64, token: token)
      bytes = Bytes.new(header.to_slice.size + 40)
      bytes.copy_from(header.to_slice)
      packet = parse(bytes)
      packet.header.should eq header
      packet.header.to_slice.should eq bytes[0, packet.packet_number_offset]
      packet.header.packet_number_bytesize.should eq 2
      packet.header.reserved_bits.should eq 0
      packet.bytesize.should eq bytes.size
    end
  end

  it_satisfies "QUIC-9000-17.2.1-version-negotiation", "round-trips Version Negotiation" do
    header = QUIC::PacketHeader.version_negotiation(destination_connection_id: Bytes[1, 2],
      source_connection_id: Bytes[3, 4, 5], list_of_supported_versions: [QUIC::VERSION_1, 0x6b33_43cf_u32])
    packet = parse(header.to_slice)
    packet.header.should eq header
    packet.header.list_of_supported_versions.should eq [QUIC::VERSION_1, 0x6b33_43cf_u32]
    packet.header.to_slice.should eq header.to_slice
    expect_raises(QUIC::MalformedPacketError) { parse(header.to_slice[0, header.to_slice.size - 2]) }
  end

  it_satisfies "QUIC-9000-17.2.5-retry", "round-trips Retry with its token and integrity tag" do
    header = QUIC::PacketHeader.retry(destination_connection_id: Bytes[1], source_connection_id: Bytes[2, 3],
      token: "a retry token".to_slice, retry_integrity_tag: Bytes.new(16, 0xaa))
    packet = parse(header.to_slice)
    packet.header.should eq header
    packet.header.to_slice.should eq header.to_slice
    expect_raises(QUIC::MalformedPacketError) { parse(header.to_slice[0, 20]) }
  end

  it_satisfies "QUIC-9000-17.3-short-header", "round-trips 1-RTT short headers with spin and key phase bits" do
    [{false, false}, {true, false}, {false, true}, {true, true}].each do |(spin_bit, key_phase)|
      header = QUIC::PacketHeader.short(destination_connection_id: QUICSpec::LOCAL_CONNECTION_ID,
        packet_number_bytesize: 3, spin_bit: spin_bit, key_phase: key_phase)
      bytes = Bytes.new(40)
      bytes.copy_from(header.to_slice)
      packet = parse(bytes)
      packet.header.should eq header
      packet.header.spin_bit?.should eq spin_bit
      packet.header.key_phase?.should eq key_phase
      packet.header.packet_number_bytesize.should eq 3
      packet.packet_number_offset.should eq 9
      packet.bytesize.should eq 40
    end
    QUIC::PacketHeader.short(destination_connection_id: Bytes[1], packet_number_bytesize: 1)
      .with_first_byte(0x58_u8).reserved_bits.should eq 3
  end

  it_satisfies "QUIC-9000-17.2-fixed-bit", "discards packets whose fixed bit is 0" do
    expect_raises(QUIC::MalformedPacketError, /fixed bit/) { parse(Bytes.new(30, 0x00_u8)) }
    long = QUIC::PacketHeader.long(QUIC::PacketType::Handshake, destination_connection_id: Bytes[1],
      source_connection_id: Bytes[2], packet_number_bytesize: 1, length: 5_u64).to_slice
    cleared = Bytes.new(long.size + 5)
    cleared.copy_from(long)
    cleared[0] &= 0xbf_u8
    expect_raises(QUIC::MalformedPacketError, /fixed bit/) { parse(cleared) }
  end

  it_satisfies "QUIC-9000-17.2-connection-id-length", "discards version 1 packets with connection IDs over 20 bytes and cut-short headers" do
    bytes = IO::Memory.new
    bytes.write_byte(0xc0_u8)
    bytes.write_bytes(QUIC::VERSION_1, IO::ByteFormat::BigEndian)
    bytes.write_byte(21_u8)
    bytes.write(Bytes.new(21))
    bytes.write(Bytes.new(40))
    expect_raises(QUIC::MalformedPacketError, /longer than 20/) { parse(bytes.to_slice) }
    valid = QUIC::PacketHeader.long(QUIC::PacketType::Initial, destination_connection_id: Bytes.new(8),
      source_connection_id: Bytes.new(8), packet_number_bytesize: 1, length: 30_u64).to_slice
    (0...valid.size).each do |cut|
      expect_raises(QUIC::MalformedPacketError) { parse(valid[0, cut]) }
    end
    # A Length past the end of the datagram.
    expect_raises(QUIC::MalformedPacketError, /Length/) { parse(valid) }
  end

  it "reads a long header of another version as UnsupportedVersion, for Version Negotiation" do
    bytes = IO::Memory.new
    bytes.write_byte(0xc0_u8)
    bytes.write_bytes(0x0a0a_0a0a_u32, IO::ByteFormat::BigEndian)
    bytes.write_byte(30_u8)
    bytes.write(Bytes.new(30, 1))
    bytes.write_byte(0_u8)
    bytes.write(Bytes.new(100))
    packet = parse(bytes.to_slice)
    packet.header.packet_type.should eq QUIC::PacketType::UnsupportedVersion
    packet.header.version.should eq 0x0a0a_0a0a_u32
    packet.header.destination_connection_id.size.should eq 30
  end

  it_satisfies "QUIC-9000-12.2-coalesced", "splits a datagram of coalesced packets skipping another connection ID and stopping after a short header" do
    initial = QUIC::PacketHeader.long(QUIC::PacketType::Initial, destination_connection_id: Bytes[7, 7],
      source_connection_id: Bytes[1], packet_number_bytesize: 1, length: 20_u64).to_slice
    handshake = QUIC::PacketHeader.long(QUIC::PacketType::Handshake, destination_connection_id: Bytes[7, 7],
      source_connection_id: Bytes[1], packet_number_bytesize: 1, length: 25_u64).to_slice
    short = QUIC::PacketHeader.short(destination_connection_id: Bytes[7, 7], packet_number_bytesize: 1).to_slice
    datagram = IO::Memory.new
    datagram.write(initial)
    datagram.write(Bytes.new(20))
    datagram.write(handshake)
    datagram.write(Bytes.new(25))
    datagram.write(short)
    datagram.write(Bytes.new(30))
    list = QUIC::PacketHeader.parse_list_of_coalesced_packets(datagram.to_slice, short_header_connection_id_bytesize: 2)
    list.map(&.header.packet_type).should eq [QUIC::PacketType::Initial, QUIC::PacketType::Handshake, QUIC::PacketType::OneRtt]
    list.map(&.bytesize).should eq [initial.size + 20, handshake.size + 25, short.size + 30]
    list.map(&.packet_number_offset).should eq [initial.size, handshake.size, short.size]
    list.sum(&.bytesize).should eq datagram.size

    other = QUIC::PacketHeader.long(QUIC::PacketType::Handshake, destination_connection_id: Bytes[8, 8],
      source_connection_id: Bytes[1], packet_number_bytesize: 1, length: 25_u64).to_slice
    mixed = IO::Memory.new
    mixed.write(initial)
    mixed.write(Bytes.new(20))
    mixed.write(other)
    mixed.write(Bytes.new(25))
    QUIC::PacketHeader.parse_list_of_coalesced_packets(mixed.to_slice, short_header_connection_id_bytesize: 2).size.should eq 1
    # Trailing bytes that do not form a packet are dropped, not fatal.
    trailing = IO::Memory.new
    trailing.write(initial)
    trailing.write(Bytes.new(20))
    trailing.write(Bytes[0xc0, 0, 0])
    QUIC::PacketHeader.parse_list_of_coalesced_packets(trailing.to_slice, short_header_connection_id_bytesize: 2).size.should eq 1
  end
end

describe Mica::QUIC::PacketNumber do
  it_satisfies "QUIC-9000-17.1-packet-number", "encodes with the RFC 9000 Appendix A.2 examples" do
    QUIC::PacketNumber.bytesize_to_send(0xac5c02_u64, 0xabe8b3_u64).should eq 2
    QUIC::PacketNumber.bytesize_to_send(0xace8fe_u64, 0xabe8b3_u64).should eq 3
    QUIC::PacketNumber.bytesize_to_send(0_u64, nil).should eq 1
    QUIC::PacketNumber.bytesize_to_send(127_u64, nil).should eq 1
    QUIC::PacketNumber.bytesize_to_send(128_u64, nil).should eq 2
    io = IO::Memory.new
    QUIC::PacketNumber.write(io, 0xac5c02_u64, 2)
    io.to_slice.should eq Bytes[0x5c, 0x02]
  end

  it_satisfies "QUIC-9000-17.1-packet-number", "decodes with the RFC 9000 Appendix A.3 example and across window edges" do
    QUIC::PacketNumber.decode(0x9b32_u64, 2, 0xa82f30ea_u64).should eq 0xa82f9b32_u64
    QUIC::PacketNumber.decode(0_u64, 1, nil).should eq 0
    QUIC::PacketNumber.decode(0x02_u64, 1, 0xff_u64).should eq 0x102
    QUIC::PacketNumber.decode(0xff_u64, 1, 0x101_u64).should eq 0xff
    # Encode then decode round-trips for many distances.
    [0_u64, 1_u64, 200_u64, 70_000_u64, 5_000_000_u64].each do |acknowledged|
      [1_u64, 100_u64, 30_000_u64, 1_000_000_u64].each do |distance|
        full = acknowledged + distance
        bytesize = QUIC::PacketNumber.bytesize_to_send(full, acknowledged)
        truncated = full & ((1_u64 << (bytesize * 8)) - 1)
        QUIC::PacketNumber.decode(truncated, bytesize, acknowledged).should eq full
      end
    end
  end
end
