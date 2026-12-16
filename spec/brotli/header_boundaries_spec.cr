require "./support/streams"

# Boundary tables for the Brotli meta-block header and prefix code limits
# (tracker #209): simple and complex prefix codes, block types and block
# counts, context maps, NPOSTFIX and NDIRECT, metadata, MLEN and the
# padding after a metadata header. Each stream is built bit by bit, so
# every edge sits exactly where RFC 7932 puts it.

private alias Malformed = Mica::Brotli::MalformedStreamError

# The order of the code length code lengths (RFC 7932, section 3.5).
private CODE_LENGTH_ORDER = {1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15}

# The fixed code for a code length code length (RFC 7932, section 3.5):
# for each length 0 to 5, the bits as they are packed (least significant
# first) and their count.
private CODE_LENGTH_FIXED_CODE = {
  0 => {0, 2}, 1 => {7, 4}, 2 => {3, 3}, 3 => {2, 2}, 4 => {1, 2}, 5 => {15, 4},
}

private def decode(bytes : Bytes, limits : Mica::Brotli::DecodeLimits = BrotliStreams::LIMITS) : Bytes
  Mica::Brotli.decode(bytes, limits: limits, timeout: nil)
end

private def expect_malformed(bytes : Bytes, detail : String) : Nil
  error = expect_raises(Malformed) { decode(bytes) }
  error.detail.should eq(detail)
end

# A stream with WBITS 16 whose bits after the window are written by the
# block, padded with zeros to a byte boundary.
private def stream(&) : Bytes
  writer = BrotliStreams::BitWriter.new
  BrotliStreams.window(writer, 16)
  yield writer
  writer.align
  writer.to_slice
end

# A stream of one last compressed meta-block of *length* bytes; the block
# writes the meta-block's header after MLEN and its data.
private def last_metablock(length : Int32, &) : Bytes
  stream do |writer|
    BrotliStreams.metablock_header(writer, length, last: true)
    yield writer
  end
end

# One block type per category, NPOSTFIX 0, NDIRECT 0, context mode LSB6,
# one literal tree and one distance tree.
private def plain_block_and_tree_counts(writer : BrotliStreams::BitWriter) : Nil
  3.times { writer.bits(0, 1) } # NBLTYPESL, NBLTYPESI, NBLTYPESD = 1
  writer.bits(0, 2)             # NPOSTFIX
  writer.bits(0, 4)             # NDIRECT
  writer.bits(0, 2)             # context mode of literal block type 0
  writer.bits(0, 1)             # NTREESL = 1
  writer.bits(0, 1)             # NTREESD = 1
end

# VarLenUint8 (RFC 7932, section 9.2), 0 to 255.
private def var_len_uint8(writer : BrotliStreams::BitWriter, value : Int32) : Nil
  if value == 0
    writer.bits(0, 1)
    return
  end
  width = 0
  while (2 << width) <= value
    width += 1
  end
  writer.bits(1, 1).bits(width, 3).bits(value - (1 << width), width)
end

# The canonical prefix code (RFC 7932, section 3.2) for code lengths
# indexed by symbol: each symbol with a nonzero length and its code.
private def canonical_codes(list_of_lengths : Array(Int32)) : Hash(Int32, {Int32, Int32})
  codes = {} of Int32 => {Int32, Int32}
  code = 0
  (1..15).each do |length|
    list_of_lengths.each_with_index do |symbol_length, symbol|
      next unless symbol_length == length
      codes[symbol] = {code, length}
      code += 1
    end
    code <<= 1
  end
  codes
end

# Writes a prefix code's bits, most significant first (RFC 7932,
# section 3.1).
private def write_code(writer : BrotliStreams::BitWriter, code : {Int32, Int32}) : Nil
  value, length = code
  (length - 1).downto(0) { |bit| writer.bits((value >> bit) & 1, 1) }
end

# A complex prefix code (HSKIP 0): the code length code from
# *code_length_lengths* (code length symbol => its length, 1 to 5), written
# in `CODE_LENGTH_ORDER` until it is complete, then *items*, each a code
# length symbol and the extra bits value of a repeat code 16 or 17.
private def complex_code(writer : BrotliStreams::BitWriter, code_length_lengths : Hash(Int32, Int32),
                         items : Array({Int32, Int32})) : Nil
  writer.bits(0, 2) # HSKIP 0
  space = 32
  CODE_LENGTH_ORDER.each do |symbol|
    length = code_length_lengths[symbol]? || 0
    bits, width = CODE_LENGTH_FIXED_CODE[length]
    writer.bits(bits, width)
    space -= 32 >> length if length > 0
    break if space <= 0
  end
  codes = canonical_codes((0...18).map { |symbol| code_length_lengths[symbol]? || 0 })
  items.each do |symbol, extra|
    write_code(writer, codes[symbol])
    writer.bits(extra, 2) if symbol == 16
    writer.bits(extra, 3) if symbol == 17
  end
