require "./support/streams"

# Boundary tables for Brotli back-reference distances, static dictionary
# references and command lengths (tracker #209): the max backward distance
# `(1 << WBITS) - 16` and the output so far, dictionary word lengths 4 to
# 24 and transform IDs 0 to 120, and inserts, copies and dictionary words
# that must fit in their meta-block.

private alias Malformed = Mica::Brotli::MalformedStreamError

# Insert and copy length codes (RFC 7932, section 5): base and extra bits.
private INSERT_CODES = {
  {0, 0}, {1, 0}, {2, 0}, {3, 0}, {4, 0}, {5, 0}, {6, 1}, {8, 1}, {10, 2}, {14, 2}, {18, 3}, {26, 3},
  {34, 4}, {50, 4}, {66, 5}, {98, 5}, {130, 6}, {194, 7}, {322, 8}, {578, 9}, {1_090, 10}, {2_114, 12},
  {6_210, 14}, {22_594, 24},
}
private COPY_CODES = {
  {2, 0}, {3, 0}, {4, 0}, {5, 0}, {6, 0}, {7, 0}, {8, 0}, {9, 0}, {10, 1}, {12, 1}, {14, 2}, {18, 2},
  {22, 3}, {30, 3}, {38, 4}, {54, 4}, {70, 5}, {102, 5}, {134, 6}, {198, 7}, {326, 8}, {582, 9},
  {1_094, 10}, {2_118, 24},
}

# Decodes both forms of a stream from `one_command` and returns the
# output, which must be the same.
private def decode(streams : {Bytes, Bytes}) : Bytes
  outputs = streams.map { |bytes| Mica::Brotli.decode(bytes, limits: BrotliStreams::LIMITS, timeout: nil) }
  outputs[1].should eq(outputs[0])
  outputs[0]
end

private def expect_malformed(streams : {Bytes, Bytes}, detail : String) : Nil
  streams.each do |bytes|
    error = expect_raises(Malformed) { Mica::Brotli.decode(bytes, limits: BrotliStreams::LIMITS, timeout: nil) }
    error.detail.should eq(detail)
  end
end

# The length code for *length* in *codes*: its index, extra bit count and
# extra bits value.
private def length_code(codes : Tuple, length : UInt32) : {Int32, Int32, UInt32}
  codes.each_with_index do |(base, extra_bits), index|
    return {index, extra_bits, length - base} if base <= length < base + (1 << extra_bits)
  end
  raise "no length code for #{length}"
end

# The distance code (NPOSTFIX 0, NDIRECT 0) for *distance*: the code, its
# extra bit count and extra bits value (RFC 7932, section 4).
private def distance_code(distance : UInt32) : {Int32, Int32, UInt32}
  (16...64).each do |code|
    offset_code = code - 16
    extra_bits = 1 + (offset_code >> 1)
    base = ((2 + (offset_code & 1)) << extra_bits) - 4 + 1
    return {code, extra_bits, distance - base} if base <= distance < base + (1 << extra_bits)
  end
  raise "no distance code for #{distance}"
end

