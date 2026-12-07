require "./support"

private alias Header = Mica::HPACK::Header
private alias Limits = Mica::HPACK::DecodeLimits

private def integer_bytes(pattern : UInt8, prefix : Int32, value : Int64) : Bytes
  io = IO::Memory.new
  Mica::HPACK::PrefixInteger.encode(io, pattern, prefix, value)
  io.to_slice
end

# A literal with incremental indexing and a new name.
private def indexed_literal(name : String, value : String) : Bytes
  io = IO::Memory.new
  io.write_byte(0x40_u8)
  Mica::HPACK::PrefixInteger.encode(io, 0x00_u8, 7, name.bytesize.to_i64)
  io << name
  Mica::HPACK::PrefixInteger.encode(io, 0x00_u8, 7, value.bytesize.to_i64)
  io << value
  io.to_slice
end

# A literal whose first byte is *first* (a pattern and a 4-bit name index),
# with a raw value.
private def literal_bytes(first : UInt8, value : String) : Bytes
  io = IO::Memory.new
  io.write_byte(first)
  Mica::HPACK::PrefixInteger.encode(io, 0x00_u8, 7, value.bytesize.to_i64)
  io << value
  io.to_slice
end

describe Mica::HPACK::PrefixInteger do
  it_satisfies "HPACK-7541-5.1-integer", "encodes and decodes the C.1 examples" do
    integer_bytes(0x00_u8, 5, 10_i64).should eq Bytes[0x0a]
    integer_bytes(0x00_u8, 5, 1_337_i64).should eq Bytes[0x1f, 0x9a, 0x0a]
    integer_bytes(0x00_u8, 8, 42_i64).should eq Bytes[0x2a]
    Mica::HPACK::PrefixInteger.decode(Bytes[0x0a], 0, 5).should eq({10_i64, 1})
    Mica::HPACK::PrefixInteger.decode(Bytes[0x1f, 0x9a, 0x0a], 0, 5).should eq({1_337_i64, 3})
    Mica::HPACK::PrefixInteger.decode(Bytes[0x2a], 0, 8).should eq({42_i64, 1})
  end

  it_satisfies "HPACK-7541-5.1-integer", "round-trips values for every prefix from 5 to 8 bits" do
    random = Random.new(51)
    (5..8).each do |prefix|
      values = [0_i64, 1_i64, (1_i64 << prefix) - 2, (1_i64 << prefix) - 1, 1_i64 << prefix, 127_i64, 128_i64,
                16_383_i64, Mica::HPACK::MAX_INTEGER]
      200.times { values << random.rand(Mica::HPACK::MAX_INTEGER + 1) }
      values.each do |value|
        bytes = integer_bytes(0x00_u8, prefix, value)
        Mica::HPACK::PrefixInteger.decode(bytes, 0, prefix).should eq({value, bytes.size})
      end
    end
  end

  it_satisfies "HPACK-7541-5.1-integer-overflow", "rejects six continuation octets and values over 2^31-1" do
    # 2^31-1 itself needs five continuation octets with a 5-bit prefix.
    Mica::HPACK::PrefixInteger.decode(integer_bytes(0x00_u8, 5, Mica::HPACK::MAX_INTEGER), 0, 5)[0].should eq Mica::HPACK::MAX_INTEGER
    expect_raises(Mica::HPACK::IntegerOverflowError) do
      Mica::HPACK::PrefixInteger.decode(Bytes[0x1f, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00], 0, 5)
    end
    expect_raises(Mica::HPACK::IntegerOverflowError) do
      Mica::HPACK::PrefixInteger.decode(Bytes[0x1f, 0xe1, 0xff, 0xff, 0xff, 0x07], 0, 5)
    end
    expect_raises(Mica::HPACK::IntegerOverflowError) do
      HPACKSpec.decoder.decode(Bytes[0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x0f])
    end
  end
end