end

# *count* code length items of the code length symbol *length*.
private def lengths_of(length : Int32, count : Int32) : Array({Int32, Int32})
  Array.new(count) { {length, 0} }
end

# A meta-block of *length* bytes with one block type per category whose
# literal code the block writes; one insert-and-copy command inserts all
# *length* literals and the block writes nothing more, so the literal code
# decides the output, `literal_bits` after it.
private def literal_code_stream(length : Int32, literal_bits : Array({Int32, Int32}), &) : Bytes
  last_metablock(length) do |writer|
    plain_block_and_tree_counts(writer)
    yield writer
    insert_code = length <= 5 ? length : 6
    BrotliStreams.simple_code(writer, 10, [BrotliStreams.command_symbol(insert_code, 0)])
    BrotliStreams.simple_code(writer, 6, [16])
    literal_bits.each { |code| write_code(writer, code) }
  end
end

# A stream whose metadata meta-block header (MSKIPBYTES 1, MSKIPLEN 5) is
# followed by *padding_bits* padding bits of value *padding*, then the five
# metadata bytes and the empty last meta-block. A non-last meta-block of
# literals 'a' comes first; its insert code carries 0 to 7 extra bits
# (insert codes 1, 6, 8, 10, 12, 14, 16 and 17 at their base length), so
# one of them gives the padding the wanted length. Returns the stream and
# what it decodes to.
private def metadata_after_padding(padding_bits : Int32, padding : Int32) : {Bytes, Bytes}
  { {1, 1, 0}, {6, 6, 1}, {8, 10, 2}, {10, 18, 3}, {12, 34, 4}, {14, 66, 5}, {16, 130, 6}, {17, 194, 7} }.each do |insert_code, literals, extra_bits|
    writer = BrotliStreams::BitWriter.new
    BrotliStreams.window(writer, 16)
    BrotliStreams.metablock_header(writer, literals, last: false)
    BrotliStreams.trivial_compressed_header(writer, literal: 'a'.ord,
      command: BrotliStreams.command_symbol(insert_code, 0), distance: 16)
    writer.bits(0, extra_bits)
    writer.bits(0, 1).bits(3, 2).bits(0, 1).bits(1, 2).bits(4, 8) # metadata, MSKIPBYTES 1, MSKIPLEN 5
    next unless (8 - writer.bit_size % 8) % 8 == padding_bits
    writer.bits(padding, padding_bits)
    writer.bytes("skip!".to_slice)
    writer.bits(1, 1).bits(1, 1).align
    return {writer.to_slice, Bytes.new(literals, 'a'.ord.to_u8)}
  end
  raise "no prefix gives #{padding_bits} padding bits"
end

# Two literal block types, type 0 maps to tree 0 ('a') and type 1 to
# tree 1 ('b'); the first block of type 0 is *count_code* with
# *count_extra*; the switch to type 1 has a count of 1. The meta-block
# inserts *length* literals.
private def two_literal_types(length : Int32, count_code : Int32, count_extra : Int32, count_codes : Array(Int32)) : Bytes
  last_metablock(length) do |writer|
    var_len_uint8(writer, 1)                  # NBLTYPESL = 2
    BrotliStreams.simple_code(writer, 2, [3]) # block type code 3: type 1
    BrotliStreams.simple_code(writer, 5, count_codes)
    if count_codes.size == 2
      write_code(writer, count_codes.index!(count_code) == 0 ? {0, 1} : {1, 1})
    end
    extra_bits = count_code == 25 ? 24 : (count_code == 0 ? 2 : 0)
    writer.bits(count_extra, extra_bits)
    writer.bits(0, 1).bits(0, 1) # NBLTYPESI, NBLTYPESD = 1
    writer.bits(0, 2).bits(0, 4) # NPOSTFIX, NDIRECT
    writer.bits(0, 2).bits(0, 2) # context modes of types 0 and 1
    var_len_uint8(writer, 1)     # NTREESL = 2
    writer.bits(0, 1)            # RLEMAX 0
    BrotliStreams.simple_code(writer, 1, [0, 1])
    64.times { writer.bits(0, 1) } # type 0's row: tree 0
    64.times { writer.bits(1, 1) } # type 1's row: tree 1
    writer.bits(0, 1)              # no inverse move-to-front
    writer.bits(0, 1)              # NTREESD = 1
    BrotliStreams.simple_code(writer, 8, ['a'.ord])
    BrotliStreams.simple_code(writer, 8, ['b'.ord])
    if length <= 5
      BrotliStreams.simple_code(writer, 10, [BrotliStreams.command_symbol(length, 0)])
      BrotliStreams.simple_code(writer, 6, [16])
    else
      BrotliStreams.simple_code(writer, 10, [BrotliStreams.command_symbol(22, 0)]) # 6,210 + 14 extra bits
      BrotliStreams.simple_code(writer, 6, [16])
      writer.bits(length - 6_210, 14)
    end
    # The switch, when the first block ends inside the meta-block, reads
    # the type code (no bits) and a count; with two count codes the
    # switch's count uses code 0 ("0"), extra 0.
    first_block = count_code == 25 ? 16_625 + count_extra : 1 + count_extra
    if first_block < length
      write_code(writer, {0, 1}) if count_codes.size == 2
      writer.bits(0, 2)
    end
  end