# The *index*-th literal of the test pattern: 'a' to 'd', not periodic at
# the distances tested.
private def pattern_literal(index : UInt32) : UInt8
  ('a'.ord + (index * 7 // 3) % 4).to_u8
end

# A stream (WBITS *window_bits*) of one last meta-block of *length*
# bytes (by default exactly the command's output): one command that
# inserts *literals* pattern literals and copies *copy_length* bytes from
# *distance* back, which past the window or the output so far is a
# static dictionary reference.
#
# Returns the stream in two forms: the meta-block last, and the meta-block
# followed by a last metadata meta-block of 64 bytes. The decoder takes its
# fast path only while enough input remains, so the second form runs the
# command through the fast path and the first through the careful one.
private def one_command(*, window_bits : UInt8 = 16, literals : UInt32, copy_length : UInt32, distance : UInt32,
                        length : UInt32? = nil) : {Bytes, Bytes}
  {false, true}.map do |padded|
    one_command_stream(window_bits, literals, copy_length, distance, length || literals + copy_length, padded)
  end
end

private def one_command_stream(window_bits : UInt8, literals : UInt32, copy_length : UInt32, distance : UInt32,
                               length : UInt32, padded : Bool) : Bytes
  insert_code, insert_bits, insert_extra = length_code(INSERT_CODES, literals)
  copy_code, copy_bits, copy_extra = length_code(COPY_CODES, copy_length)
  code, distance_bits, distance_extra = distance_code(distance)
  writer = BrotliStreams::BitWriter.new
  BrotliStreams.window(writer, window_bits.to_i32)
  BrotliStreams.metablock_header(writer, length.to_i32, last: !padded)
  3.times { writer.bits(0, 1) } # NBLTYPESL, NBLTYPESI, NBLTYPESD = 1
  writer.bits(0, 2).bits(0, 4)  # NPOSTFIX 0, NDIRECT 0
  writer.bits(0, 2)             # context mode LSB6
  writer.bits(0, 1).bits(0, 1)  # NTREESL, NTREESD = 1
  # 'a' to 'd', two bits each, written most significant bit first.
  BrotliStreams.simple_code(writer, 8, ['a'.ord, 'b'.ord, 'c'.ord, 'd'.ord])
  BrotliStreams.simple_code(writer, 10, [BrotliStreams.command_symbol(insert_code, copy_code)])
  BrotliStreams.simple_code(writer, 6, [code])
  writer.bits(insert_extra, insert_bits).bits(copy_extra, copy_bits)
  literals.times do |index|
    symbol = pattern_literal(index) - 'a'.ord
    writer.bits(symbol >> 1, 1).bits(symbol & 1, 1)
  end
  # A meta-block that ends after the insert reads no distance.
  writer.bits(distance_extra, distance_bits) if literals < length
  if padded
    writer.bits(1, 1).bits(0, 1)                        # ISLAST, not empty
    writer.bits(3, 2).bits(0, 1).bits(1, 2).bits(63, 8) # metadata, MSKIPBYTES 1, MSKIPLEN 64
    writer.align
    writer.bytes(Bytes.new(64, 0x6d_u8))
  end
  writer.align
  writer.to_slice
end

# What `one_command` decodes to when the copy is a back reference.
private def expected_copy(literals : UInt32, copy_length : UInt32, distance : UInt32) : Bytes
  output = Bytes.new((literals + copy_length).to_i32)
  literals.times { |index| output[index] = pattern_literal(index) }
  copy_length.times { |index| output[literals + index] = output[literals + index - distance] }
  output
end

# A dictionary word of the RFC's tables (Appendix A), by DOFFSET for
# the word lengths these specs use (4 and 24).
private def dictionary_word(length : UInt8, index : UInt16) : Bytes
  offset = length == 24 ? 122_016 : 0
  Mica::Brotli::Dictionary::DATA[offset + index.to_i32 * length, length.to_i32]
end

# Uppercases the first character of *word* by RFC 7932's rule (section
# 8): ASCII 'a' to 'z' flip bit 5; a 2-byte UTF-8 sequence flips bit 5 of
# its second byte; a longer one XORs its third byte with 5.
private def uppercase_first(word : Bytes) : Bytes
  copy = word.dup
  first = copy[0]
  if first < 0xC0
    copy[0] = first ^ 32 if 'a'.ord <= first <= 'z'.ord
  elsif first < 0xE0
    copy[1] ^= 32
  else
    copy[2] ^= 5
  end
  copy
end

describe "Mica::Brotli distance and length boundaries" do
  # #91: a back reference reaches at most min(output so far,
  # (1 << WBITS) - 16) bytes; a larger distance is a dictionary reference.
  describe "max backward distance (RFC 7932 4, 9.1)" do
    context "at the boundary: distance 1, the whole output so far, and (1 << 10) - 16 at WBITS 10" do
      it_satisfies "BROTLI-7932-4-distance-copy", "copies from distance 1, from distance 5 after 5 bytes, and from 1,008 at WBITS 10" do
        decode(one_command(literals: 5, copy_length: 3, distance: 1)).should eq(expected_copy(5, 3, 1))
        decode(one_command(literals: 5, copy_length: 3, distance: 5)).should eq(expected_copy(5, 3, 5))
        decode(one_command(window_bits: 10, literals: 1_100, copy_length: 3, distance: 1_008))
          .should eq(expected_copy(1_100, 3, 1_008))
      end
    end

    context "just past the boundary: one byte past the output so far, and 1,009 at WBITS 10" do
      it_satisfies "BROTLI-7932-4-distance-copy", "reads distance 6 after 5 bytes and 1,009 at WBITS 10 as dictionary references" do
        # Copy length 3 is not a dictionary word length, so the reference
        # is refused.
        expect_malformed(one_command(literals: 5, copy_length: 3, distance: 6),
          "Distance 6 is beyond the window and the copy length 3 is not a dictionary word length")
        expect_malformed(one_command(window_bits: 10, literals: 1_100, copy_length: 3, distance: 1_009),
          "Distance 1009 is beyond the window and the copy length 3 is not a dictionary word length")
      end
    end
  end

  # #88: a dictionary reference has copy length 4 to 24 and transform ID
  # 0 to 120; word ID = distance - (max distance + 1).
  describe "static dictionary references (RFC 7932 8)" do
    context "at the boundary: length 4 word 0 with transform 0, and length 24 word 31 with transform 120" do
      it_satisfies "BROTLI-7932-8-dictionary", "reads the first 4-byte word untransformed" do
        # No output yet: the max distance is 0 and distance 1 is word ID 0.
        decode(one_command(literals: 0, copy_length: 4, distance: 1)).should eq(dictionary_word(4, 0))
      end

      it_satisfies "BROTLI-7932-8-dictionary", "reads the last 24-byte word with transform 120 (\" \", uppercase first, \"='\")" do
        # Word ID (120 << 5) | 31 = 3,871, at distance 3,872.
        word = uppercase_first(dictionary_word(24, 31))
        expected = IO::Memory.new
        expected << " "
        expected.write(word)
        expected << "='"
        decode(one_command(literals: 0, copy_length: 24, distance: 3_872, length: 27)).should eq(expected.to_slice)
        # The last 4-byte word (index 1,023) with transform 120.
        last_four = uppercase_first(dictionary_word(4, 1_023))
        decode(one_command(literals: 0, copy_length: 4, distance: (120_u32 << 10) + 1_023 + 1, length: 7))
          .should eq(" #{String.new(last_four)}='".to_slice)
      end
    end

    context "just past the boundary: lengths 3 and 25, and transform 121" do
      it_satisfies "BROTLI-7932-8-dictionary", "refuses a dictionary reference of length 3 or 25" do
        expect_malformed(one_command(literals: 0, copy_length: 3, distance: 1),
          "Distance 1 is beyond the window and the copy length 3 is not a dictionary word length")
        expect_malformed(one_command(literals: 0, copy_length: 25, distance: 1),
          "Distance 1 is beyond the window and the copy length 25 is not a dictionary word length")
      end

      it_satisfies "BROTLI-7932-8-dictionary", "refuses transform 121 of a 4-byte word" do
        expect_malformed(one_command(literals: 0, copy_length: 4, distance: (121_u32 << 10) + 1, length: 8),
          "Dictionary transform 121 does not exist")
      end
    end
  end

  # #84: inserts, copies and dictionary words fit in the meta-block's
  # bytes left; MLEN is at most 16,777,216.
  describe "command lengths within MLEN (RFC 7932 5, 9.3)" do
    context "at the boundary: each length exactly fills its meta-block" do
      it_satisfies "BROTLI-7932-9.3-command-length", "decodes an insert, a copy and a dictionary word that end exactly at MLEN" do
        decode(one_command(literals: 1, copy_length: 2, distance: 1, length: 1)).should eq(expected_copy(1, 0, 1))
        decode(one_command(literals: 1, copy_length: 5, distance: 1, length: 6)).should eq(expected_copy(1, 5, 1))
        decode(one_command(literals: 0, copy_length: 4, distance: 1, length: 4)).should eq(dictionary_word(4, 0))
      end

      it_satisfies "BROTLI-7932-9.3-command-length", "decodes an insert of 16,777,216 literals and a copy of 16,777,215 bytes into the largest meta-block" do
        decode(one_command(literals: 16_777_216, copy_length: 2, distance: 1, length: 16_777_216))
          .should eq(expected_copy(16_777_216, 0, 1))
        decode(one_command(literals: 1, copy_length: 16_777_215, distance: 1)).should eq(Bytes.new(16_777_216, 'a'.ord.to_u8))
      end
    end

    context "just past the boundary: each length one byte past its meta-block" do
      it_satisfies "BROTLI-7932-9.3-command-length", "refuses an insert, a copy and a dictionary word one byte past MLEN" do
        expect_malformed(one_command(literals: 2, copy_length: 2, distance: 1, length: 1), "Insert length runs past the metablock")
        expect_malformed(one_command(literals: 1, copy_length: 5, distance: 1, length: 5), "Copy length runs past the metablock")
        expect_malformed(one_command(literals: 0, copy_length: 4, distance: 1, length: 3), "Dictionary word runs past the metablock")
      end

      it_satisfies "BROTLI-7932-9.3-command-length", "refuses an insert of 16,777,217 literals and a copy of 16,777,216 bytes in the largest meta-block" do
        expect_malformed(one_command(literals: 16_777_217, copy_length: 2, distance: 1, length: 16_777_216),
          "Insert length runs past the metablock")
        expect_malformed(one_command(literals: 1, copy_length: 16_777_216, distance: 1, length: 16_777_216),
          "Copy length runs past the metablock")
      end
    end
  end
end
