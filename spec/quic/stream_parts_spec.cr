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