end

# NBLTYPESL *types*, the first block one literal long, a switch by
# block type code *type_code*, then a literal of the new type. The
# context map sends the last type to tree 1 ('b'), every other type
# to tree 0 ('a').
private def switch_to(types : Int32, type_code : Int32) : Bytes
  symbol_bits = 0
  while (1 << symbol_bits) < types + 2
    symbol_bits += 1
  end
  last_metablock(2) do |writer|
    var_len_uint8(writer, types - 1)
    BrotliStreams.simple_code(writer, symbol_bits, [type_code])
    BrotliStreams.simple_code(writer, 5, [0])
    writer.bits(0, 2)                                  # first block: one literal
    writer.bits(0, 1).bits(0, 1).bits(0, 2).bits(0, 4) # NBLTYPESI, NBLTYPESD, NPOSTFIX, NDIRECT
    types.times { writer.bits(0, 2) }                  # context modes
    var_len_uint8(writer, 1)                           # NTREESL = 2
    zeros = 64 * (types - 1)
    if zeros < 8_192
      writer.bits(0, 1) # RLEMAX 0: one bit per entry
      BrotliStreams.simple_code(writer, 1, [0, 1])
      zeros.times { writer.bits(0, 1) }
    else
      # RLEMAX 13: one run of 8,192 + extra zeros (symbol 13), then 64
      # entries of tree 1 (symbol 14).
      writer.bits(1, 1).bits(12, 4)
      BrotliStreams.simple_code(writer, 4, [13, 14])
      writer.bits(0, 1).bits(zeros - 8_192, 13)
    end
    64.times { writer.bits(1, 1) }
    writer.bits(0, 1) # no inverse move-to-front
    writer.bits(0, 1) # NTREESD = 1
    BrotliStreams.simple_code(writer, 8, ['a'.ord])
    BrotliStreams.simple_code(writer, 8, ['b'.ord])
    BrotliStreams.simple_code(writer, 10, [BrotliStreams.command_symbol(2, 0)])
    BrotliStreams.simple_code(writer, 6, [16])
    writer.bits(0, 2) # the switch's block count: code 0, extra 0
  end
end

# A literal context map of 64 entries over *trees* trees, written by
# the block, then *trees* one-symbol literal codes: tree n emits
# `tree_literals[n]`, defaulting to 'a'.
private def literal_map_stream(length : Int32, trees : Int32, tree_literals : Hash(Int32, Char), &) : Bytes
  last_metablock(length) do |writer|
    3.times { writer.bits(0, 1) }
    writer.bits(0, 2).bits(0, 4).bits(0, 2)
    var_len_uint8(writer, trees - 1)
    yield writer
    writer.bits(0, 1) # NTREESD = 1
    trees.times { |tree| BrotliStreams.simple_code(writer, 8, [(tree_literals[tree]? || 'a').ord]) }
    BrotliStreams.simple_code(writer, 10, [BrotliStreams.command_symbol(length, 0)])
    BrotliStreams.simple_code(writer, 6, [16])
  end
end

