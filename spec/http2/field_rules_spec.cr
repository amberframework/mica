require "./connection_support"

private alias H2 = Mica::HTTP2
private alias C = ConnectionSpec
private alias Rules = Mica::HTTP2::FieldRules

private def request_with(*extra : {String, String}) : Array(Mica::HPACK::Header)
  C.request + extra.to_a.map { |pair| C.header(pair[0], pair[1]) }
end

private def fields(*pairs : {String, String}) : Array(Mica::HPACK::Header)
  pairs.to_a.map { |pair| C.header(pair[0], pair[1]) }
end

# Sends *list* as a request and returns how the connection answered it.
private def answer_to(list : Array(Mica::HPACK::Header)) : String
  peer = C::Peer.new
  C.answer(peer, peer.headers(1, list))
end

describe Mica::HTTP2::FieldRules do
  describe ".field_violation" do
    it_satisfies "H2-9113-8.2.1-names", "rejects names that are empty, uppercase, or hold controls, space, DEL, non-ASCII or an inner colon" do
      Rules.field_violation(C.header("x-ok_name.1~", "v")).should be_nil
      ["", "X-Upper", "a b", "a\tb", "a\u0000", "café", "a\u007f", "a:b"].each do |name|
        Rules.field_violation(C.header(name, "v")).should_not be_nil
        answer_to(request_with({name, "v"})).should eq "stream 1 ProtocolError" unless name.empty?
      end
      answer_to(request_with({"", "v"})).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2-9113-8.2.1-values", "rejects values with NUL, CR or LF, or leading or trailing whitespace" do
      Rules.field_violation(C.header("a", "inner space\tand tab ok")).should be_nil
      Rules.field_violation(C.header("a", "")).should be_nil
      ["a\u0000b", "a\rb", "a\nb", " a", "a ", "\ta", "a\t"].each do |value|
        Rules.field_violation(C.header("x", value)).should_not be_nil
        answer_to(request_with({"x", value})).should eq "stream 1 ProtocolError"
      end
    end
  end

  describe "with a field taken from an HPACK table" do
    it_satisfies "H2-9113-8.2.1-values", "scans a marked field again once copy_with changes its name or value" do
      marked = Mica::HPACK::StaticTable[2]
      marked.known_well_formed?.should be_true
      Rules.field_violation(marked).should be_nil
      list_of_copies = [marked.copy_with(value: "GET\r\nx: y"), marked.copy_with(name: "Bad Name"), marked.copy_with(value: " v")]
      list_of_copies.each do |copy|
        copy.known_well_formed?.should be_false
        Rules.field_violation(copy).should_not be_nil
      end
    end

    it_satisfies "H2-9113-8.2.1-values", "refuses a malformed literal, and again when a later request names it by index" do
      peer = C::Peer.new
      list = request_with({"x-bad", " v"})
      C.answer(peer, peer.headers(1, list)).should eq "stream 1 ProtocolError"
      # The peer's encoder indexed the field, so this block names it by index.
      C.answer(peer, peer.headers(3, list)).should eq "stream 3 ProtocolError"
    end
  end

  describe ".check_request" do
    it_satisfies "H2-9113-8.2.2-connection", "rejects every connection-specific field" do
      Rules::CONNECTION_SPECIFIC_NAMES.each do |name|
        Rules.check_request(request_with({name, "x"})).valid?.should be_false
        answer_to(request_with({name, "x"})).should eq "stream 1 ProtocolError"
      end
    end

    it_satisfies "H2-9113-8.2.2-te", "accepts TE only as trailers" do
      Rules.check_request(request_with({"te", "trailers"})).valid?.should be_true
      answer_to(request_with({"te", "trailers"})).should eq "ok"
      answer_to(request_with({"te", "gzip"})).should eq "stream 1 ProtocolError"
      answer_to(request_with({"te", "trailers, deflate"})).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2-9113-8.3-pseudo-order", "takes pseudo-header fields first, once each, and only the request ones" do
      answer_to([C.header("x", "y")] + C.request).should eq "stream 1 ProtocolError"
      answer_to(C.request + [C.header(":method", "POST")]).should eq "stream 1 ProtocolError"
      %w(:method :scheme :path :authority).each do |name|
        answer_to(C.request + [C.header(name, "x")]).should eq "stream 1 ProtocolError"
      end
      answer_to(C.request + [C.header(":status", "200")]).should eq "stream 1 ProtocolError"
      answer_to(C.request + [C.header(":protocol", "websocket")]).should eq "stream 1 ProtocolError"
      answer_to(C.request + [C.header(":unknown", "x")]).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2-9113-8.3.1-required", "requires :method, :scheme and :path" do
      answer_to(fields({":scheme", "https"}, {":path", "/"})).should eq "stream 1 ProtocolError"
      answer_to(fields({":method", "GET"}, {":path", "/"})).should eq "stream 1 ProtocolError"
      answer_to(fields({":method", "GET"}, {":scheme", "https"})).should eq "stream 1 ProtocolError"
      # :authority may be left out.
      answer_to(fields({":method", "GET"}, {":scheme", "https"}, {":path", "/"})).should eq "ok"
    end

    it_satisfies "H2-9113-8.3.1-path", "rejects an empty :path, and one that is neither origin-form nor * for OPTIONS" do
      answer_to(fields({":method", "GET"}, {":scheme", "https"}, {":path", ""})).should eq "stream 1 ProtocolError"
      answer_to(fields({":method", "GET"}, {":scheme", "http"}, {":path", "index"})).should eq "stream 1 ProtocolError"
      answer_to(fields({":method", "GET"}, {":scheme", "https"}, {":path", "*"})).should eq "stream 1 ProtocolError"
      answer_to(fields({":method", "OPTIONS"}, {":scheme", "https"}, {":path", "*"})).should eq "ok"
      # Other schemes keep their own path rules.
      answer_to(fields({":method", "GET"}, {":scheme", "urn"}, {":path", "x"})).should eq "ok"
    end

    it_satisfies "H2-9113-8.3.1-authority-host", "rejects host that differs from :authority and userinfo in :authority" do
      answer_to(request_with({"host", "example.com"})).should eq "ok"
      answer_to(request_with({"host", "EXAMPLE.com"})).should eq "ok"
      answer_to(request_with({"host", "evil.example"})).should eq "stream 1 ProtocolError"
      answer_to(request_with({"host", "example.com"}, {"host", "example.com"})).should eq "stream 1 ProtocolError"
      answer_to(fields({":method", "GET"}, {":scheme", "https"}, {":path", "/"}, {":authority", "user@example.com"}))
        .should eq "stream 1 ProtocolError"
      # Without :authority, host stands alone.
      answer_to(fields({":method", "GET"}, {":scheme", "https"}, {":path", "/"}, {"host", "a.example"})).should eq "ok"
    end

    it_satisfies "H2-9113-8.5-connect", "takes CONNECT with :authority only" do
      answer_to(fields({":method", "CONNECT"}, {":authority", "example.com:443"})).should eq "ok"
      answer_to(fields({":method", "CONNECT"})).should eq "stream 1 ProtocolError"
      answer_to(fields({":method", "CONNECT"}, {":authority", "a:1"}, {":path", "/"})).should eq "stream 1 ProtocolError"
      answer_to(fields({":method", "CONNECT"}, {":authority", "a:1"}, {":scheme", "https"})).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2-9113-8.1.1-content-length", "parses content-length, repeated or listed, and rejects anything else" do
      Rules.check_request(request_with({"content-length", "12"})).content_length.should eq 12
      Rules.check_request(request_with({"content-length", "12, 12"})).content_length.should eq 12
      Rules.check_request(request_with({"content-length", "12"}, {"content-length", "12"})).content_length.should eq 12
      ["-1", "+1", "1.0", "", "12, 13", "0x10", "1" * 19].each do |value|
        Rules.check_request(request_with({"content-length", value})).valid?.should be_false
      end
      Rules.check_request(request_with({"content-length", "1"}, {"content-length", "2"})).valid?.should be_false
    end
  end

  describe ".check_response" do
    it_satisfies "H2-9113-8.3.2-status", "requires one three-digit :status and no request pseudo-header fields" do
      Rules.check_response(fields({":status", "200"}, {"content-length", "3"})).content_length.should eq 3
      Rules.check_response(fields({":status", "204"})).valid?.should be_true
      [fields({"x", "y"}), fields({":status", "20"}), fields({":status", "abc"}), fields({":status", "099"}),
       fields({":status", "200"}, {":status", "200"}), fields({":status", "200"}, {":path", "/"}),
       fields({"x", "y"}, {":status", "200"}), fields({":status", "200"}, {"connection", "close"})].each do |list|
        Rules.check_response(list).valid?.should be_false
      end
    end
  end

  describe ".check_trailers" do
    it_satisfies "H2-9113-8.1-trailers", "takes regular fields only in trailers" do
      Rules.check_trailers(fields({"grpc-status", "0"})).valid?.should be_true
      Rules.check_trailers(fields({":status", "200"})).valid?.should be_false
      Rules.check_trailers(fields({"transfer-encoding", "chunked"})).valid?.should be_false
      Rules.check_trailers(fields({"Bad", "x"})).valid?.should be_false
    end
  end
end