describe Mica::HPACK::Decoder do
  it_satisfies "HPACK-7541-6.2.1-incremental-indexing", "marks static entries and checked dynamic entries known well-formed, never a malformed one or a literal" do
    decoder = HPACKSpec.decoder
    decoder.decode(Bytes[0x82]).first.known_well_formed?.should be_true
    Mica::HPACK::StaticTable::ENTRIES.each do |entry|
      entry.syntax_violation.should be_nil
      entry.known_well_formed?.should be_true
    end
    decoder.decode(indexed_literal("x-good", "v")).first.known_well_formed?.should be_true
    decoder.decode(Bytes[0xbe]).first.known_well_formed?.should be_true
    decoder.decode(indexed_literal("x-bad", " v")).first.known_well_formed?.should be_false
    decoder.decode(Bytes[0xbe]).first.known_well_formed?.should be_false
    # A literal without indexing is checked as it is decoded too (see
    # HPACK-API-recent-literals); a malformed one is never marked.
    decoder.decode(Bytes[0x00, 0x01, 0x78, 0x01, 0x79]).first.known_well_formed?.should be_true
    decoder.decode(Bytes[0x00, 0x01, 0x78, 0x02, 0x20, 0x79]).first.known_well_formed?.should be_false
    # The mark is a cache, not part of the field.
    Header.new("a", "b").should eq Header.new("a", "b").with_syntax_checked
    Header.new("a", "b").hash.should eq Header.new("a", "b").with_syntax_checked.hash
  end

  it_satisfies "HPACK-API-http1-field-syntax", "records in the same scan whether a well-formed field also keeps the byte rules HTTP::Headers checks" do
    decoder = HPACKSpec.decoder
    decoder.decode(indexed_literal("x-token", "plain value	with tab, café")).first.fits_http1_field_syntax?.should be_true
    decoder.decode(Bytes[0x00, 0x01, 0x78, 0x01, 0x79]).first.fits_http1_field_syntax?.should be_true
    # Well-formed for HTTP/2 (RFC 9113 8.2.1), but not an RFC 9110 token
    # name or field value: marked well-formed, not HTTP/1.1-fit.
    {"x(y" => "v", "x@y" => "v", "x/y" => "v"}.each do |name, value|
      field = decoder.decode(indexed_literal(name, value)).first
      field.known_well_formed?.should be_true
      field.fits_http1_field_syntax?.should be_false
    end
    {"ab", "ab", "ab"}.each do |value|
      field = decoder.decode(indexed_literal("x-ctl", value)).first
      field.known_well_formed?.should be_true
      field.fits_http1_field_syntax?.should be_false
    end
    # Static entries fit (pseudo-header names may lead with a colon).
    Mica::HPACK::StaticTable::ENTRIES.each(&.fits_http1_field_syntax?.should(be_true))
    # A malformed or unchecked field never claims to fit.
    decoder.decode(indexed_literal("x-bad", " v")).first.fits_http1_field_syntax?.should be_false
    Header.new("x-new", "v").fits_http1_field_syntax?.should be_false
  end

  it_satisfies "HPACK-API-recent-literals", "shares a repeated literal without indexing, checked once, and never a never-indexed, malformed or long one" do
    decoder = HPACKSpec.decoder
    # :path (name index 4) "/items", raw, as a literal without indexing.
    path_block = literal_bytes(0x04_u8, "/items")
    first = decoder.decode(path_block).first
    first.should eq Header.new(":path", "/items")
    first.known_well_formed?.should be_true
    again = decoder.decode(path_block).first
    again.value.same?(first.value).should be_true
    again.known_well_formed?.should be_true
    # The same value Huffman-coded is the same field.
    huffman = IO::Memory.new
    huffman.write_byte(0x04_u8)
    Mica::HPACK::PrefixInteger.encode(huffman, 0x80_u8, 7, Mica::HPACK::Huffman.encoded_size("/items".to_slice).to_i64)
    Mica::HPACK::Huffman.encode("/items".to_slice, huffman)
    decoder.decode(huffman.to_slice).first.value.same?(first.value).should be_true
    # Another value of the same name is a field of its own.
    other = decoder.decode(literal_bytes(0x04_u8, "/other")).first
    other.value.should eq "/other"
    decoder.decode(path_block).first.value.same?(first.value).should be_true
    # A never-indexed literal is never shared, nor marked by the decoder.
    secret = literal_bytes(0x14_u8, "/items")
    decoder.decode(secret).first.never_indexed?.should be_true
    decoder.decode(secret).first.value.same?(decoder.decode(secret).first.value).should be_false
    # A malformed literal is not kept: each repeat is scanned (and refused) again.
    bad = Bytes[0x00, 0x01, 0x78, 0x02, 0x20, 0x79]
    decoder.decode(bad).first.value.same?(decoder.decode(bad).first.value).should be_false
    # A value past RECENT_LITERAL_MAX_BYTES is not kept.
    long_value = "a" * (Mica::HPACK::Decoder::RECENT_LITERAL_MAX_BYTES + 1)
    long = literal_bytes(0x04_u8, "/#{long_value}")
    decoder.decode(long).first.value.same?(decoder.decode(long).first.value).should be_false
    # So is a long name with a short value: the cap is on the whole field.
    long_name = "x-" + "n" * Mica::HPACK::Decoder::RECENT_LITERAL_MAX_BYTES
    long_name_block = IO::Memory.new
    long_name_block.write_byte(0x00_u8)
    Mica::HPACK::PrefixInteger.encode(long_name_block, 0x00_u8, 7, long_name.bytesize.to_i64)
    long_name_block << long_name
    Mica::HPACK::PrefixInteger.encode(long_name_block, 0x00_u8, 7, 1_i64)
    long_name_block << "v"
    first_long_name = decoder.decode(long_name_block.to_slice).first
    first_long_name.name.same?(decoder.decode(long_name_block.to_slice).first.name).should be_false
    # The ring keeps the RECENT_LITERAL_COUNT newest fields.
    Mica::HPACK::Decoder::RECENT_LITERAL_COUNT.times do |index|
      decoder.decode(literal_bytes(0x04_u8, "/#{index}"))
    end
    decoder.decode(path_block).first.value.same?(first.value).should be_false
  end

  it_satisfies "HPACK-7541-2.3.1-static-table", "answers every static index" do
    decoder = HPACKSpec.decoder
    (1..61).each do |index|
      decoder.decode(integer_bytes(0x80_u8, 7, index.to_i64)).should eq [Mica::HPACK::StaticTable[index]]
    end
    Mica::HPACK::StaticTable[1].should eq Header.new(":authority", "")
    Mica::HPACK::StaticTable[61].should eq Header.new("www-authenticate", "")
  end

  it_satisfies "HPACK-7541-2.3.3-index-space", "puts the newest dynamic entry at 62 and rejects 0 and indices past the tables" do
    decoder = HPACKSpec.decoder
    decoder.decode(indexed_literal("a", "1"))
    decoder.decode(indexed_literal("b", "2"))
    decoder.decode(Bytes[0xbe, 0xbf]).should eq [Header.new("b", "2"), Header.new("a", "1")]
    expect_raises(Mica::HPACK::InvalidIndexError) { HPACKSpec.decoder.decode(Bytes[0x80]) }
    expect_raises(Mica::HPACK::InvalidIndexError) { HPACKSpec.decoder.decode(Bytes[0xbe]) }
    expect_raises(Mica::HPACK::InvalidIndexError) { HPACKSpec.decoder.decode(Bytes[0x7e, 0x01, 0x78]) }
  end

  it_satisfies "HPACK-7541-4.4-eviction-on-add", "evicts the oldest entries to fit, and empties the table for an oversized entry" do
    decoder = Mica::HPACK::Decoder.new(limits: Limits::PUBLIC_SERVER, max_table_size: 100)
    decoder.decode(indexed_literal("aaaa", "1111")) # 40 bytes
    decoder.decode(indexed_literal("bbbb", "2222")) # 80 bytes
    decoder.decode(indexed_literal("cccc", "3333")) # evicts aaaa
    decoder.table_length.should eq 2
    decoder.decode(Bytes[0xbf]).should eq [Header.new("bbbb", "2222")]
    decoder.decode(indexed_literal("x" * 40, "y" * 40)).should eq [Header.new("x" * 40, "y" * 40)]
    decoder.table_length.should eq 0
    decoder.table_size.should eq 0
  end

  it_satisfies "HPACK-7541-4.3-eviction-on-resize", "evicts the oldest entries when a size update lowers the table size" do
    decoder = HPACKSpec.decoder
    decoder.decode(indexed_literal("aaaa", "1111"))
    decoder.decode(indexed_literal("bbbb", "2222"))
    decoder.decode(Bytes[0x3f, 0x09, 0xbe]).should eq [Header.new("bbbb", "2222")] # size 40
    decoder.table_length.should eq 1
    decoder.table_capacity.should eq 40
  end

  it_satisfies "HPACK-7541-4.2-size-update-bound", "rejects a size update over the advertised maximum" do
    HPACKSpec.decoder.decode(integer_bytes(0x20_u8, 5, 4_096_i64)).should be_empty
    expect_raises(Mica::HPACK::TableSizeError) { HPACKSpec.decoder.decode(integer_bytes(0x20_u8, 5, 4_097_i64)) }
  end

  it_satisfies "HPACK-7541-6.3-size-update-position", "accepts size updates only before the first field" do
    HPACKSpec.decoder.decode(Bytes[0x20, 0x3f, 0xe1, 0x1f, 0x82]).should eq [Header.new(":method", "GET")]
    expect_raises(Mica::HPACK::TableSizeError) { HPACKSpec.decoder.decode(Bytes[0x82, 0x20]) }
  end

  it_satisfies "HPACK-7541-4.2-size-update-required", "requires a size update after the advertised maximum drops below the table size" do
    decoder = HPACKSpec.decoder
    decoder.max_table_size = 1_024
    expect_raises(Mica::HPACK::TableSizeError) { decoder.decode(Bytes[0x82]) }
    decoder = HPACKSpec.decoder
    decoder.max_table_size = 1_024
    decoder.decode(Bytes[0x3f, 0xe1, 0x07, 0x82]).should eq [Header.new(":method", "GET")]
    decoder.table_capacity.should eq 1_024
    decoder.max_table_size = 2_048 # raising it needs no update
    decoder.decode(Bytes[0x82]).size.should eq 1
    expect_raises(ArgumentError) { decoder.max_table_size = 4_097 }
  end

  it_satisfies "HPACK-7541-5.2-string-literal", "decodes raw and Huffman strings" do
    HPACKSpec.decoder.decode(HPACKSpec.hex("418cf1e3c2e5f23a6ba0ab90f4ff")).should eq [Header.new(":authority", "www.example.com")]
    HPACKSpec.decoder.decode(HPACKSpec.hex("410f7777772e6578616d706c652e636f6d")).should eq [Header.new(":authority", "www.example.com")]
  end

  it_satisfies "HPACK-API-truncated", "raises TruncatedBlockError for a block cut inside an integer or a string" do
    block = HPACKSpec.hex("400a637573746f6d2d6b65790d637573746f6d2d686561646572")
    (1...block.size).each do |cut|
      expect_raises(Mica::HPACK::TruncatedBlockError) { HPACKSpec.decoder.decode(block[0, cut]) }
    end
    expect_raises(Mica::HPACK::TruncatedBlockError) { HPACKSpec.decoder.decode(Bytes[0xff]) }
    expect_raises(Mica::HPACK::TruncatedBlockError) { HPACKSpec.decoder.decode(Bytes[0x3f, 0x80]) }
  end

  it_satisfies "HPACK-API-failed-decoder", "refuses blocks after a decoding error" do
    decoder = HPACKSpec.decoder
    expect_raises(Mica::HPACK::InvalidIndexError) { decoder.decode(Bytes[0x80]) }
    expect_raises(Mica::HPACK::DecodingError, /earlier block/) { decoder.decode(Bytes[0x82]) }
  end

  it_satisfies "HPACK-LIMIT-header-list", "stops an HPACK bomb at max_header_list_bytes and keeps the table usable" do
    limits = Limits.custom(max_header_list_bytes: 16_384)
    decoder = HPACKSpec.decoder(limits)
    # One 4,000-byte entry, then 10,000 one-byte references to it: about
    # 40 MB of headers from a 10 KB block.
    io = IO::Memory.new
    io.write(indexed_literal("x", "y" * 4_000))
    10_000.times { io.write_byte(0xbe_u8) }
    bomb = io.to_slice
    yielded = 0_i64
    before = allocated_bytes_so_far
    error = expect_raises(Mica::HPACK::DecodeLimitError) do
      decoder.decode(bomb) { |header| yielded += header.size }
    end
    (allocated_bytes_so_far - before).should be < 1_048_576
    error.limit.should eq "max_header_list_bytes"
    error.table_intact?.should be_true
    yielded.should be <= 16_384
    decoder.decode(Bytes[0xbe]).should eq [Header.new("x", "y" * 4_000)]
  end

  it_satisfies "HPACK-LIMIT-header-block", "refuses a block over max_header_block_bytes before reading it" do
    decoder = HPACKSpec.decoder(Limits.custom(max_header_block_bytes: 100))
    error = expect_raises(Mica::HPACK::DecodeLimitError) { decoder.decode(Bytes.new(101, 0x82_u8)) }
    error.limit.should eq "max_header_block_bytes"
    error.table_intact?.should be_false
    # The block was not read, so the table may have missed updates.
    expect_raises(Mica::HPACK::DecodingError, /earlier block/) { decoder.decode(Bytes[0x82]) }
    HPACKSpec.decoder(Limits.custom(max_header_block_bytes: 100)).decode(Bytes.new(100, 0x82_u8)).size.should eq 100
  end

  it_satisfies "HPACK-LIMIT-work", "charges decoding to the work budget" do
    limits = Limits.custom(max_header_list_bytes: 1 << 30, work_per_unit: 1_i64, base_work: 100_i64)
    expect_raises(Mica::WorkBudgetExceededError) { HPACKSpec.decoder(limits).decode(Bytes.new(1_000, 0xbd_u8)) }
    HPACKSpec.decoder(Limits::PUBLIC_SERVER).decode(Bytes.new(100, 0x82_u8)).size.should eq 100
  end

  it "rejects invalid limits" do
    expect_raises(ArgumentError) { Limits.custom(max_header_list_bytes: -1) }
    Limits::INTERNAL_SERVER.max_header_list_bytes.should eq 65_536
    Limits::CLIENT.max_header_block_bytes.should eq 131_072
  end