# 200 literals from a four-symbol code, then two 10-byte copies at
# the distance codes given (with their extra bits), under NPOSTFIX
# *postfix* and NDIRECT *direct*.
private def copies(postfix : Int32, direct : Int32, distance_codes : {Int32, Int32}, extras : { {Int32, Int32}, {Int32, Int32} }) : Bytes
  alphabet_bits = 0
  while (1 << alphabet_bits) < 16 + direct + (48 << postfix)
    alphabet_bits += 1
  end
  last_metablock(220) do |writer|
    3.times { writer.bits(0, 1) }
    writer.bits(postfix, 2).bits(direct >> postfix, 4)
    writer.bits(0, 2).bits(0, 1).bits(0, 1)
    BrotliStreams.simple_code(writer, 8, ['a'.ord, 'b'.ord, 'c'.ord, 'd'.ord]) # two bits each, in that order
    # "0" inserts 0 and copies 10, "1" inserts 200 (194 + 6, in 7 extra bits) and copies 10.
    BrotliStreams.simple_code(writer, 10, [BrotliStreams.command_symbol(0, 8), BrotliStreams.command_symbol(17, 8)])
    BrotliStreams.simple_code(writer, alphabet_bits, [distance_codes[0], distance_codes[1]])
    writer.bits(1, 1).bits(6, 7).bits(0, 1)
    200.times { |index| write_code(writer, {(index * 7 // 3) % 4, 2}) }
    writer.bits(0, 1)
    writer.bits(extras[0][1], extras[0][0])
    writer.bits(0, 1).bits(0, 1)
    writer.bits(1, 1)
    writer.bits(extras[1][1], extras[1][0])
  end
end

private def expected_copies(first : Int32, second : Int32) : Bytes
  output = Array(UInt8).new(220)
  200.times { |index| output << ('a'.ord + (index * 7 // 3) % 4).to_u8 }
  {first, second}.each { |distance| 10.times { output << output[output.size - distance] } }
  Bytes.new(output.to_unsafe, output.size).dup
end

private def metadata(reserved : Int32, list_of_length_bytes : Array(Int32), skip : Int32) : Bytes
  writer = BrotliStreams::BitWriter.new
  BrotliStreams.window(writer, 16)
  writer.bits(0, 1).bits(3, 2).bits(reserved, 1).bits(list_of_length_bytes.size, 2)
  list_of_length_bytes.each { |byte| writer.bits(byte, 8) }
  writer.align
  writer.bytes(Bytes.new(skip, 0x6d_u8))
  writer.bits(1, 1).bits(1, 1).align
  writer.to_slice
end

private def stored(length : Int32, nibbles : Int32) : Bytes
  writer = BrotliStreams::BitWriter.new
  BrotliStreams.window(writer, 16)
  BrotliStreams.metablock_header(writer, length, last: false, uncompressed: true, nibbles: nibbles)
  writer.align
  writer.bytes(Bytes.new(length) { |index| (index % 251).to_u8 })
  writer.bits(1, 1).bits(1, 1).align
  writer.to_slice
end

private def contents(length : Int32) : Bytes
  Bytes.new(length) { |index| (index % 251).to_u8 }
end

describe "Mica::Brotli header boundaries" do
  # #101: NSYM 1 to 4 distinct symbols, each below the alphabet size and
  # written in ALPHABET_BITS. The insert-and-copy alphabet (704 symbols,
  # 10 bits) is the one whose bit width leaves room past its end; the
  # literal alphabet (256, 8 bits) has none.
  describe "simple prefix code symbols (RFC 7932 3.4)" do
    context "at the boundary: symbol 0 and symbol 703 of the insert-and-copy alphabet" do
      it_satisfies "BROTLI-7932-3.4-simple-duplicate", "accepts a two-symbol code listing symbol 0 and a four-symbol code listing 703" do
        insert_one = BrotliStreams.command_symbol(1, 0)
        smallest = last_metablock(1) do |writer|
          plain_block_and_tree_counts(writer)
          BrotliStreams.simple_code(writer, 8, ['x'.ord])
          BrotliStreams.simple_code(writer, 10, [0, insert_one]) # one bit each: 0 is "0", insert_one is "1"
          BrotliStreams.simple_code(writer, 6, [16])
          writer.bits(1, 1)
        end
        decode(smallest).should eq("x".to_slice)

        largest = last_metablock(1) do |writer|
          plain_block_and_tree_counts(writer)
          BrotliStreams.simple_code(writer, 8, ['x'.ord])
          BrotliStreams.simple_code(writer, 10, [703, 702, 701, insert_one]) # two bits each; insert_one, the smallest, is "00"
          BrotliStreams.simple_code(writer, 6, [16])
          writer.bits(0, 2)
        end
        decode(largest).should eq("x".to_slice)
      end
    end

    context "just past the boundary: symbol 704 and the largest 10-bit value" do
      it_satisfies "BROTLI-7932-3.4-simple-duplicate", "refuses a symbol at or past the alphabet size" do
        {704, 1_023}.each do |symbol|
          encoded = last_metablock(1) do |writer|
            plain_block_and_tree_counts(writer)
            BrotliStreams.simple_code(writer, 8, ['x'.ord])
            BrotliStreams.simple_code(writer, 10, [BrotliStreams.command_symbol(1, 0), symbol])
          end
          expect_malformed(encoded, "Simple prefix code symbol #{symbol} is outside the alphabet")
        end
      end

      it_satisfies "BROTLI-7932-3.4-simple-duplicate", "refuses a symbol listed twice" do
        encoded = last_metablock(1) do |writer|
          plain_block_and_tree_counts(writer)
          BrotliStreams.simple_code(writer, 8, ['x'.ord, 'y'.ord, 'x'.ord])
        end
        expect_malformed(encoded, "Simple prefix code repeats a symbol")
      end
    end
  end

  # #85: the code length code (lengths 0 to 5 over 18 symbols), code
  # lengths 1 to 15, repeat codes 16 and 17, and completeness.
  describe "complex prefix codes (RFC 7932 3.5)" do
    context "at the boundary: the smallest and the largest complete codes" do
      it_satisfies "BROTLI-7932-3.5-complex-code", "decodes a literal code of two 1-bit symbols" do
        # Code length code: symbols 0 and 1, one bit each.
        items = lengths_of(0, 97) + lengths_of(1, 2) # 'a' and 'b' get length 1
        encoded = literal_code_stream(2, [{0, 1}, {1, 1}]) do |writer|
          complex_code(writer, {1 => 1, 0 => 1}, items)
        end
        decode(encoded).should eq("ab".to_slice)
      end

      it_satisfies "BROTLI-7932-3.5-complex-code", "decodes a literal code with length-15 symbols, combined code 17 repeats and a code 16 run ending at symbol 255" do
        # Code length code: 17 one bit, 15 and 16 four bits, lengths 1 to
        # 12 five bits (the longest a code length code allows).
        lengths = {17 => 1, 15 => 4, 16 => 4}
        (1..12).each { |length| lengths[length] = 5 }
        # Three consecutive code 17s combine: 5, then (5 - 2) * 8 + 7 = 31,
        # then (31 - 2) * 8 + 4 = 236 zeros (symbols 0 to 235).
        items = [{17, 2}, {17, 4}, {17, 1}]
        (1..12).each { |length| items << {length, 0} } # symbols 236 to 247
        # Symbols 248 to 255: two 15s, then code 16 with extra 3 repeats the
        # 15 six times, ending exactly at the alphabet's end.
        items += [{15, 0}, {15, 0}, {16, 3}]
        literal_lengths = Array.new(256, 0)
        (1..12).each { |length| literal_lengths[235 + length] = length }
        (248..255).each { |symbol| literal_lengths[symbol] = 15 }
        codes = canonical_codes(literal_lengths)
        encoded = literal_code_stream(2, [codes[236], codes[255]]) do |writer|
          complex_code(writer, lengths, items)
        end
        decode(encoded).should eq(Bytes[236, 255])
      end
    end

    context "just past the boundary: incomplete and over-full codes, and repeats past the alphabet" do
      it_satisfies "BROTLI-7932-3.5-complex-code", "refuses a code length code with two 2-bit lengths and nothing else" do
        encoded = literal_code_stream(2, [] of {Int32, Int32}) do |writer|
          complex_code(writer, {1 => 2, 0 => 2}, [] of {Int32, Int32})
        end
        expect_malformed(encoded, "Code length code is not complete")
      end

      it_satisfies "BROTLI-7932-3.5-complex-code", "refuses a literal code one length-15 slot short of complete" do
        # Lengths 1 to 14 and one 15 leave one 15-bit slot unused.
        items = (1..15).map { |length| {length, 0} } + lengths_of(0, 241)
        lengths = (0..15).to_h { |symbol| {symbol, 4} }
        encoded = literal_code_stream(2, [] of {Int32, Int32}) { |writer| complex_code(writer, lengths, items) }
        expect_malformed(encoded, "Prefix code is not complete")
      end

      it_satisfies "BROTLI-7932-3.5-complex-code", "refuses a literal code one length-15 slot over complete" do
        # Lengths 1 to 13, 14 and 15 leave one 15-bit slot; the next
        # length 14 takes two.
        items = (1..13).map { |length| {length, 0} } + [{14, 0}, {15, 0}, {14, 0}]
        lengths = {1 => 1, 14 => 4, 15 => 4}
        (2..13).each { |length| lengths[length] = 5 }
        encoded = literal_code_stream(2, [] of {Int32, Int32}) { |writer| complex_code(writer, lengths, items) }
        expect_malformed(encoded, "Prefix code is not complete")
      end

      it_satisfies "BROTLI-7932-3.5-complex-code", "refuses a code 17 run and a code 16 run that end one symbol past the alphabet" do
        zero_run = literal_code_stream(2, [] of {Int32, Int32}) do |writer|
          complex_code(writer, {0 => 1, 17 => 1}, lengths_of(0, 250) + [{17, 4}]) # 250 + 7 = 257 symbols
        end
        expect_malformed(zero_run, "Code length repeat runs past the alphabet")

        lengths = {17 => 1, 15 => 4, 16 => 4}
        (1..12).each { |length| lengths[length] = 5 }
        # As in the largest valid code, one symbol later: the 16 run ends at symbol 256.
        items = [{17, 2}, {17, 4}, {17, 2}]
        (1..12).each { |length| items << {length, 0} }
        items += [{15, 0}, {15, 0}, {16, 3}]
        past = literal_code_stream(2, [] of {Int32, Int32}) { |writer| complex_code(writer, lengths, items) }
        expect_malformed(past, "Code length repeat runs past the alphabet")
      end
    end
  end

  # #83: block count codes 0 to 25 give 1 to 16,625 + 2^24 - 1.
  describe "block counts (RFC 7932 6)" do
    context "at the boundary: counts 1 and 16,793,840" do
      it_satisfies "BROTLI-7932-6-block-count", "switches after one literal for count code 0 with extra 0" do
        decode(two_literal_types(2, 0, 0, [0])).should eq("ab".to_slice)
      end

      it_satisfies "BROTLI-7932-6-block-count", "reads count code 25 as 16,625 plus 24 extra bits" do
        # Extra 0: the switch comes after exactly 16,625 literals.
        expected = Bytes.new(16_626, 'a'.ord.to_u8)
        expected[16_625] = 'b'.ord.to_u8
        decode(two_literal_types(16_626, 25, 0, [0, 25])).should eq(expected)
        # All 24 extra bits set: 16,793,840, more than a meta-block holds, so
        # no switch comes; the next field is read from the right bit.
        decode(two_literal_types(2, 25, 0xFFFFFF, [0, 25])).should eq("aa".to_slice)
      end
    end

    context "just past the boundary: symbols 26 and 31 of the 26-symbol alphabet" do
      it_satisfies "BROTLI-7932-6-block-count", "refuses a block count code past 25" do
        {26, 31}.each do |symbol|
          encoded = last_metablock(2) do |writer|
            var_len_uint8(writer, 1)
            BrotliStreams.simple_code(writer, 2, [3])
            BrotliStreams.simple_code(writer, 5, [0, symbol])
          end
          expect_malformed(encoded, "Simple prefix code symbol #{symbol} is outside the alphabet")
        end
      end
    end
  end

  # #98: NBLTYPESL, NBLTYPESI and NBLTYPESD are 1 to 256 (VarLenUint8 + 1,
  # so nothing outside can be written); block type codes are below
  # NBLTYPES + 2.
  describe "block types (RFC 7932 6, 9.2)" do
    context "at the boundary: one block type and 256 block types" do
      it_satisfies "BROTLI-7932-6-block-types", "decodes NBLTYPESL 1 (VarLenUint8 0)" do
        encoded = last_metablock(1) do |writer|
          BrotliStreams.trivial_compressed_header(writer, literal: 'a'.ord, command: BrotliStreams.command_symbol(1, 0),
            distance: 16)
        end
        decode(encoded).should eq("a".to_slice)
      end

      it_satisfies "BROTLI-7932-6-block-types", "switches to type 255 of 256 with block type code 257, the last symbol" do
        decode(switch_to(256, 257)).should eq("ab".to_slice)
        # Code 0 is the second-to-last type (type 1 at the first switch),
        # code 1 the last type + 1 (type 1).
        decode(switch_to(2, 0)).should eq("ab".to_slice)
        decode(switch_to(2, 1)).should eq("ab".to_slice)
      end
    end

    context "just past the boundary: block type code NBLTYPES + 2" do
      it_satisfies "BROTLI-7932-6-block-types", "refuses symbol 5 for 3 types and symbol 258 for 256 types" do
        {3 => 5, 256 => 258}.each do |types, symbol|
          symbol_bits = types == 3 ? 3 : 9
          encoded = last_metablock(2) do |writer|
            var_len_uint8(writer, types - 1)
            BrotliStreams.simple_code(writer, symbol_bits, [0, symbol])
          end
          expect_malformed(encoded, "Simple prefix code symbol #{symbol} is outside the alphabet")
        end
      end
    end
  end

  # #86: NTREES 1 to 256, RLEMAX 0 to 16, a zero run must end inside the
  # map, the map's alphabet is NTREES + RLEMAX.
  describe "context maps (RFC 7932 7.3)" do
    context "at the boundary: NTREESL 1, RLEMAX 0, NTREESL 256 with RLEMAX 16, and a run ending at the map's end" do
      it_satisfies "BROTLI-7932-7.3-context-map", "reads no map for one tree and a plain map for RLEMAX 0" do
        one_tree = literal_map_stream(1, 1, {0 => 'q'}) { }
        decode(one_tree).should eq("q".to_slice)
        rle_zero = literal_map_stream(1, 3, {2 => 'q'}) do |writer|
          writer.bits(0, 1)                         # RLEMAX 0: alphabet 3
          BrotliStreams.simple_code(writer, 2, [2]) # every entry is tree 2, the largest symbol
          writer.bits(0, 1)                         # no inverse move-to-front
        end
        decode(rle_zero).should eq("q".to_slice)
      end

      it_satisfies "BROTLI-7932-7.3-context-map", "reads symbol 271 (tree 255) with RLEMAX 16 and applies the inverse move-to-front" do
        # Entry 0 is tree 255, then a run code 5 with extra 31: 63 zeros,
        # ending exactly at entry 64. The inverse move-to-front turns every
        # entry into 255, so the second literal (context 'z' & 63 = 58)
        # also uses tree 255.
        encoded = literal_map_stream(2, 256, {255 => 'z'}) do |writer|
          writer.bits(1, 1).bits(15, 4)                  # RLEMAX 16: alphabet 272, 9-bit symbols
          BrotliStreams.simple_code(writer, 9, [5, 271]) # "0" is run code 5, "1" is tree 255
          writer.bits(1, 1)
          writer.bits(0, 1).bits(31, 5)
          writer.bits(1, 1) # inverse move-to-front
        end
        decode(encoded).should eq("zz".to_slice)
      end

      it_satisfies "BROTLI-7932-7.3-context-map", "accepts a zero run of 64 (run code 6, extra 0) that fills a 64-entry map" do
        encoded = literal_map_stream(1, 2, {} of Int32 => Char) do |writer|
          writer.bits(1, 1).bits(15, 4) # RLEMAX 16: alphabet 18
          BrotliStreams.simple_code(writer, 5, [6])
          writer.bits(0, 6) # run of 64 from entry 0
          writer.bits(1, 1) # inverse move-to-front of zeros: zeros
        end
        decode(encoded).should eq("a".to_slice)
      end
    end

    context "just past the boundary: a symbol at NTREES + RLEMAX and a run one entry past the map" do
      it_satisfies "BROTLI-7932-7.3-context-map", "refuses symbol 3 for 3 trees with RLEMAX 0 and symbol 272 for 256 trees with RLEMAX 16" do
        {3 => {0, 2, 3}, 256 => {1, 9, 272}}.each do |trees, (rle_flag, symbol_bits, symbol)|
          encoded = last_metablock(1) do |writer|
            3.times { writer.bits(0, 1) }
            writer.bits(0, 2).bits(0, 4).bits(0, 2)
            var_len_uint8(writer, trees - 1)
            writer.bits(rle_flag, 1)
            writer.bits(15, 4) if rle_flag == 1
            BrotliStreams.simple_code(writer, symbol_bits, [0, symbol])
          end
          expect_malformed(encoded, "Simple prefix code symbol #{symbol} is outside the alphabet")
        end
      end

      it_satisfies "BROTLI-7932-7.3-context-map", "refuses a run of 64 starting at entry 1 of a 64-entry map" do
        encoded = literal_map_stream(1, 2, {} of Int32 => Char) do |writer|
          writer.bits(1, 1).bits(15, 4)
          BrotliStreams.simple_code(writer, 5, [1, 6]) # "0" is tree 1, "1" is run code 6
          writer.bits(0, 1)                            # entry 0: tree 1
          writer.bits(1, 1).bits(0, 6)                 # a run of 64 from entry 1
        end
        expect_malformed(encoded, "Context map run passes the map's end")
      end
    end
  end

  # #99: NPOSTFIX 0 to 3, NDIRECT 0 to 15 << NPOSTFIX, distance alphabet
  # 16 + NDIRECT + (48 << NPOSTFIX), at most 520.
  describe "distance parameters (RFC 7932 4)" do
    context "at the boundary: NPOSTFIX 0 with NDIRECT 0, and NPOSTFIX 3 with NDIRECT 120" do
      it_satisfies "BROTLI-7932-4-distance-params", "decodes distance codes 16 and 17 under NPOSTFIX 0 and NDIRECT 0" do
        # Code 16 with extra 0 is distance 1; code 17 with extra 1 is 4.
        decode(copies(0, 0, {16, 17}, { {1, 0}, {1, 1} })).should eq(expected_copies(1, 4))
      end

      it_satisfies "BROTLI-7932-4-distance-params", "decodes direct code 135 and code 136 under NPOSTFIX 3 and NDIRECT 120" do
        # Direct code 135 is distance 120; code 136 is 121 + (extra << 3),
        # with extra 1: 129.
        decode(copies(3, 120, {135, 136}, { {0, 0}, {1, 1} })).should eq(expected_copies(120, 129))
      end

      it_satisfies "BROTLI-7932-4-distance-params", "reads code 519, the last of 520, as distance 402,653,280" do
        # Far beyond any window, so a dictionary reference: with one byte
        # of output, word ID 402,653,278 is transform 393,216 of a 4-byte
        # word (402,653,278 >> 10), which does not exist.
        encoded = last_metablock(5) do |writer|
          3.times { writer.bits(0, 1) }
          writer.bits(3, 2).bits(15, 4)
          writer.bits(0, 2).bits(0, 1).bits(0, 1)
          BrotliStreams.simple_code(writer, 8, ['a'.ord])
          BrotliStreams.simple_code(writer, 10, [BrotliStreams.command_symbol(1, 2)]) # insert 1, copy 4
          BrotliStreams.simple_code(writer, 10, [519])
          writer.bits(0, 24)
        end
        expect_malformed(encoded, "Dictionary transform 393216 does not exist")
      end
    end

    context "just past the boundary: symbol 65 of a 65-symbol alphabet and symbol 520 of 520" do
      it_satisfies "BROTLI-7932-4-distance-params", "refuses a distance symbol at the alphabet size" do
        {65 => {0, 1, 7}, 520 => {3, 120, 10}}.each do |symbol, (postfix, direct, symbol_bits)|
          encoded = last_metablock(1) do |writer|
            3.times { writer.bits(0, 1) }
            writer.bits(postfix, 2).bits(direct >> postfix, 4)
            writer.bits(0, 2).bits(0, 1).bits(0, 1)
            BrotliStreams.simple_code(writer, 8, ['a'.ord])
            BrotliStreams.simple_code(writer, 10, [BrotliStreams.command_symbol(1, 0)])
            BrotliStreams.simple_code(writer, symbol_bits, [symbol - 1, symbol])
          end
          expect_malformed(encoded, "Simple prefix code symbol #{symbol} is outside the alphabet")
        end
      end
    end
  end

  # #96: reserved bit 0, MSKIPBYTES 0 to 3, MSKIPLEN 0 to 16,777,216,
  # and with 2 or 3 bytes the last must be nonzero.
  describe "metadata meta-blocks (RFC 7932 9.2)" do
    context "at the boundary: MSKIPLEN 0, 1 and 16,777,216" do
      it_satisfies "BROTLI-7932-9.2-metadata", "skips metadata of 0 bytes, of 1 byte (a single zero length byte) and of 16,777,216 bytes" do
        decode(metadata(0, [] of Int32, 0)).should eq(Bytes.empty)
        decode(metadata(0, [0], 1)).should eq(Bytes.empty)
        decode(metadata(0, [0xFF, 0xFF, 0xFF], 16_777_216)).should eq(Bytes.empty)
      end
    end

    context "just past the boundary: the reserved bit and a zero last length byte" do
      it_satisfies "BROTLI-7932-9.2-metadata", "refuses the reserved bit set" do
        expect_malformed(metadata(1, [] of Int32, 0), "Reserved bit set in a metadata metablock header")
      end

      it_satisfies "BROTLI-7932-9.2-exuberant-nibble", "refuses MSKIPBYTES 2 or 3 whose last byte is zero" do
        expect_malformed(metadata(0, [0xFF, 0], 256), "Exuberant metadata length byte")
        expect_malformed(metadata(0, [0xFF, 0xFF, 0], 65_536), "Exuberant metadata length byte")
      end
    end
  end

  # #97: MNIBBLES 4 to 6, MLEN 1 to 16,777,216, with 5 or 6 nibbles the
  # last nonzero.
  describe "meta-block length (RFC 7932 9.2)" do
    context "at the boundary: MLEN 1, the 4-nibble MLEN 4,096 with a zero last nibble, and MLEN 16,777,216" do
      it_satisfies "BROTLI-7932-9.2-exuberant-nibble", "decodes MLEN 1 in 4 nibbles and 4,096 (nibbles F, F, F, 0)" do
        decode(stored(1, 4)).should eq(contents(1))
        decode(stored(4_096, 4)).should eq(contents(4_096))
      end

      it_satisfies "BROTLI-7932-9.2-exuberant-nibble", "decodes the smallest 5- and 6-nibble lengths and MLEN 16,777,216" do
        decode(stored(65_537, 5)).should eq(contents(65_537))
        decode(stored(1_048_577, 6)).should eq(contents(1_048_577))
        decode(stored(16_777_216, 6)).should eq(contents(16_777_216))
      end
    end

    context "just past the boundary: a zero last nibble of 5 or 6" do
      it_satisfies "BROTLI-7932-9.2-exuberant-nibble", "refuses 5 and 6 nibbles whose last is zero" do
        expect_malformed(stored(65_536, 5), "Exuberant metablock length nibble")
        expect_malformed(stored(1_048_576, 6), "Exuberant metablock length nibble")
      end
    end
  end

  # #100: the bits up to the byte boundary after a metadata header are
  # zero.
  describe "padding after a metadata header (RFC 7932 9.2)" do
    context "at the boundary: 1 and 7 padding bits, all zero" do
      it_satisfies "BROTLI-7932-9.2-padding", "accepts zero padding of 1 and of 7 bits" do
        {1, 7}.each do |padding_bits|
          encoded, expected = metadata_after_padding(padding_bits, 0)
          decode(encoded).should eq(expected)
        end
      end
    end

    context "just past the boundary: the lowest padding bit set, and all 7 set" do
      it_satisfies "BROTLI-7932-9.2-padding", "refuses padding of value 1 and of value 127" do
        { {1, 1}, {7, 1}, {7, 127} }.each do |padding_bits, padding|
          expect_malformed(metadata_after_padding(padding_bits, padding)[0], "Nonzero padding bits after a metadata header")
        end
      end
    end
  end
end
