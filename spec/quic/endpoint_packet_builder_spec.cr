require "./support"

describe Mica::QUIC::EndpointPacketBuilder do
  describe ".retry_packet" do
    it_satisfies "QUIC-9001-5.8-retry-integrity", "builds the Retry of RFC 9001 Appendix A.4 byte for byte, tag included" do
      secrets = QUICSpec::FakeEndpointSecrets.new
      packet = QUIC::EndpointPacketBuilder.retry_packet(client_source_connection_id: Bytes.empty,
        retry_source_connection_id: QUICSpec.hex("f067a5502a4262b5"), token: "token".to_slice,
        original_destination_connection_id: QUICSpec::RFC_9001_ORIGINAL_DESTINATION_CONNECTION_ID,
        endpoint_secrets: secrets, unused_bits: 0x0f_u8)
      packet.should eq QUICSpec::RFC_9001_RETRY_PACKET
      original_destination_connection_id, packet_without_tag = secrets.list_of_retry_integrity_inputs.first
      original_destination_connection_id.should eq QUICSpec::RFC_9001_ORIGINAL_DESTINATION_CONNECTION_ID
      packet_without_tag.should eq QUICSpec::RFC_9001_RETRY_PACKET[0, QUICSpec::RFC_9001_RETRY_PACKET.size - 16]
    end

    it_satisfies "QUIC-9000-17.2.5-retry", "parses back as a Retry with its connection IDs, token and tag" do
      secrets = QUICSpec::FakeEndpointSecrets.new
      packet = QUIC::EndpointPacketBuilder.retry_packet(client_source_connection_id: Bytes[0xc1, 0xc2],
        retry_source_connection_id: Bytes.new(8, 0x77_u8), token: Bytes[1, 2, 3],
        original_destination_connection_id: Bytes.new(8, 0x11_u8), endpoint_secrets: secrets)
      header = QUIC::PacketHeader.parse(packet, short_header_connection_id_bytesize: 8).header
      header.packet_type.retry?.should be_true
      header.destination_connection_id.should eq Bytes[0xc1, 0xc2]
      header.source_connection_id.should eq Bytes.new(8, 0x77_u8)
      header.token.should eq Bytes[1, 2, 3]
      header.retry_integrity_tag.should eq secrets.retry_integrity_tag(Bytes.new(8, 0x11_u8), packet[0, packet.size - 16])
    end
  end

  describe ".version_negotiation_packet" do
    it_satisfies "QUIC-9000-6.1-version-negotiation", "lists version 1 and a 0x?a?a?a?a greasing version, with the client's connection IDs swapped" do
      random = Random.new(7)
      20.times do
        packet = QUIC::EndpointPacketBuilder.version_negotiation_packet(client_destination_connection_id: Bytes[1, 1, 1],
          client_source_connection_id: Bytes[2, 2], random: random)
        header = QUIC::PacketHeader.parse(packet, short_header_connection_id_bytesize: 8).header
        header.packet_type.version_negotiation?.should be_true
        header.destination_connection_id.should eq Bytes[2, 2]
        header.source_connection_id.should eq Bytes[1, 1, 1]
        header.list_of_supported_versions.size.should eq 2
        header.list_of_supported_versions.first.should eq QUIC::VERSION_1
        (header.list_of_supported_versions.last & 0x0f0f_0f0f_u32).should eq 0x0a0a_0a0a_u32
        (packet[0] & 0x80_u8).should eq 0x80_u8
      end
    end
  end

  describe ".stateless_reset_packet" do
    it_satisfies "QUIC-9000-10.3-stateless-reset", "starts 0b01 with random bits and ends in the token" do
      token = Bytes.new(16) { |index| (index + 100).to_u8 }
      list_of_first_bytes = Set(UInt8).new
      50.times do |attempt|
        packet = QUIC::EndpointPacketBuilder.stateless_reset_packet(triggering_packet_bytesize: 80,
          stateless_reset_token: token, random: Random.new(attempt)).should_not be_nil
        (packet[0] & 0xc0_u8).should eq 0x40_u8
        packet[packet.size - 16, 16].should eq token
        list_of_first_bytes << packet[0]
      end
      list_of_first_bytes.size.should be > 10
    end

    it_satisfies "QUIC-9000-10.3.3-reset-size", "is smaller than the packet it answers, at least 21 bytes, and absent for 21 bytes or less" do
      token = Bytes.new(16, 0xab_u8)
      random = Random.new(1)
      QUIC::EndpointPacketBuilder.stateless_reset_packet(triggering_packet_bytesize: 21, stateless_reset_token: token,
        random: random).should be_nil
      QUIC::EndpointPacketBuilder.stateless_reset_packet(triggering_packet_bytesize: 5, stateless_reset_token: token,
        random: random).should be_nil
      (22..1_500).each do |triggering_bytesize|
        packet = QUIC::EndpointPacketBuilder.stateless_reset_packet(triggering_packet_bytesize: triggering_bytesize,
          stateless_reset_token: token, random: random).should_not be_nil
        packet.size.should be < triggering_bytesize
        packet.size.should be >= 21
        packet.size.should be <= QUIC::EndpointPacketBuilder::MAXIMUM_STATELESS_RESET_BYTESIZE
      end
      QUIC::EndpointPacketBuilder.stateless_reset_packet(triggering_packet_bytesize: 22, stateless_reset_token: token,
        random: random).try(&.size).should eq 21
      QUIC::EndpointPacketBuilder.stateless_reset_packet(triggering_packet_bytesize: 1_200, stateless_reset_token: token,
        random: random).try(&.size).should eq 43
    end
  end
end
