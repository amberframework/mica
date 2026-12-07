module Mica::HPACK
  # The 61 entries of RFC 7541 Appendix A, indexed from 1. Each is
  # well-formed, so each carries `Header#known_well_formed?`.
  module StaticTable
    ENTRIES = {
      Header.new(":authority", "").with_syntax_checked,
      Header.new(":method", "GET").with_syntax_checked,
      Header.new(":method", "POST").with_syntax_checked,
      Header.new(":path", "/").with_syntax_checked,
      Header.new(":path", "/index.html").with_syntax_checked,
      Header.new(":scheme", "http").with_syntax_checked,
      Header.new(":scheme", "https").with_syntax_checked,
      Header.new(":status", "200").with_syntax_checked,
      Header.new(":status", "204").with_syntax_checked,
      Header.new(":status", "206").with_syntax_checked,
      Header.new(":status", "304").with_syntax_checked,
      Header.new(":status", "400").with_syntax_checked,
      Header.new(":status", "404").with_syntax_checked,
      Header.new(":status", "500").with_syntax_checked,
      Header.new("accept-charset", "").with_syntax_checked,
      Header.new("accept-encoding", "gzip, deflate").with_syntax_checked,
      Header.new("accept-language", "").with_syntax_checked,
      Header.new("accept-ranges", "").with_syntax_checked,
      Header.new("accept", "").with_syntax_checked,
      Header.new("access-control-allow-origin", "").with_syntax_checked,
      Header.new("age", "").with_syntax_checked,
      Header.new("allow", "").with_syntax_checked,
      Header.new("authorization", "").with_syntax_checked,
      Header.new("cache-control", "").with_syntax_checked,
      Header.new("content-disposition", "").with_syntax_checked,
      Header.new("content-encoding", "").with_syntax_checked,
      Header.new("content-language", "").with_syntax_checked,
      Header.new("content-length", "").with_syntax_checked,
      Header.new("content-location", "").with_syntax_checked,
      Header.new("content-range", "").with_syntax_checked,
      Header.new("content-type", "").with_syntax_checked,
      Header.new("cookie", "").with_syntax_checked,
      Header.new("date", "").with_syntax_checked,
      Header.new("etag", "").with_syntax_checked,
      Header.new("expect", "").with_syntax_checked,
      Header.new("expires", "").with_syntax_checked,
      Header.new("from", "").with_syntax_checked,
      Header.new("host", "").with_syntax_checked,
      Header.new("if-match", "").with_syntax_checked,
      Header.new("if-modified-since", "").with_syntax_checked,
      Header.new("if-none-match", "").with_syntax_checked,
      Header.new("if-range", "").with_syntax_checked,
      Header.new("if-unmodified-since", "").with_syntax_checked,
      Header.new("last-modified", "").with_syntax_checked,
      Header.new("link", "").with_syntax_checked,
      Header.new("location", "").with_syntax_checked,
      Header.new("max-forwards", "").with_syntax_checked,
      Header.new("proxy-authenticate", "").with_syntax_checked,
      Header.new("proxy-authorization", "").with_syntax_checked,
      Header.new("range", "").with_syntax_checked,
      Header.new("referer", "").with_syntax_checked,
      Header.new("refresh", "").with_syntax_checked,
      Header.new("retry-after", "").with_syntax_checked,
      Header.new("server", "").with_syntax_checked,
      Header.new("set-cookie", "").with_syntax_checked,
      Header.new("strict-transport-security", "").with_syntax_checked,
      Header.new("transfer-encoding", "").with_syntax_checked,
      Header.new("user-agent", "").with_syntax_checked,
      Header.new("vary", "").with_syntax_checked,
      Header.new("via", "").with_syntax_checked,
      Header.new("www-authenticate", "").with_syntax_checked,
    }

    # The number of entries (61).
    SIZE = ENTRIES.size

    # The lowest index of each name.
    NAME_INDEX = begin
      index = {} of String => Int32
      ENTRIES.each_with_index { |entry, offset| index[entry.name] = offset + 1 unless index.has_key?(entry.name) }
      index
    end

    # The index of each entry, keyed by name and value.
    FIELD_INDEX = begin
      index = {} of {String, String} => Int32
      ENTRIES.each_with_index { |entry, offset| index[{entry.name, entry.value}] = offset + 1 }
      index
    end

    # Returns the entry at the 1-based *index* (1 to 61).
    def self.[](index : Int32) : Header
      ENTRIES[index - 1]
    end
  end
end
