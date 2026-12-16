require "./support"

private alias Codec = Mica::Encoding::Codec
private alias ErrorMode = Mica::Encoding::ErrorMode

# Decodes *bytes* one byte per `convert` call, so a bound has to survive
# the state carried between calls.
private def decode_byte_by_byte(bytes : Bytes, codec : Codec, error_mode : ErrorMode) : String
  decoder = codec.decoder(error_mode)
  output = Bytes.new(Mica::Encoding::MIN_OUTPUT_BYTES)
  String.build do |io|
    bytes.each_index do |index|
      result = decoder.convert(bytes[index, 1], output, last: index == bytes.size - 1)
      io.write(output[0, result.written])
      raise Mica::Encoding::ConversionError.new(codec, result.problem || Mica::Encoding::Problem::InvalidSequence, result.offset) if result.error?
    end
  end
end

# Asserts that *bytes* decode to *expected* in every error mode, whole and
# byte by byte.
private def expect_decodes(bytes : Bytes, codec : Codec, expected : String) : Nil
  ErrorMode.values.each do |mode|
    Mica::Encoding.decode(bytes, codec, mode).should eq(expected)
    decode_byte_by_byte(bytes, codec, mode).should eq(expected)
  end
end

# Asserts that *bytes* raise "<name>: invalid byte sequence at byte 0" in
# `ErrorMode::Fatal` and decode to *replaced* in `ErrorMode::Replacement`,
# whole and byte by byte.
private def expect_refused(bytes : Bytes, codec : Codec, replaced : String) : Nil
  {->(input : Bytes) { Mica::Encoding.decode(input, codec, ErrorMode::Fatal) },
   ->(input : Bytes) { decode_byte_by_byte(input, codec, ErrorMode::Fatal) }}.each do |decode|
    error = expect_raises(Mica::Encoding::ConversionError, "#{codec.name}: invalid byte sequence at byte 0") { decode.call(bytes) }
    error.problem.should eq(Mica::Encoding::Problem::InvalidSequence)
    error.offset.should eq(0)
  end
  Mica::Encoding.decode(bytes, codec, ErrorMode::Replacement).should eq(replaced)
  decode_byte_by_byte(bytes, codec, ErrorMode::Replacement).should eq(replaced)
end