end

describe Mica::HPACK::Encoder do
  it_satisfies "HPACK-7541-2.3.1-static-table", "refers to static entries by full match and by name" do
    encoder = Mica::HPACK::Encoder.new(huffman: false)
    encoder.encode([Header.new(":method", "GET")]).should eq Bytes[0x82]
    encoder.encode([Header.new(":method", "PUT")]).should eq Bytes[0x42, 0x03, 'P'.ord, 'U'.ord, 'T'.ord]
  end

  it_satisfies "HPACK-7541-6.2.3-never-indexed", "sends credentials, cookies and marked fields as never-indexed literals" do
    encoder = Mica::HPACK::Encoder.new(huffman: false)
    decoder = HPACKSpec.decoder
    {"cookie", "set-cookie", "authorization", "proxy-authorization"}.each do |name|
      2.times do
        block = encoder.encode([Header.new(name, "secret")])
        (block[0] & 0xf0).should eq 0x10
        decoder.decode(block).should eq [Header.new(name, "secret", never_indexed: true)]
      end
    end
    block = encoder.encode([Header.new("x-token", "secret", never_indexed: true)])
    block[0].should eq 0x10
    encoder.table_size.should eq 0
    decoder.table_size.should eq 0
  end

  it_satisfies "HPACK-7541-4.2-size-update-required", "starts the next block with the smallest size and then the final size" do
    encoder = Mica::HPACK::Encoder.new(huffman: false)
    encoder.max_table_size = 0
    encoder.max_table_size = 2_048
    block = encoder.encode([Header.new(":method", "GET")])
    block.should eq Bytes[0x20, 0x3f, 0xe1, 0x0f, 0x82]
    encoder.encode([Header.new(":method", "GET")]).should eq Bytes[0x82]
  end

  it_satisfies "HPACK-ENCODER-LAZY", "makes no never-indexed set or insertion tables until it needs them" do
    # The least of several measurements, so another fiber or thread
    # allocating meanwhile cannot push it over.
    allocated = (1..5).min_of do
      allocated_before = GC.stats.total_bytes
      Mica::HPACK::Encoder.new(huffman: false)
      GC.stats.total_bytes - allocated_before
    end
    # The encoder and its dynamic table (with an empty deque): 0.7.0 also
    # made a four-name set and two hashes, 338 bytes more.
    allocated.should be < 256
    encoder = Mica::HPACK::Encoder.new(huffman: false)
    encoder.encode([Header.new(":status", "200")]).should eq Bytes[0x88]
    encoder.@never_indexed_names.should be_nil
    encoder.@field_insertions.should be_nil
    encoder.@name_insertions.should be_nil
    # The first insertion makes the tables, and the field is then indexed.
    encoder.encode([Header.new("x-relay", "1")])
    encoder.encode([Header.new("x-relay", "1")]).should eq Bytes[0xbe]
    encoder.never_indexed_names.should eq Mica::HPACK::Encoder::NEVER_INDEXED_NAMES.to_set
    Mica::HPACK::Encoder.new(never_indexed_names: ["x-token"]).never_indexed_names.should eq Set{"x-token"}
  end

  it_satisfies "HPACK-ENCODER-ROUND-TRIP", "keeps no dynamic field larger than RECENT_FIELD_MAX_BYTES in its ring, and still indexes it" do
    encoder = Mica::HPACK::Encoder.new(huffman: false)
    decoder = Mica::HPACK::Decoder.new(limits: Limits::PUBLIC_SERVER)
    long = [Header.new("x-long", "v" * Mica::HPACK::Encoder::RECENT_FIELD_MAX_BYTES)]
    short = [Header.new("x-short", "v")]
    3.times { decoder.decode(encoder.encode(long)).should eq long }
    3.times { decoder.decode(encoder.encode(short)).should eq short }
    encoder.encode(long).size.should eq 1
    encoder.@list_of_recent_fields.map(&.name).should eq ["x-short"]
  end

  it_satisfies "HPACK-ENCODER-ROUND-TRIP", "sends a field it sent lately as the same index the tables give, and as a literal again once it was evicted" do
    encoder = Mica::HPACK::Encoder.new(max_table_size: 100, huffman: false)
    decoder = Mica::HPACK::Decoder.new(limits: Limits::PUBLIC_SERVER, max_table_size: 100)
    list = [Header.new(":status", "200"), Header.new("content-type", "application/json")]
    first = encoder.encode(list)
    decoder.decode(first).should eq list
    # Indexed now: 0x88 (:status 200), 0xbe (the newest dynamic entry).
    encoder.encode(list).should eq Bytes[0x88, 0xbe]
    # A copy with equal bytes is the same field.
    encoder.encode([Header.new(":status", "20" + "0"), Header.new("content-type", "application/" + "json")]).should eq Bytes[0x88, 0xbe]
    # A field that does not fit beside it evicts it (each takes over 50
    # of the 100 bytes), so the next list sends it as a literal again.
    big = [Header.new("x-big", "v" * 30)]
    decoder.decode(encoder.encode(big)).should eq big
    again = encoder.encode(list)
    again.should_not eq Bytes[0x88, 0xbe]
    decoder2 = Mica::HPACK::Decoder.new(limits: Limits::PUBLIC_SERVER, max_table_size: 100)
    encoder2 = Mica::HPACK::Encoder.new(max_table_size: 100, huffman: false)
    [list, list, big, list].each { |headers| decoder2.decode(encoder2.encode(headers)).should eq headers }
  end

  it_satisfies "HPACK-ENCODER-DETERMINISTIC", "gives the same bytes for the same lists" do
    random = Random.new(9)
    lists = Array.new(200) { HPACKSpec.random_list(random) }
    first = Mica::HPACK::Encoder.new
    second = Mica::HPACK::Encoder.new
    lists.each { |list| first.encode(list).should eq second.encode(list) }
  end

  it_satisfies "HPACK-ENCODER-ROUND-TRIP", "encodes random lists, with table size changes, that decode to the same lists" do
    random = Random.new(2_2)
    3.times do |huffman_round|
      encoder = Mica::HPACK::Encoder.new(huffman: huffman_round != 0)
      decoder = HPACKSpec.decoder(HPACKSpec::CORPUS_LIMITS)
      2_000.times do
        if random.rand(50) == 0
          size = random.rand(0..4_096)
          encoder.max_table_size = size
          decoder.max_table_size = size
        end
        list = HPACKSpec.random_list(random)
        decoded = decoder.decode(encoder.encode(list))
        HPACKSpec.fields(decoded).should eq HPACKSpec.fields(list)
        decoder.table_size.should eq encoder.table_size
      end
    end
  end
end
