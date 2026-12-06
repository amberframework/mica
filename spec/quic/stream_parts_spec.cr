require "./support"

describe Mica::QUIC::ByteRangeSet do
  it_satisfies "QUIC-9000-13.3-stream-retransmission", "merges touching ranges, subtracts from the middle and reports its contiguous prefix" do
    set = QUIC::ByteRangeSet.new
    set.add(10_u64, 20_u64)
    set.add(0_u64, 5_u64)
    set.add(5_u64, 10_u64)
    set.list_of_ranges.should eq [{0_u64, 20_u64}]
    set.subtract(4_u64, 8_u64)
    set.list_of_ranges.should eq [{0_u64, 4_u64}, {8_u64, 20_u64}]
    set.contiguous_prefix_end.should eq 4
    set.covers?(8_u64, 20_u64).should be_true
    set.covers?(3_u64, 9_u64).should be_false
    set.add(30_u64, 30_u64)
    set.list_of_ranges.size.should eq 2
    set.subtract(0_u64, 4_u64)
    set.contiguous_prefix_end.should eq 0
  end
end

describe Mica::QUIC::StreamSendingPart do
  it_satisfies "QUIC-9000-3.1-send-states", "moves Ready, Send, Data Sent and Data Recvd, and resends a lost FIN on its own" do
    sending_part = QUIC::StreamSendingPart.new(100_u64)
    sending_part.state.ready?.should be_true
    sending_part.queue("abc".to_slice, true)
    frame = sending_part.take_stream_frame(0_u64, 100, 100_u64, false).should_not be_nil
    {frame.offset, String.new(frame.stream_data), frame.ends_the_stream?}.should eq({0_u64, "abc", true})
    sending_part.state.data_sent?.should be_true
    # The data is acknowledged, the FIN alone lost: a bare FIN follows.
    sending_part.on_stream_range_acknowledged(0_u64, 2, false).should be_false
    sending_part.on_stream_range_lost(0_u64, 3, true)
    resent = sending_part.take_stream_frame(0_u64, 100, 100_u64, false).should_not be_nil
    {resent.offset, String.new(resent.stream_data), resent.ends_the_stream?}.should eq({2_u64, "c", true})
    sending_part.on_stream_range_acknowledged(2_u64, 1, true).should be_true
    sending_part.state.data_received?.should be_true
    sending_part.reset(1_u64).should be_false
  end
end

describe "Mica::QUIC::StreamSendingPart frame sizing" do
  it_satisfies "QUIC-9000-19.8-stream-frames-fill-packets",
    "takes no more bytes than it may send when they would fit only without a Length field" do
    # Stream 0 at offset 0 has a 2-byte header; 66 bytes of room leave 64.
    {63, 64, 100}.each do |available_bytesize|
      {true, false}.each do |may_omit_the_length_field|
        sending_part = QUIC::StreamSendingPart.new(available_bytesize.to_u64)
        sending_part.queue(Bytes.new(200, 0x41), false)
        frame = sending_part.take_stream_frame(0_u64, 66, 1_000_u64, may_omit_the_length_field).should_not be_nil
        frame.bytesize.should be <= 66
        frame.stream_data.size.should be <= available_bytesize
        if may_omit_the_length_field && available_bytesize >= 64
          {frame.stream_data.size, frame.has_length_field?}.should eq({64, false})
        else
          # 63 bytes and a 1-byte Length field fill the 64; 64 would need 2.
          {frame.stream_data.size, frame.has_length_field?}.should eq({63, true})
        end
      end
    end
    # 64 bytes with 67 of room: 2 + 64 = 66 leaves a byte, so the frame
    # cannot omit Length and fill the room; it never takes a 65th byte.
    sending_part = QUIC::StreamSendingPart.new(64_u64)
    sending_part.queue(Bytes.new(200, 0x41), false)
    frame = sending_part.take_stream_frame(0_u64, 67, 1_000_u64, true).should_not be_nil
    {frame.stream_data.size, frame.has_length_field?}.should eq({63, true})
  end
end
