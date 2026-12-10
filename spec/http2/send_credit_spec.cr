require "./connection_support"

private alias H2 = Mica::HTTP2
private alias C = ConnectionSpec
private alias Peer = ConnectionSpec::Peer

# A server peer whose stream 1 is open both ways with its response headers
# sent and every queued frame taken.
private def peer_with_open_response : Peer
  peer = Peer.new
  peer.request(1, end_stream: false)
  peer.connection.send_headers(1, C.response)
  peer.frames
  peer
end

# The send windows of stream 1 and of the connection.
private def send_windows(connection : H2::Connection) : {Int64?, Int64}
  {connection.stream_send_window(1), connection.connection_send_window}
end

private def initial_window_size(value : Int32) : H2::SettingsFrame
  H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, value.to_u32)])
end

describe Mica::HTTP2::Connection do
  describe "#reserve_send_credit" do
    it_satisfies "H2-API-send-credit", "debits both windows by what it reserves, queueing nothing" do
      connection = peer_with_open_response.connection
      connection.reserve_send_credit(1, 16_384).should eq 16_384
      send_windows(connection).should eq({49_151, 49_151})
      connection.outbound_bytes.should eq 0
      connection.local_flow_control_window(1).should eq 49_151
      connection.reserve_send_credit(1, 0).should eq 0
      send_windows(connection).should eq({49_151, 49_151})
    end

    it_satisfies "H2-API-send-credit", "reserves no more than the smaller window" do
      peer = peer_with_open_response
      peer.send(initial_window_size(100))
      peer.frames
      peer.connection.reserve_send_credit(1, 16_384).should eq 100
      send_windows(peer.connection).should eq({0, 65_435})
      peer.connection.reserve_send_credit(1, 16_384).should eq 0

      peer = peer_with_open_response
      peer.send(H2::WindowUpdateFrame.new(1_u32, 100_000_u32))
      peer.connection.reserve_send_credit(1, 100_000).should eq 65_535
      send_windows(peer.connection).should eq({100_000, 0})
    end

    it_satisfies "H2-API-send-credit", "reserves nothing on a window a SETTINGS change made negative" do
      peer = peer_with_open_response
      peer.connection.send_data(1, Bytes.new(1_000))
      peer.send(initial_window_size(10))
      peer.frames
      send_windows(peer.connection).should eq({-990, 64_535})
      peer.connection.reserve_send_credit(1, 16_384).should eq 0
      send_windows(peer.connection).should eq({-990, 64_535})
    end

    it_satisfies "H2-API-send-credit", "reserves nothing while a frame is queued, before the headers, or on a stream closed for sending" do
      peer = Peer.new
      connection = peer.connection
      peer.request(1, end_stream: false)
      connection.reserve_send_credit(1, 100).should eq 0
      connection.send_headers(1, C.response)
      connection.reserve_send_credit(1, 100).should eq 0
      peer.frames
      connection.reserve_send_credit(3, 100).should eq 0
      send_windows(connection).should eq({65_535, 65_535})
      connection.end_stream(1)
      peer.frames
      connection.reserve_send_credit(1, 100).should eq 0
      connection.connection_send_window.should eq 65_535

      ended = peer_with_open_response
      ended.connection.close(H2::ErrorCode::InternalError)
      ended.frames
      ended.connection.reserve_send_credit(1, 100).should eq 0
    end

    it_satisfies "H2-API-send-credit", "raises for a negative size" do
      connection = peer_with_open_response.connection
      expect_raises(ArgumentError, "Negative credit -1") { connection.reserve_send_credit(1, -1) }
      expect_raises(ArgumentError, "Negative credit -1") { connection.return_send_credit(1, -1) }
    end

    it_satisfies "H2-API-send-credit", "reserves no more than the smaller window when asked for Int32::MAX" do
      connection = peer_with_open_response.connection
      connection.reserve_send_credit(1, Int32::MAX).should eq 65_535
      send_windows(connection).should eq({0, 0})
    end
  end

  describe "#return_send_credit" do
    it_satisfies "H2-API-send-credit", "leaves both windows as they are when it returns 0" do
      connection = peer_with_open_response.connection
      connection.reserve_send_credit(1, 1_000)
      connection.return_send_credit(1, 0)
      send_windows(connection).should eq({64_535, 64_535})
    end

    it_satisfies "H2-API-send-credit", "stops both windows at 2^31-1 when it returns Int32::MAX" do
      connection = peer_with_open_response.connection
      connection.return_send_credit(1, Int32::MAX)
      send_windows(connection).should eq({Int32::MAX.to_i64, Int32::MAX.to_i64})
    end

    it_satisfies "H2-API-send-credit", "leaves both windows debited by the bytes sent alone" do
      connection = peer_with_open_response.connection
      credit = connection.reserve_send_credit(1, 16_384)
      connection.return_send_credit(1, credit - 300)
      send_windows(connection).should eq({65_235, 65_235})
      connection.send_data(1, Bytes.new(65_535)).should eq 65_235
    end

    it_satisfies "H2-API-send-credit", "gives the same windows when a SETTINGS change made the stream's negative meanwhile" do
      peer = peer_with_open_response
      credit = peer.connection.reserve_send_credit(1, 16_384)
      peer.send(initial_window_size(100))
      send_windows(peer.connection).should eq({-16_284, 49_151})
      # 300 bytes went out on the credit before the acknowledgment.
      peer.connection.return_send_credit(1, credit - 300)
      send_windows(peer.connection).should eq({-200, 65_235})
      peer.connection.local_flow_control_window(1).should eq 0
      peer.send(H2::WindowUpdateFrame.new(1_u32, 201_u32))
      peer.connection.local_flow_control_window(1).should eq 1
    end

    it_satisfies "H2-API-send-credit", "gives a closed stream's credit to the connection, and none to the stream its object serves next" do
      peer = peer_with_open_response
      first_stream = peer.connection.@streams[1]
      credit = peer.connection.reserve_send_credit(1, 16_384)
      peer.connection.reset_stream(1)
      peer.request(3, end_stream: false)
      peer.connection.@streams[3].should be(first_stream)
      peer.connection.return_send_credit(1, credit)
      peer.connection.connection_send_window.should eq 65_535
      peer.connection.stream_send_window(3).should eq 65_535
    end

    it_satisfies "H2-API-send-credit", "takes no window over 2^31-1" do
      peer = peer_with_open_response
      credit = peer.connection.reserve_send_credit(1, 16_384)
      increment = (H2::MAX_WINDOW_SIZE - 49_151).to_u32
      peer.send(H2::WindowUpdateFrame.new(0_u32, increment), H2::WindowUpdateFrame.new(1_u32, increment))
      peer.connection.return_send_credit(1, credit)
      send_windows(peer.connection).should eq({H2::MAX_WINDOW_SIZE, H2::MAX_WINDOW_SIZE})
      peer.connection.local_flow_control_window(1).should eq Int32::MAX
    end

    it_satisfies "H2-API-send-credit", "keeps the windows of send_data over random sends, window updates and SETTINGS changes" do
      random = Random.new(6_9_2)
      count_of_negative_windows = 0
      200.times do
        on_credit = peer_with_open_response
        queued = peer_with_open_response
        40.times do
          # Frames of random sizes sent on credit, against send_data of the same bytes.
          credit = on_credit.connection.reserve_send_credit(1, 16_384)
          credit.should eq Math.min(queued.connection.local_flow_control_window(1), 16_384)
          used = credit == 0 ? 0 : random.rand(credit + 1)
          queued.connection.send_data(1, Bytes.new(used)).should eq used
          frame = random.next_bool ? initial_window_size(random.rand(80_000)) : H2::WindowUpdateFrame.new(random.rand(2).to_u32, random.rand(1..9_000).to_u32)
          # Returned before or after the peer's frame: the same windows.
          is_returned_first = random.next_bool
          on_credit.connection.return_send_credit(1, credit - used) if is_returned_first
          on_credit.send(frame)
          on_credit.connection.return_send_credit(1, credit - used) unless is_returned_first
          queued.send(frame)
          send_windows(on_credit.connection).should eq send_windows(queued.connection)
          stream_window = queued.connection.stream_send_window(1)
          count_of_negative_windows += 1 if stream_window && stream_window < 0
          on_credit.frames
          queued.frames
        end
      end
      count_of_negative_windows.should be > 100
    end
  end
end
