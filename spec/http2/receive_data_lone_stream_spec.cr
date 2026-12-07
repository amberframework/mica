require "./connection_support"

private alias H2 = Mica::HTTP2
private alias C = ConnectionSpec
private alias Peer = ConnectionSpec::Peer

# The id of the stream the connection would find with no table lookup, or
# nil. Reads the core's private field: nothing public tells a lookup from
# none.
private def stream_id_used_last(connection : H2::Connection) : Int32?
  if stream = connection.@last_used_stream
    stream.id
  end
end

private def data(stream_id : Int32, payload : String, end_stream : Bool = false) : H2::DataFrame
  H2::DataFrame.new(stream_id.to_u32, payload.to_slice, end_stream: end_stream)
end

# A server peer with a request body still arriving on each of
# *list_of_stream_ids*, every queued frame taken.
private def peer_with_open_requests(*list_of_stream_ids : Int32) : Peer
  peer = Peer.new
  list_of_stream_ids.each { |stream_id| peer.request(stream_id, end_stream: false) }
  peer.frames
  peer
end

describe "Mica::HTTP2::Connection#receive_data with DATA" do
  it_satisfies "H2-API-receive-data-lone-stream", "finds the stream used last with no table lookup" do
    peer = peer_with_open_requests(1)
    # With the table emptied, only the stream used last can take the DATA.
    peer.connection.@streams.clear
    events = C.of_type(peer.send(data(1, "move")), H2::DataReceived)
    events.map { |event| {event.stream_id, String.new(event.data)} }.should eq [{1, "move"}]
    peer.frames.should be_empty
  end

  it_satisfies "H2-API-receive-data-lone-stream", "charges the stream the frame names, which becomes the one used last" do
    peer = peer_with_open_requests(1, 3)
    connection = peer.connection
    stream_id_used_last(connection).should eq 3
    peer.send(data(1, "a" * 100))
    stream_id_used_last(connection).should eq 1
    connection.@streams[1].unacknowledged_bytes.should eq 100
    connection.@streams[3].unacknowledged_bytes.should eq 0
    peer.send(data(3, "b" * 30), data(1, "a"))
    stream_id_used_last(connection).should eq 1
    connection.@streams[1].unacknowledged_bytes.should eq 101
    connection.@streams[3].unacknowledged_bytes.should eq 30
  end

  it_satisfies "H2-API-receive-data-lone-stream", "ignores DATA in flight on a stream the application reset" do
    peer = peer_with_open_requests(1)
    peer.connection.reset_stream(1)
    C.resets(peer.frames).should eq [{1, H2::ErrorCode::Cancel}]
    stream_id_used_last(peer.connection).should be_nil
    # A remembered stream 1 would be answered with a second RST_STREAM.
    peer.send(data(1, "late")).should be_empty
    peer.frames.should be_empty
  end

  it_satisfies "H2-API-receive-data-lone-stream", "answers DATA on a closed stream with STREAM_CLOSED, also once its object serves the next stream" do
    peer = peer_with_open_requests(1)
    connection = peer.connection
    peer.send(data(1, "", end_stream: true))
    # Half-closed (remote): still in the table, and still found.
    stream_id_used_last(connection).should eq 1
    first_stream = connection.@streams[1]
    connection.send_headers(1, C.response, end_stream: true)
    peer.frames
    stream_id_used_last(connection).should be_nil
    peer.request(3, end_stream: false)
    connection.@streams[3].should be(first_stream)
    events = peer.send(data(1, "late"))
    C.of_type(events, H2::DataReceived).should be_empty
    C.resets(peer.frames).should eq [{1, H2::ErrorCode::StreamClosed}]
    connection.@streams[3].unacknowledged_bytes.should eq 0
    C.of_type(peer.send(data(3, "next")), H2::DataReceived).map(&.stream_id).should eq [3]
  end

  it_satisfies "H2-API-receive-data-lone-stream", "answers DATA on a half-closed (remote) stream with STREAM_CLOSED" do
    peer = peer_with_open_requests(1)
    peer.send(data(1, "end", end_stream: true))
    stream_id_used_last(peer.connection).should eq 1
    C.answer(peer, data(1, "late")).should eq "stream 1 StreamClosed"
    stream_id_used_last(peer.connection).should be_nil
  end

  it_satisfies "H2-API-receive-data-lone-stream", "answers DATA on a stream never opened with PROTOCOL_ERROR" do
    peer = peer_with_open_requests(1)
    C.answer(peer, data(5, "early")).should eq "connection ProtocolError"
  end
end
