module Mica::HTTP2
  # The field rules of RFC 9113 sections 8.2 and 8.3, which make a request
  # or response malformed (a stream error of type PROTOCOL_ERROR). The
  # connection core applies them to every header block it receives; they
  # are public so an HTTP/1.1-to-HTTP/2 bridge can check fields the same
  # way.
  #
  # ```
  # list = [Mica::HPACK::Header.new(":method", "GET"), Mica::HPACK::Header.new(":path", "/")]
  # Mica::HTTP2::FieldRules.check_request(list).violation # => "Request has no :scheme"
  # ```
  module FieldRules
    # Fields that only mean something to one HTTP/1.1 connection (section
    # 8.2.2).
    CONNECTION_SPECIFIC_NAMES = {"connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade"}

    # The request pseudo-header fields (section 8.3.1).
    REQUEST_PSEUDO_NAMES = {":method", ":scheme", ":authority", ":path"}

    # What checking one header block found: the first rule it breaks, or
    # nil, and the `content-length` it declares, or nil.
    record Result, violation : String?, content_length : Int64? = nil do
      # Returns true when the block breaks no rule.
      def valid? : Bool
        @violation.nil?
      end
    end

    # The first outbound violation or the declared number of DATA bytes.
    # The receive path keeps its public Int64 result and 18-digit limit.
    record OutboundResult, violation : String?, content_length : UInt64? = nil

    # The pseudo-header field of an extended CONNECT request (RFC 8441
    # section 4), which names the protocol the stream's tunnel carries.
    PROTOCOL_PSEUDO_NAME = ":protocol"

    # Checks a request's header block (section 8.3.1).
    #
    # With *allows_extended_connect* (a server that sent
    # SETTINGS_ENABLE_CONNECT_PROTOCOL 1) a CONNECT request may carry
    # `:protocol`, and then needs `:scheme`, `:path` and `:authority` as
    # well (RFC 8441 section 4). Without it, or on any other method,
    # `:protocol` makes the request malformed.
    def self.check_request(list_of_headers : Array(HPACK::Header), allows_extended_connect : Bool = false) : Result
      check_request_fields(list_of_headers, allows_extended_connect, Result) do |earlier, value|
        merge_content_length(earlier, value)
      end
    end

    # Checks an outgoing request, accepting a decimal length through UInt64::MAX.
    def self.check_outbound_request(list_of_headers : Array(HPACK::Header), allows_extended_connect : Bool) : OutboundResult
      check_request_fields(list_of_headers, allows_extended_connect, OutboundResult) do |earlier, value|
        merge_outbound_content_length(earlier, value)
      end
    end

    private def self.check_request_fields(list_of_headers : Array(HPACK::Header), allows_extended_connect : Bool,
                                          result_type : T.class, &) : T forall T
      method = scheme = authority = path = host = protocol = nil
      content_length = nil
      regular_seen = false
      list_of_headers.each do |header|
        name = header.name
        if violation = field_violation(header)
          return result_type.new(violation)
        end
        if name.starts_with?(':')
          return result_type.new("Pseudo-header field #{name} after a regular field") if regular_seen
          case name
          when ":method"
            return result_type.new("Duplicate :method") if method
            method = header.value
          when ":scheme"
            return result_type.new("Duplicate :scheme") if scheme
            scheme = header.value
          when ":authority"
            return result_type.new("Duplicate :authority") if authority
            authority = header.value
          when ":path"
            return result_type.new("Duplicate :path") if path
            path = header.value
          when PROTOCOL_PSEUDO_NAME
            unless allows_extended_connect
              return result_type.new(":protocol without SETTINGS_ENABLE_CONNECT_PROTOCOL")
            end
            return result_type.new("Duplicate :protocol") if protocol
            protocol = header.value
          else
            return result_type.new("Pseudo-header field #{name} is not a request field")
          end
          next
        end
        regular_seen = true
        if violation = regular_field_violation(header)
          return result_type.new(violation)
        end
        case name
        when "host"
          return result_type.new("Duplicate host") if host
          host = header.value
        when "content-length"
          parsed = yield content_length, header.value
          return result_type.new("Invalid content-length #{header.value.inspect}") unless parsed
          content_length = parsed
        end
      end
      return result_type.new("Request has no :method") unless method
      return result_type.new(":protocol on a #{method} request") if protocol && method != "CONNECT"
      if method == "CONNECT" && !protocol
        # Section 8.5: CONNECT carries only :method and :authority.
        return result_type.new("CONNECT request has no :authority") unless authority
        return result_type.new("CONNECT request carries :scheme or :path") if scheme || path
      else
        return result_type.new("Request has no :scheme") unless scheme
        return result_type.new("Request has no :path") unless path
        return result_type.new("Extended CONNECT request has no :authority") if protocol && !authority
        if scheme == "http" || scheme == "https"
          return result_type.new("Empty :path") if path.empty?
          unless path.starts_with?('/') || (path == "*" && method == "OPTIONS")
            return result_type.new(":path #{path.inspect} is neither origin-form nor * for OPTIONS")
          end
        end
      end
      if authority
        return result_type.new(":authority carries userinfo") if authority.includes?('@')
        if host && !host.compare(authority, case_insensitive: true).zero?
          return result_type.new("host #{host.inspect} differs from :authority #{authority.inspect}")
        end
      end
      result_type.new(nil, content_length)
    end

    # Checks a response's header block (section 8.3.2).
    def self.check_response(list_of_headers : Array(HPACK::Header)) : Result
      check_response_fields(list_of_headers, Result) do |earlier, value|
        merge_content_length(earlier, value)
      end
    end

    # Checks an outgoing response, accepting a decimal length through UInt64::MAX.
    def self.check_outbound_response(list_of_headers : Array(HPACK::Header)) : OutboundResult
      check_response_fields(list_of_headers, OutboundResult) do |earlier, value|
        merge_outbound_content_length(earlier, value)
      end
    end

    private def self.check_response_fields(list_of_headers : Array(HPACK::Header), result_type : T.class, &) : T forall T
      status = nil
      content_length = nil
      regular_seen = false
      list_of_headers.each do |header|
        name = header.name
        if violation = field_violation(header)
          return result_type.new(violation)
        end
        if name.starts_with?(':')
          return result_type.new("Pseudo-header field #{name} after a regular field") if regular_seen
          return result_type.new("Pseudo-header field #{name} is not a response field") unless name == ":status"
          return result_type.new("Duplicate :status") if status
          status = header.value
          next
        end
        regular_seen = true
        if violation = regular_field_violation(header)
          return result_type.new(violation)
        end
        if name == "content-length"
          parsed = yield content_length, header.value
          return result_type.new("Invalid content-length #{header.value.inspect}") unless parsed
          content_length = parsed
        end
      end
      return result_type.new("Response has no :status") unless status
      # Scan the three ASCII bytes in place so checking a response needs no iterator object.
      unless status.bytesize == 3 && status.byte_at(0) != '0'.ord && status.to_slice.all? { |byte| '0'.ord <= byte <= '9'.ord }
        return result_type.new(":status #{status.inspect} is not a three-digit code")
      end
      result_type.new(nil, content_length)
    end

    # Checks a trailer block: regular fields only (section 8.1).
    def self.check_trailers(list_of_headers : Array(HPACK::Header)) : Result
      list_of_headers.each do |header|
        if violation = field_violation(header)
          return Result.new(violation)
        end
        return Result.new("Pseudo-header field #{header.name} in trailers") if header.name.starts_with?(':')
        if violation = regular_field_violation(header)
          return Result.new(violation)
        end
      end
      Result.new(nil)
    end

    # Returns the rule of section 8.2.1 that *header*'s name or value
    # breaks, or nil (`HPACK::Header#syntax_violation`). A field marked
    # `HPACK::Header#known_well_formed?` (one taken from the static table, or
    # from the dynamic table after it was checked on the way in) is not
    # scanned again; a literal field is scanned in full.
    def self.field_violation(header : HPACK::Header) : String?
      return nil if header.known_well_formed?
      header.syntax_violation
    end

    # Returns the rule of section 8.2.2 a regular field breaks, or nil:
    # connection-specific fields are forbidden and TE may only be
    # "trailers".
    def self.regular_field_violation(header : HPACK::Header) : String?
      name = header.name
      return "Connection-specific field #{name}" if CONNECTION_SPECIFIC_NAMES.includes?(name)
      return "TE field with a value other than trailers" if name == "te" && header.value != "trailers"
      nil
    end

    # Each outgoing field is one decimal number. Check before multiplying
    # so overflow follows the same refusal path as a non-digit.
    private def self.merge_outbound_content_length(earlier : UInt64?, value : String) : UInt64?
      return if value.empty?
      length = 0_u64
      value.each_byte do |byte|
        return unless '0'.ord.to_u8 <= byte <= '9'.ord.to_u8
        digit = (byte - '0'.ord.to_u8).to_u64
        return if length > (UInt64::MAX - digit) // 10_u64
        length = length * 10_u64 + digit
      end
      return if earlier && earlier != length
      length
    end

    # Parses a `content-length` value, which may repeat one length in a
    # comma-separated list (RFC 9110, section 8.6), and merges it with an
    # earlier one. Returns nil when it is not a length or disagrees.
    #
    # Reads the bytes in place, making no substring.
    def self.merge_content_length(earlier : Int64?, value : String) : Int64?
      length = earlier
      bytes = value.to_slice
      part_start = 0
      loop do
        part_end = bytes.index(','.ord.to_u8, part_start) || bytes.size
        digits_start = part_start
        digits_end = part_end
        while digits_start < digits_end && bytes[digits_start] == ' '.ord
          digits_start += 1
        end
        while digits_end > digits_start && bytes[digits_end - 1] == ' '.ord
          digits_end -= 1
        end
        digit_count = digits_end - digits_start
        return nil if digit_count == 0 || digit_count > 18
        parsed = 0_i64
        (digits_start...digits_end).each do |index|
          byte = bytes[index]
          return nil unless '0'.ord <= byte <= '9'.ord
          parsed = parsed * 10 + (byte - '0'.ord)
        end
        return nil if length && length != parsed
        length = parsed
        break if part_end == bytes.size
        part_start = part_end + 1
      end
      length
    end

    # Parses an RFC 9218 `priority` field value: returns the urgency (0 to
    # 7, default 3) and the incremental flag (default false). Members it
    # does not know, and values out of range, are ignored, as RFC 9218
    # section 4 requires.
    def self.parse_priority(value : String) : {Int32, Bool}
      urgency = 3
      incremental = false
      value.split(',') do |member|
        key, _, item = member.strip(" \t").partition('=')
        case key
        when "u"
          if item.size == 1 && '0' <= item[0] <= '7'
            urgency = item.to_i
          end
        when "i"
          case item
          when "", "?1" then incremental = true
          when "?0"     then incremental = false
          end
        end
      end
      {urgency, incremental}
    end
  end
end
