module Mica::HPACK
  # The 61 entries of RFC 7541 Appendix A, indexed from 1. Each is
  # well-formed, so each carries `Header#known_well_formed?`.
  module StaticTable
    ENTRIES = {
      Header.new(":authority", "", known_well_formed: true),
      Header.new(":method", "GET", known_well_formed: true),
      Header.new(":method", "POST", known_well_formed: true),
      Header.new(":path", "/", known_well_formed: true),
      Header.new(":path", "/index.html", known_well_formed: true),
      Header.new(":scheme", "http", known_well_formed: true),
      Header.new(":scheme", "https", known_well_formed: true),
      Header.new(":status", "200", known_well_formed: true),
      Header.new(":status", "204", known_well_formed: true),
      Header.new(":status", "206", known_well_formed: true),
      Header.new(":status", "304", known_well_formed: true),
      Header.new(":status", "400", known_well_formed: true),
      Header.new(":status", "404", known_well_formed: true),
      Header.new(":status", "500", known_well_formed: true),
      Header.new("accept-charset", "", known_well_formed: true),
      Header.new("accept-encoding", "gzip, deflate", known_well_formed: true),
      Header.new("accept-language", "", known_well_formed: true),
      Header.new("accept-ranges", "", known_well_formed: true),
      Header.new("accept", "", known_well_formed: true),
      Header.new("access-control-allow-origin", "", known_well_formed: true),
      Header.new("age", "", known_well_formed: true),
      Header.new("allow", "", known_well_formed: true),
      Header.new("authorization", "", known_well_formed: true),
      Header.new("cache-control", "", known_well_formed: true),
      Header.new("content-disposition", "", known_well_formed: true),
      Header.new("content-encoding", "", known_well_formed: true),
      Header.new("content-language", "", known_well_formed: true),
      Header.new("content-length", "", known_well_formed: true),
      Header.new("content-location", "", known_well_formed: true),
      Header.new("content-range", "", known_well_formed: true),
      Header.new("content-type", "", known_well_formed: true),
      Header.new("cookie", "", known_well_formed: true),
      Header.new("date", "", known_well_formed: true),
      Header.new("etag", "", known_well_formed: true),
      Header.new("expect", "", known_well_formed: true),
      Header.new("expires", "", known_well_formed: true),
      Header.new("from", "", known_well_formed: true),
      Header.new("host", "", known_well_formed: true),
      Header.new("if-match", "", known_well_formed: true),
      Header.new("if-modified-since", "", known_well_formed: true),
      Header.new("if-none-match", "", known_well_formed: true),
      Header.new("if-range", "", known_well_formed: true),
      Header.new("if-unmodified-since", "", known_well_formed: true),
      Header.new("last-modified", "", known_well_formed: true),
      Header.new("link", "", known_well_formed: true),
      Header.new("location", "", known_well_formed: true),
      Header.new("max-forwards", "", known_well_formed: true),
      Header.new("proxy-authenticate", "", known_well_formed: true),
      Header.new("proxy-authorization", "", known_well_formed: true),
      Header.new("range", "", known_well_formed: true),
      Header.new("referer", "", known_well_formed: true),
      Header.new("refresh", "", known_well_formed: true),
      Header.new("retry-after", "", known_well_formed: true),
      Header.new("server", "", known_well_formed: true),
      Header.new("set-cookie", "", known_well_formed: true),
      Header.new("strict-transport-security", "", known_well_formed: true),
      Header.new("transfer-encoding", "", known_well_formed: true),
      Header.new("user-agent", "", known_well_formed: true),
      Header.new("vary", "", known_well_formed: true),
      Header.new("via", "", known_well_formed: true),
      Header.new("www-authenticate", "", known_well_formed: true),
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
