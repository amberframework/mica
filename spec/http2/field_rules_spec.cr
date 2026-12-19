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
    context "with repeated values" do
      it_satisfies "H2-9113-8.1.1-content-length", "keeps incoming list handling" do
        Rules.check_request(request_with({"content-length", "5,5"})).content_length.should eq 5
      end
    end

    context "at the boundary: 18 digits" do
      it_satisfies "H2-9113-8.1.1-content-length", "counts all 18 digits including leading zeros" do
        Rules.check_request(request_with({"content-length", "000000000000000007"})).content_length.should eq 7
      end
    end

    context "just past the boundary: 19 digits" do
      it_satisfies "H2-9113-8.1.1-content-length", "rejects a padded seven on receipt" do
        result = Rules.check_request(request_with({"content-length", "0000000000000000007"}))
        result.valid?.should be_false
        result.violation.should eq "Invalid content-length \"0000000000000000007\""
      end
    end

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
    context "with repeated values" do
      it_satisfies "H2-9113-8.1.1-content-length", "keeps incoming list handling" do
        Rules.check_response(fields({":status", "200"}, {"content-length", "5,5"})).content_length.should eq 5
      end
    end

    context "at the boundary: 18 digits" do
      it_satisfies "H2-9113-8.1.1-content-length", "counts all 18 digits including leading zeros" do
        Rules.check_response(fields({":status", "200"}, {"content-length", "000000000000000007"})).content_length.should eq 7
      end
    end

    context "just past the boundary: 19 digits" do
      it_satisfies "H2-9113-8.1.1-content-length", "rejects a padded seven on receipt" do
        result = Rules.check_response(fields({":status", "200"}, {"content-length", "0000000000000000007"}))
        result.valid?.should be_false
        result.violation.should eq "Invalid content-length \"0000000000000000007\""
      end
    end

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

  describe "boundaries" do
    describe ".check_outbound_response" do
      context "with repeated fields" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "distinguishes absence from zero and accepts equal repetitions" do
          Rules.check_outbound_response(C.response).content_length.should be_nil
          zero = fields({":status", "200"}, {"content-length", "000"}, {"content-length", "0"})
          Rules.check_outbound_response(zero).content_length.should eq 0_u64
        end
      end

      context "at the boundary: UInt64::MAX" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "checks a padded maximum without allocating" do
          response = fields({":status", "200"}, {"content-length", "00018446744073709551615"})
          Rules.check_outbound_response(response).content_length.should eq UInt64::MAX
          before = GC.stats.total_bytes
          100.times do
            Rules.check_outbound_response(response).content_length.should eq UInt64::MAX
          end
          (GC.stats.total_bytes - before).should eq 0_u64
        end
      end

      context "just past the boundary: conflicting lengths or a padded overflow" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "refuses unequal repetitions and overflow even with leading zeros" do
          conflict = fields({":status", "200"}, {"content-length", "7"}, {"content-length", "8"})
          result = Rules.check_outbound_response(conflict)
          result.violation.should eq "Invalid content-length \"8\""
          result.content_length.should be_nil

          overflow = fields({":status", "200"}, {"content-length", "00018446744073709551616"})
          result = Rules.check_outbound_response(overflow)
          result.violation.should eq "Invalid content-length \"00018446744073709551616\""
          result.content_length.should be_nil
        end
      end
    end

    describe ".check_outbound_request" do
      context "with a missing length" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "leaves the request length absent" do
          Rules.check_outbound_request(C.request, allows_extended_connect: false).content_length.should be_nil
        end
      end

      context "at the boundary: UInt64::MAX" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "accepts matching padded and unpadded maximum values" do
          maximum = request_with({"content-length", "00018446744073709551615"}, {"content-length", "18446744073709551615"})
          Rules.check_outbound_request(maximum, allows_extended_connect: false).content_length.should eq UInt64::MAX
        end
      end

      context "just past the boundary: maximum plus one" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "reports the original overflowing request length" do
          request = request_with({"content-length", "18446744073709551616"})
          result = Rules.check_outbound_request(request, allows_extended_connect: false)
          result.violation.should eq "Invalid content-length \"18446744073709551616\""
          result.content_length.should be_nil
        end
      end
    end

    describe "content-length of 1 to 18 digits (RFC 9113 8.1.1)" do
      context "at the boundary: 0 and 18 nines" do
        it_satisfies "H2-9113-8.1.1-content-length", "takes content-length 0 and 999999999999999999" do
          Rules.check_request(request_with({"content-length", "0"})).content_length.should eq 0
          Rules.check_request(request_with({"content-length", "9" * 18})).content_length.should eq 999_999_999_999_999_999_i64
          Rules.check_response(fields({":status", "200"}, {"content-length", "9" * 18})).content_length.should eq 999_999_999_999_999_999_i64
          answer_to(request_with({"content-length", "0"})).should eq "ok"
        end
      end

      context "just past the boundary: no digits and 19 digits" do
        it_satisfies "H2-9113-8.1.1-content-length", "refuses an empty content-length and one of 19 digits" do
          {"", "1" + "0" * 18}.each do |value|
            Rules.check_request(request_with({"content-length", value})).violation.should eq "Invalid content-length #{value.inspect}"
            Rules.check_response(fields({":status", "200"}, {"content-length", value})).violation
              .should eq "Invalid content-length #{value.inspect}"
            answer_to(request_with({"content-length", value})).should eq "stream 1 ProtocolError"
          end
        end
      end
    end

    describe ":status of three digits, 100 to 999 (RFC 9113 8.3.2)" do
      context "at the boundary: 100 and 999" do
        it_satisfies "H2-9113-8.3.2-status", "takes :status 100 and 999" do
          {"100", "999"}.each do |status|
            Rules.check_response(fields({":status", status})).violation.should be_nil
          end
          client = C::Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
          client.connection.send_headers(1, C.request, end_stream: true)
          events = client.send(client.headers(1, C.response("100"), end_stream: false))
          C.names(events).should eq ["InformationalResponseReceived"]
          events = client.send(client.headers(1, C.response("999"), end_stream: true))
          C.names(events).should eq ["ResponseReceived", "StreamEnded"]
        end
      end

      context "just past the boundary: 099 and 1000" do
        it_satisfies "H2-9113-8.3.2-status", "refuses :status 099 and 1000" do
          {"099", "1000"}.each do |status|
            Rules.check_response(fields({":status", status})).violation.should eq ":status #{status.inspect} is not a three-digit code"
            client = C::Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
            client.connection.send_headers(1, C.request, end_stream: true)
            C.answer(client, client.headers(1, C.response(status))).should eq "stream 1 ProtocolError"
          end
        end
      end
    end

    describe "field name bytes 0x21-0x40 and 0x5b-0x7e (RFC 9113 8.2.1)" do
      context "at the boundary: 0x21, 0x40, 0x5b and 0x7e, and a leading colon" do
        it_satisfies "H2-9113-8.2.1-names", "takes names holding the first and last byte of each allowed range" do
          {0x21_u8, 0x40_u8, 0x5b_u8, 0x7e_u8}.each do |byte|
            name = String.new(Bytes['x'.ord.to_u8, byte])
            Rules.field_violation(C.header(name, "v")).should be_nil
            answer_to(request_with({name, "v"})).should eq "ok"
          end
          Rules.field_violation(C.header(":path", "/")).should be_nil
        end
      end

      context "just past the boundary: 0x20, 0x41, 0x5a and 0x7f, 0xff and an inner colon" do
        it_satisfies "H2-9113-8.2.1-names", "refuses names holding the byte next to each allowed range" do
          {0x20_u8, 0x41_u8, 0x5a_u8, 0x7f_u8, 0x80_u8, 0xff_u8, 0x3a_u8}.each do |byte|
            name = String.new(Bytes['x'.ord.to_u8, byte])
            Rules.field_violation(C.header(name, "v"))
              .should eq "Field name #{name.inspect} holds byte 0x#{byte.to_s(16).rjust(2, '0')}"
            answer_to(request_with({name, "v"})).should eq "stream 1 ProtocolError"
          end
          Rules.field_violation(C.header("", "v")).should eq "Empty field name"
        end
      end
    end

    describe "field value bytes (RFC 9113 8.2.1)" do
      context "at the boundary: the bytes next to NUL, LF and CR, and inner whitespace" do
        it_satisfies "H2-9113-8.2.1-values", "takes 0x01, 0x0b, 0x0c, 0x0e, 0x7f, 0xff and inner SP and HTAB" do
          {0x01_u8, 0x09_u8, 0x0b_u8, 0x0c_u8, 0x0e_u8, 0x20_u8, 0x7f_u8, 0xff_u8}.each do |byte|
            value = String.new(Bytes['a'.ord.to_u8, byte, 'b'.ord.to_u8])
            Rules.field_violation(C.header("x", value)).should be_nil
            answer_to(request_with({"x", value})).should eq "ok"
          end
          {"", "a"}.each { |value| Rules.field_violation(C.header("x", value)).should be_nil }
        end
      end

      context "just past the boundary: NUL, LF and CR, and SP or HTAB at either end" do
        it_satisfies "H2-9113-8.2.1-values", "refuses NUL, LF and CR, and a value that starts or ends with SP or HTAB" do
          {0x00_u8, 0x0a_u8, 0x0d_u8}.each do |byte|
            value = String.new(Bytes['a'.ord.to_u8, byte, 'b'.ord.to_u8])
            Rules.field_violation(C.header("x", value)).should eq "Field x has a NUL, CR or LF in its value"
            answer_to(request_with({"x", value})).should eq "stream 1 ProtocolError"
          end
          {" a", "a ", "\ta", "a\t", " ", "\t"}.each do |value|
            Rules.field_violation(C.header("x", value)).should eq "Field x value starts or ends with whitespace"
            answer_to(request_with({"x", value})).should eq "stream 1 ProtocolError"
          end
        end
      end
    end
  end

  describe ".parse_priority" do
    context "at the boundary: urgency 0 and 7" do
      it_satisfies "H2-9218-priority", "reports urgency 0 and 7" do
        {0, 7}.each do |urgency|
          Rules.parse_priority("u=#{urgency}").should eq({urgency, false})
          peer = C::Peer.new
          events = peer.request(1, C.request + [C.header("priority", "u=#{urgency}")])
          priority = C.of_type(events, H2::PriorityUpdated).first
          {priority.stream_id, priority.urgency, priority.incremental?}.should eq({1, urgency, false})
        end
      end
    end

    context "just past the boundary: urgency -1 and 8" do
      it_satisfies "H2-9218-priority", "ignores urgency -1 and 8, keeping the default 3" do
        {"-1", "8"}.each do |urgency|
          Rules.parse_priority("u=#{urgency}").should eq({3, false})
          Rules.parse_priority("u=#{urgency}, i").should eq({3, true})
          peer = C::Peer.new
          events = peer.request(1, C.request + [C.header("priority", "u=#{urgency}")])
          priority = C.of_type(events, H2::PriorityUpdated).first
          {priority.urgency, priority.incremental?}.should eq({3, false})
        end
      end
    end
  end
end
