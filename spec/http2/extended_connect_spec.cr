require "./connection_support"

private alias H2 = Mica::HTTP2
private alias C = ConnectionSpec
private alias Peer = ConnectionSpec::Peer
private alias Rules = Mica::HTTP2::FieldRules

private EXTENDED_CONNECT_LIMITS = H2::ConnectionLimits.custom(allows_extended_connect: true)

private def fields(*pairs : {String, String}) : Array(Mica::HPACK::Header)
  pairs.to_a.map { |pair| C.header(pair[0], pair[1]) }
end

# A WebSocket bootstrap request (RFC 8441 section 5).
private def websocket_connect(path : String = "/chat") : Array(Mica::HPACK::Header)
  fields({":method", "CONNECT"}, {":protocol", "websocket"}, {":scheme", "https"}, {":path", path},
    {":authority", "example.com"}, {"sec-websocket-version", "13"})
end

# Sends *list* on stream 1 of a server with *limits* and returns how the
# connection answered it.
private def answer_to(list : Array(Mica::HPACK::Header), limits : H2::ConnectionLimits = EXTENDED_CONNECT_LIMITS) : String
  peer = Peer.new(limits: limits)
  C.answer(peer, peer.headers(1, list, end_stream: false))
end

# The SETTINGS a fresh server connection with *limits* queues.
private def server_settings(limits : H2::ConnectionLimits) : Array(H2::Setting)
  connection = H2::Connection.new(H2::Role::Server, limits)
  C.frames_of(connection.data_to_send).first.as(H2::SettingsFrame).list_of_settings
end

describe "Mica::HTTP2 extended CONNECT (RFC 8441)" do
  describe "SETTINGS_ENABLE_CONNECT_PROTOCOL" do
    it_satisfies "H2-8441-3-setting", "is sent as 1 by a server whose limits allow extended CONNECT, and only then" do
      enable = H2::Setting.new(H2::SettingId::EnableConnectProtocol, 1_u32)
      server_settings(EXTENDED_CONNECT_LIMITS).should contain enable
      server_settings(H2::ConnectionLimits::PUBLIC_SERVER).map(&.id).should_not contain H2::SettingId::EnableConnectProtocol
      H2::ConnectionLimits::PUBLIC_SERVER.allows_extended_connect?.should be_false
      H2::ConnectionLimits::INTERNAL_SERVER.allows_extended_connect?.should be_false
      H2::ConnectionLimits::CLIENT.allows_extended_connect?.should be_false
      # A client never advertises it, whatever its limits say.
      client = H2::Connection.new(H2::Role::Client, H2::ConnectionLimits.custom(allows_extended_connect: true))
      client.allows_extended_connect?.should be_false
      bytes = client.data_to_send
      settings = C.frames_of(bytes[24, bytes.size - 24]).first.as(H2::SettingsFrame).list_of_settings
      settings.map(&.id).should_not contain H2::SettingId::EnableConnectProtocol
    end

    it_satisfies "H2-8441-3-setting", "ends the connection with PROTOCOL_ERROR when a peer takes 1 back with 0" do
      client = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
      client.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::EnableConnectProtocol, 1_u32)]))
      client.connection.peer_enable_connect_protocol?.should be_true
      answer = C.answer(client, H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::EnableConnectProtocol, 0_u32)]))
      answer.should eq "connection ProtocolError"
    end

    it_satisfies "H2-8441-3-setting", "ends a server's connection with PROTOCOL_ERROR when a client takes 1 back with 0" do
      server = Peer.new(limits: EXTENDED_CONNECT_LIMITS)
      server.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::EnableConnectProtocol, 1_u32)]))
      server.connection.peer_enable_connect_protocol?.should be_true
      answer = C.answer(server, H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::EnableConnectProtocol, 0_u32)]))
      answer.should eq "connection ProtocolError"
    end
  end

  describe "the :protocol pseudo-header (server side)" do
    it_satisfies "H2-8441-4-protocol", "accepts a WebSocket CONNECT once the setting was sent, and reports :protocol" do
      peer = Peer.new(limits: EXTENDED_CONNECT_LIMITS)
      events = peer.request(1, websocket_connect, end_stream: false)
      C.names(events).should eq ["RequestReceived"]
      request = events.first.as(H2::RequestReceived)
      request.headers.find { |header| header.name == ":protocol" }.try(&.value).should eq "websocket"
      # The stream stays open both ways: the response and DATA in each
      # direction carry the tunnel.
      connection = peer.connection
      connection.send_headers(1, C.response)
      connection.send_data(1, "from server".to_slice).should eq 11
      events = peer.send(H2::DataFrame.new(1_u32, "from client".to_slice))
      C.names(events).should eq ["DataReceived"]
      connection.stream_state(1).should eq H2::StreamState::Open
    end

    it_satisfies "H2-8441-4-protocol", "rejects :protocol from a client when the server did not send the setting" do
      answer_to(websocket_connect, H2::ConnectionLimits::PUBLIC_SERVER).should eq "stream 1 ProtocolError"
      Rules.check_request(websocket_connect).violation.should eq ":protocol without SETTINGS_ENABLE_CONNECT_PROTOCOL"
    end

    it_satisfies "H2-8441-4-protocol", "rejects :protocol on a request that is not CONNECT" do
      list = fields({":method", "GET"}, {":protocol", "websocket"}, {":scheme", "https"}, {":path", "/chat"},
        {":authority", "example.com"})
      answer_to(list).should eq "stream 1 ProtocolError"
      Rules.check_request(list, allows_extended_connect: true).violation.should eq ":protocol on a GET request"
    end

    it_satisfies "H2-8441-4-protocol", "needs :scheme, :path and :authority on an extended CONNECT, and one :protocol" do
      Rules.check_request(websocket_connect, allows_extended_connect: true).valid?.should be_true
      {":scheme", ":path", ":authority"}.each do |name|
        list = websocket_connect.reject { |header| header.name == name }
        Rules.check_request(list, allows_extended_connect: true).valid?.should be_false
        answer_to(list).should eq "stream 1 ProtocolError"
      end
      twice = websocket_connect
      twice.insert(1, C.header(":protocol", "websocket"))
      Rules.check_request(twice, allows_extended_connect: true).violation.should eq "Duplicate :protocol"
      # A plain CONNECT keeps the rules of RFC 9113 section 8.5.
      answer_to(fields({":method", "CONNECT"}, {":authority", "example.com:443"})).should eq "ok"
      answer_to(fields({":method", "CONNECT"}, {":authority", "a:1"}, {":path", "/"})).should eq "stream 1 ProtocolError"
    end
  end

  describe "a client" do
    it_satisfies "H2-8441-client", "sends :protocol only after the server's SETTINGS_ENABLE_CONNECT_PROTOCOL 1" do
      client = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
      connection = client.connection
      expect_raises(H2::ConnectionStateError, /SETTINGS_ENABLE_CONNECT_PROTOCOL/) do
        connection.send_headers(1, websocket_connect)
      end
      connection.stream_state(1).should eq H2::StreamState::Idle
      client.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::EnableConnectProtocol, 1_u32)]))
      client.frames
      connection.send_headers(1, websocket_connect)
      client.header_blocks(client.frames).should eq [websocket_connect]
      # The 200 opens the tunnel; the stream stays open both ways.
      events = client.send(client.headers(1, C.response, end_stream: false), H2::DataFrame.new(1_u32, "hi".to_slice))
      C.names(events).should eq ["ResponseReceived", "DataReceived"]
      connection.send_data(1, "ho".to_slice).should eq 2
      connection.stream_state(1).should eq H2::StreamState::Open
    end
  end
end