# The four gb18030 bytes for a four-byte *pointer* (WHATWG Encoding 10.2.2,
# the inverse of the decoder's pointer arithmetic).
private def gb18030_four_bytes(pointer : UInt32) : Bytes
  Bytes[
    (pointer // 12600 + 0x81).to_u8,
    (pointer % 12600 // 1260 + 0x30).to_u8,
    (pointer % 1260 // 10 + 0x81).to_u8,
    (pointer % 10 + 0x30).to_u8,
  ]
end

describe "Mica::Encoding UTF-8 decoder lower and upper boundaries (WHATWG Encoding 8.1.1)" do
  context "at the boundary: the smallest valid sequence after each lead class" do
    it_satisfies "ENC-UTF8-SUBPART", "decodes C2 80, E0 A0 80, E1 80 80, ED 80 80, F0 90 80 80, F1 80 80 80 and F4 80 80 80" do
      expect_decodes(Bytes[0xC2, 0x80], Codec::UTF8, "\u{80}")
      expect_decodes(Bytes[0xE0, 0xA0, 0x80], Codec::UTF8, "\u{800}")
      expect_decodes(Bytes[0xE1, 0x80, 0x80], Codec::UTF8, "\u{1000}")
      expect_decodes(Bytes[0xED, 0x80, 0x80], Codec::UTF8, "\u{D000}")
      expect_decodes(Bytes[0xF0, 0x90, 0x80, 0x80], Codec::UTF8, "\u{10000}")
      expect_decodes(Bytes[0xF1, 0x80, 0x80, 0x80], Codec::UTF8, "\u{40000}")
      expect_decodes(Bytes[0xF4, 0x80, 0x80, 0x80], Codec::UTF8, "\u{100000}")
    end
  end

  context "at the boundary: the largest valid sequence after each lead class" do
    it_satisfies "ENC-UTF8-SUBPART", "decodes DF BF, E0 BF BF, EC BF BF, ED 9F BF, EF BF BF, F0 BF BF BF and F4 8F BF BF" do
      expect_decodes(Bytes[0xDF, 0xBF], Codec::UTF8, "\u{7FF}")
      expect_decodes(Bytes[0xE0, 0xBF, 0xBF], Codec::UTF8, "\u{FFF}")
      expect_decodes(Bytes[0xEC, 0xBF, 0xBF], Codec::UTF8, "\u{CFFF}")
      expect_decodes(Bytes[0xED, 0x9F, 0xBF], Codec::UTF8, "\u{D7FF}")
      expect_decodes(Bytes[0xEF, 0xBF, 0xBF], Codec::UTF8, "\u{FFFF}")
      expect_decodes(Bytes[0xF0, 0xBF, 0xBF, 0xBF], Codec::UTF8, "\u{3FFFF}")
      expect_decodes(Bytes[0xF4, 0x8F, 0xBF, 0xBF], Codec::UTF8, "\u{10FFFF}")
    end

    it_satisfies "ENC-UTF8-SUBPART", "resets the bounds after each sequence, so E0 A0 80 then ED 9F BF then F4 8F BF BF all decode" do
      expect_decodes(Bytes[0xE0, 0xA0, 0x80, 0xED, 0x9F, 0xBF, 0xF4, 0x8F, 0xBF, 0xBF, 0xF0, 0x90, 0x80, 0x80], Codec::UTF8, "\u{800}\u{D7FF}\u{10FFFF}\u{10000}")
    end
  end

  context "just past the boundary: one below the smallest valid byte" do
    it_satisfies "ENC-UTF8-SUBPART", "refuses the lead C1 and the second bytes C2 7F, E0 9F, ED 7F, F0 8F and F4 7F" do
      expect_refused(Bytes[0xC1, 0xBF], Codec::UTF8, "\u{FFFD}\u{FFFD}")
      expect_refused(Bytes[0xC2, 0x7F], Codec::UTF8, "\u{FFFD}\u{7F}")
      expect_refused(Bytes[0xE0, 0x9F, 0xBF], Codec::UTF8, "\u{FFFD}\u{FFFD}\u{FFFD}")
      expect_refused(Bytes[0xED, 0x7F, 0xBF], Codec::UTF8, "\u{FFFD}\u{7F}\u{FFFD}")
      expect_refused(Bytes[0xF0, 0x8F, 0xBF, 0xBF], Codec::UTF8, "\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}")
      expect_refused(Bytes[0xF4, 0x7F, 0xBF, 0xBF], Codec::UTF8, "\u{FFFD}\u{7F}\u{FFFD}\u{FFFD}")
    end
  end

  context "just past the boundary: one above the largest valid byte" do
    it_satisfies "ENC-UTF8-SUBPART", "refuses the lead F5 and the second bytes DF C0, E0 C0, ED A0, F0 C0 and F4 90" do
      expect_refused(Bytes[0xF5, 0x80, 0x80, 0x80], Codec::UTF8, "\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}")
      expect_refused(Bytes[0xDF, 0xC0], Codec::UTF8, "\u{FFFD}\u{FFFD}")
      expect_refused(Bytes[0xE0, 0xC0, 0x80], Codec::UTF8, "\u{FFFD}\u{FFFD}\u{FFFD}")
      expect_refused(Bytes[0xED, 0xA0, 0x80], Codec::UTF8, "\u{FFFD}\u{FFFD}\u{FFFD}")
      expect_refused(Bytes[0xF0, 0xC0, 0x80, 0x80], Codec::UTF8, "\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}")
      expect_refused(Bytes[0xF4, 0x90, 0x80, 0x80], Codec::UTF8, "\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}")
    end

    it_satisfies "ENC-UTF8-SUBPART", "refuses the third and fourth bytes 7F and C0 after a valid second byte" do
      expect_refused(Bytes[0xE0, 0xA0, 0x7F], Codec::UTF8, "\u{FFFD}\u{7F}")
      expect_refused(Bytes[0xE0, 0xA0, 0xC0], Codec::UTF8, "\u{FFFD}\u{FFFD}")
      expect_refused(Bytes[0xF4, 0x8F, 0xBF, 0x7F], Codec::UTF8, "\u{FFFD}\u{7F}")
      expect_refused(Bytes[0xF4, 0x8F, 0xBF, 0xC0], Codec::UTF8, "\u{FFFD}\u{FFFD}")
    end
  end

  context "just past the boundary: the input ends inside a sequence" do
    it_satisfies "ENC-UTF8-SUBPART", "reports E0 A0 and F4 8F BF at the end as one incomplete sequence at byte 0" do
      {Bytes[0xE0, 0xA0], Bytes[0xF4, 0x8F, 0xBF]}.each do |bytes|
        error = expect_raises(Mica::Encoding::ConversionError, "UTF-8: incomplete byte sequence at the end of the input at byte 0") do
          Mica::Encoding.decode(bytes, Codec::UTF8, ErrorMode::Fatal)
        end
        error.problem.should eq(Mica::Encoding::Problem::IncompleteSequence)
        Mica::Encoding.decode(bytes, Codec::UTF8, ErrorMode::Replacement).should eq("\u{FFFD}")
        decode_byte_by_byte(bytes, Codec::UTF8, ErrorMode::Replacement).should eq("\u{FFFD}")
      end
      Mica::Encoding.decode(Bytes.new(0), Codec::UTF8, ErrorMode::Fatal).should eq("")
    end
  end
end

describe "Mica::Encoding gb18030 four-byte pointer range (WHATWG Encoding 10.2.1)" do
  it "writes the pointers the issue names as the bytes it names" do
    gb18030_four_bytes(0_u32).should eq(Bytes[0x81, 0x30, 0x81, 0x30])
    gb18030_four_bytes(39_419_u32).should eq(Bytes[0x84, 0x31, 0xA4, 0x39])
    gb18030_four_bytes(39_420_u32).should eq(Bytes[0x84, 0x31, 0xA5, 0x30])
    gb18030_four_bytes(188_999_u32).should eq(Bytes[0x8F, 0x39, 0xFE, 0x39])
    gb18030_four_bytes(189_000_u32).should eq(Bytes[0x90, 0x30, 0x81, 0x30])
    gb18030_four_bytes(1_237_575_u32).should eq(Bytes[0xE3, 0x32, 0x9A, 0x35])
    gb18030_four_bytes(1_237_576_u32).should eq(Bytes[0xE3, 0x32, 0x9A, 0x36])
  end

  {Codec::GB18030, Codec::GBK}.each do |codec|
    context "at the boundary: #{codec.name}, the smallest pointer of each range" do
      it_satisfies "ENC-CJK", "decodes pointer 0 to U+0080 and pointer 189,000 to U+10000" do
        expect_decodes(gb18030_four_bytes(0_u32), codec, "\u{80}")
        expect_decodes(gb18030_four_bytes(189_000_u32), codec, "\u{10000}")
      end
    end

    context "at the boundary: #{codec.name}, the largest pointer of each range" do
      it_satisfies "ENC-CJK", "decodes pointer 39,419 to U+FFFF and pointer 1,237,575 to U+10FFFF" do
        expect_decodes(gb18030_four_bytes(39_419_u32), codec, "\u{FFFF}")
        expect_decodes(gb18030_four_bytes(1_237_575_u32), codec, "\u{10FFFF}")
      end
    end

    context "just past the boundary: #{codec.name}, the pointers in the gap and above the end" do
      it_satisfies "ENC-CJK", "refuses pointers 39,420, 188,999, 1,237,576 and the last four-byte pointer 1,587,599 as one error each" do
        {39_420_u32, 188_999_u32, 1_237_576_u32, 1_587_599_u32}.each do |pointer|
          expect_refused(gb18030_four_bytes(pointer), codec, "\u{FFFD}")
        end
        gb18030_four_bytes(1_587_599_u32).should eq(Bytes[0xFE, 0x39, 0xFE, 0x39])
        # The decoder goes on after the error: the next character is intact.
        Mica::Encoding.decode(Bytes[0x84, 0x31, 0xA5, 0x30, 0x41], codec, ErrorMode::Replacement).should eq("\u{FFFD}A")
      end
    end
  end
end
