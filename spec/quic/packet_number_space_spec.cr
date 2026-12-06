require "./support"

# Takes every CRYPTO frame *space* has to send and returns their
# {offset, length} pairs.
private def take_all_crypto_ranges(space : QUIC::PacketNumberSpace) : Array({UInt64, Int32})
  list_of_ranges = [] of {UInt64, Int32}
  while crypto_frame = space.take_crypto_frame(10_000)
    list_of_ranges << {crypto_frame.offset, crypto_frame.crypto_data.size}
  end
  list_of_ranges
end

describe Mica::QUIC::PacketNumberSpace do
  it_satisfies "QUIC-9000-13.3-retransmit-as-new-frames", "merges overlapping, contained and touching resend ranges, and keeps a gap between ranges" do
    space = QUIC::PacketNumberSpace.new(QUIC::EncryptionLevel::Handshake, max_crypto_buffer_bytes: 65_536, max_ack_ranges: 32)
    space.queue_crypto_data(Bytes.new(3_000) { |index| (index % 251).to_u8 })
    take_all_crypto_ranges(space).sum(&.[1]).should eq 3_000
    # Queued out of order: [1000, 1500), [0, 300), [200, 1100) overlapping,
    # [300, 400) contained, [1500, 1600) touching, [2000, 2010) after a gap,
    # [2010, 2015) touching that one, an empty range and a 1-byte range.
    {% for range in [{1_000, 500}, {0, 300}, {200, 900}, {300, 100}, {1_500, 100}, {2_000, 10}, {2_010, 5}, {2_500, 0}, {2_800, 1}] %}
      space.queue_crypto_range_to_resend({{range[0]}}_u64, {{range[1]}})
    {% end %}
    take_all_crypto_ranges(space).should eq [{0_u64, 1_600}, {2_000_u64, 15}, {2_800_u64, 1}]
    space.has_crypto_data_to_resend?.should be_false
  end

  it_satisfies "QUIC-9000-13.3-retransmit-as-new-frames", "forgets exactly the acknowledged bytes of the resend ranges, leaving ranges it does not touch as they were" do
    space = QUIC::PacketNumberSpace.new(QUIC::EncryptionLevel::Handshake, max_crypto_buffer_bytes: 65_536, max_ack_ranges: 32)
    space.queue_crypto_data(Bytes.new(1_000) { |index| (index % 251).to_u8 })
    take_all_crypto_ranges(space)
    space.queue_crypto_range_to_resend(0_u64, 100)
    space.queue_crypto_range_to_resend(500_u64, 100)
    space.queue_crypto_range_to_resend(800_u64, 100)
    # An acknowledgment between the ranges touches neither.
    space.forget_acknowledged_crypto_range(200_u64, 100)
    # One that starts where a range starts leaves only its tail, and one
    # that ends where a range ends leaves only its head: no empty range.
    space.forget_acknowledged_crypto_range(500_u64, 40)
    space.forget_acknowledged_crypto_range(860_u64, 40)
    take_all_crypto_ranges(space).should eq [{0_u64, 100}, {540_u64, 60}, {800_u64, 60}]
    space.has_crypto_data_to_resend?.should be_false
  end
end
