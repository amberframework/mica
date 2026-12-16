require "./support"

private alias Codec = Mica::Encoding::Codec
private alias ErrorMode = Mica::Encoding::ErrorMode

private MIN_OUTPUT   = Mica::Encoding::MIN_OUTPUT_BYTES
private TOO_SMALL    = "Output buffer must hold at least 16 bytes"
private SEED         = ENV["MICA_ENCODING_SEED"]?.try(&.to_u64) || 20261216_u64
private ENCODE_STEPS = "a\u{A5}\\\u{3000}亜\u{10FFFF}€\u{FF61}😀\u{80}b".to_slice

# Converts *input* through *converter* into an output buffer of exactly
# `MIN_OUTPUT_BYTES`, checking that every call writes within the buffer
# and makes progress, and returns everything written.
private def convert_in_minimum_buffers(converter : Mica::Encoding::Decoder | Mica::Encoding::Encoder, input : Bytes) : Bytes
  output = Bytes.new(MIN_OUTPUT)
  remaining = input
  io = IO::Memory.new
  loop do
    result = converter.convert(remaining, output, last: true)
    result.written.should be <= MIN_OUTPUT
    io.write(output[0, result.written])
    remaining = remaining[result.read..]
    break unless result.output_full?
    fail "#{converter.codec}: no progress into #{MIN_OUTPUT} bytes" if result.read == 0 && result.written == 0
  end
  io.to_slice
end

# Converts *input* into an output buffer of *size* bytes in one call and
# returns the status and the bytes written.
private def convert_once(converter : Mica::Encoding::Decoder | Mica::Encoding::Encoder, input : Bytes, size : UInt64) : {Mica::Encoding::Status, Bytes}
  output = Bytes.new(size.to_i32)
  result = converter.convert(input, output, last: true)
  {result.status, output[0, result.written]}
end

describe "Mica::Encoding converter output buffer of at least MIN_OUTPUT_BYTES (WHATWG Encoding 4.1)" do
  it "is 16 bytes" do
    MIN_OUTPUT.should eq(16)
  end

  context "at the boundary: an output buffer of exactly 16 bytes" do
    it_satisfies "ENC-OUTPUT-BUFFER", "decodes in every encoding and error mode, never past the buffer and always making progress" do
      random = Random::PCG32.new(SEED)
      Codec.values.each do |codec|
        ErrorMode.values.each do |mode|
          8.times do
            input = random_encoding_bytes(random, 200)
            _, whole = convert_once(codec.decoder(mode), input, codec.max_decoded_size(input.size.to_u32) + MIN_OUTPUT)
            convert_in_minimum_buffers(codec.decoder(mode), input).should eq(whole)
          end
        end
      end
    end

    it_satisfies "ENC-OUTPUT-BUFFER", "encodes in every encoding and error mode, the longest steps included, never past the buffer and always making progress" do
      random = Random::PCG32.new(SEED + 1)
      Codec.values.each do |codec|
        next unless codec.encodes?
        ErrorMode.values.each do |mode|
          inputs = [ENCODE_STEPS, Bytes[0xFF, 0x61, 0xF4, 0x8F, 0xBF, 0xBF, 0xC0]]
          6.times { inputs << random_encoding_text(random, 40) }
          inputs.each do |input|
            _, whole = convert_once(codec.encoder(mode), input, codec.max_encoded_size(input.size.to_u32, mode) + MIN_OUTPUT)
            convert_in_minimum_buffers(codec.encoder(mode), input).should eq(whole)
          end
        end
      end
    end
  end

  context "at the boundary: an output buffer of max_decoded_size or max_encoded_size plus 16 bytes" do
    it_satisfies "ENC-OUTPUT-BUFFER", "finishes the input in one call in every encoding" do
      random = Random::PCG32.new(SEED + 2)
      Codec.values.each do |codec|
        ErrorMode.values.each do |mode|
          input = random_encoding_bytes(random, 200)
          status, _ = convert_once(codec.decoder(mode), input, codec.max_decoded_size(input.size.to_u32) + MIN_OUTPUT)
          status.should_not eq(Mica::Encoding::Status::OutputFull)
          next unless codec.encodes?
          text = random_encoding_text(random, 40)
          status, _ = convert_once(codec.encoder(mode), text, codec.max_encoded_size(text.size.to_u32, mode) + MIN_OUTPUT)
          status.should_not eq(Mica::Encoding::Status::OutputFull)
        end
      end
    end
  end

  context "just past the boundary: an output buffer of 15 bytes" do
    it_satisfies "ENC-OUTPUT-BUFFER", "raises ArgumentError from every decoder and encoder before reading" do
      Codec.values.each do |codec|
        decoder = codec.decoder
        expect_raises(ArgumentError, TOO_SMALL) { decoder.convert("a".to_slice, Bytes.new(MIN_OUTPUT - 1), last: true) }
        decoder.position.should eq(0)
        next unless codec.encodes?
        encoder = codec.encoder
        expect_raises(ArgumentError, TOO_SMALL) { encoder.convert("a".to_slice, Bytes.new(MIN_OUTPUT - 1), last: true) }
        encoder.position.should eq(0)
      end
    end
  end

  context "just past the boundary: no output buffer (0 bytes)" do
    it_satisfies "ENC-OUTPUT-BUFFER", "raises ArgumentError from every decoder and encoder, also for empty input" do
      Codec.values.each do |codec|
        expect_raises(ArgumentError, TOO_SMALL) { codec.decoder.convert(Bytes.new(0), Bytes.new(0), last: true) }
        next unless codec.encodes?
        expect_raises(ArgumentError, TOO_SMALL) { codec.encoder.convert(Bytes.new(0), Bytes.new(0), last: true) }
      end
    end
  end
end

describe "Mica::Encoding worst-case output growth (WHATWG Encoding 4.1)" do
  context "at the boundary: empty input" do
    it_satisfies "ENC-OUTPUT-BOUND", "writes nothing, decoding or encoding, in every encoding and error mode" do
      Codec.values.each do |codec|
        codec.max_decoded_size(0).should eq(3)
        ErrorMode.values.each do |mode|
          Mica::Encoding.decode(Bytes.new(0), codec, mode).should eq("")
          next unless codec.encodes?
          Mica::Encoding.encode(Bytes.new(0), codec, mode).should eq(Bytes.new(0))
        end
      end
      # The byte order mark comes with the first character, not on its own.
      Mica::Encoding.encode(Bytes.new(0), Codec::UTF16).should eq(Bytes.new(0))
      Mica::Encoding.encode(Bytes.new(0), Codec::UTF32).should eq(Bytes.new(0))
      Mica::Encoding.encode("a", Codec::UTF16).should eq(Bytes[0xFF, 0xFE, 0x61, 0x00])
      Codec::UTF8.max_encoded_size(0).should eq(0)
      Codec::UTF16.max_encoded_size(0).should eq(2)
      Codec::UTF32.max_encoded_size(0).should eq(4)
      Codec::ShiftJIS.max_encoded_size(0, ErrorMode::Replacement).should eq(3)
    end
  end

  context "at the boundary: the inputs that reach each bound" do
    it_satisfies "ENC-OUTPUT-BOUND", "decodes to exactly max_decoded_size: UTF-8 3n + 3, UTF-16LE n / 2 * 3 + 3, UTF-32LE n + 3" do
      output = Bytes.new(256)

      # A lead byte held from the last call, then n bytes that each fail.
      utf8 = Codec::UTF8.decoder(ErrorMode::Replacement)
      utf8.convert(Bytes[0xE3], output, last: false).written.should eq(0)
      utf8.convert(Bytes.new(10, 0xFF_u8), output, last: true).written.should eq(Codec::UTF8.max_decoded_size(10))
      Codec::UTF8.max_decoded_size(10).should eq(33)

      # A lead surrogate held from the last call, then lone lead surrogates
      # (and, for odd n, a trailing byte).
      {10, 11}.each do |size|
        utf16 = Codec::UTF16LE.decoder(ErrorMode::Replacement)
        utf16.convert(Bytes[0x00, 0xD8], output, last: false).written.should eq(0)
        input = Bytes.new(size) { |index| index.odd? ? 0xD8_u8 : 0x00_u8 }
        utf16.convert(input, output, last: true).written.should eq(Codec::UTF16LE.max_decoded_size(size.to_u32))
      end
      Codec::UTF16LE.max_decoded_size(11).should eq(18)

      # Three bytes of U+10000 held from the last call, then one byte that
      # completes it and n - 1 bytes of U+10FFFF.
      utf32 = Codec::UTF32LE.decoder(ErrorMode::Replacement)
      utf32.convert(Bytes[0x00, 0x00, 0x01], output, last: false).written.should eq(0)
      input = Bytes[0x00, 0xFF, 0xFF, 0x10, 0x00, 0xFF, 0xFF, 0x10, 0x00]
      utf32.convert(input, output, last: true).written.should eq(Codec::UTF32LE.max_decoded_size(9))
      Codec::UTF32LE.max_decoded_size(9).should eq(12)
    end

    it_satisfies "ENC-OUTPUT-BOUND", "encodes to exactly max_encoded_size: UTF-8 3n, UTF-16 2n + 2, UTF-32 4n + 4, legacy 8n + 3 (replacement) and 3 for n = 0" do
      output = Bytes.new(256)
      ten_invalid = Bytes.new(10, 0xFF_u8)
      Mica::Encoding.encode(ten_invalid, Codec::UTF8, ErrorMode::Replacement).size.should eq(Codec::UTF8.max_encoded_size(10, ErrorMode::Replacement))
      Mica::Encoding.encode("aaaaaaaaaa", Codec::UTF16).size.should eq(Codec::UTF16.max_encoded_size(10))
      Mica::Encoding.encode("aaaaaaaaaa", Codec::UTF32).size.should eq(Codec::UTF32.max_encoded_size(10))
      {Codec::UTF8.max_encoded_size(10), Codec::UTF16.max_encoded_size(10), Codec::UTF32.max_encoded_size(10)}.should eq({30, 22, 44})

      # ISO-2022-JP left in JIS X 0208 by the last call: a character
      # reference (8 bytes) for each failing byte needs one escape first.
      jis = Codec::ISO2022JP.encoder(ErrorMode::Replacement)
      jis.convert("亜".to_slice, output, last: false)
      jis.convert(ten_invalid, output, last: true).written.should eq(Codec::ISO2022JP.max_encoded_size(10, ErrorMode::Replacement))
      Codec::ISO2022JP.max_encoded_size(10, ErrorMode::Replacement).should eq(83)

      # Fatal: the closing escape alone, for no input.
      jis = Codec::ISO2022JP.encoder(ErrorMode::Fatal)
      jis.convert("亜".to_slice, output, last: false)
      jis.convert(Bytes.new(0), output, last: true).written.should eq(Codec::ISO2022JP.max_encoded_size(0))
      # One ASCII byte after JIS X 0208 takes an escape: 4 bytes, within 3n + 3 = 6.
      jis = Codec::ISO2022JP.encoder(ErrorMode::Fatal)
      jis.convert("亜".to_slice, output, last: false)
      jis.convert("a".to_slice, output, last: true).written.should eq(4)
      Codec::ISO2022JP.max_encoded_size(1).should eq(6)
      # An escape before every character: U+00A5 needs Roman (ESC ( J 5C)
      # and a backslash needs ASCII again (ESC ( B 5C), 8 bytes for every
      # 3 bytes of input, within 3n + 3.
      run = ("\u{A5}\\" * 5).to_slice
      run.size.should eq(15)
      escaped = Mica::Encoding.encode(run, Codec::ISO2022JP)
      escaped.should eq(("\e(J\\\e(B\\" * 5).to_slice)
      escaped.size.should eq(40)
      escaped.size.should be <= Codec::ISO2022JP.max_encoded_size(run.size.to_u32)
      Codec::ISO2022JP.max_encoded_size(15).should eq(48)
    end

    it_satisfies "ENC-OUTPUT-BOUND", "takes the largest input size, UInt32::MAX, without overflow" do
      # A byte count never goes below 0, so the size is a UInt32 and a
      # negative size cannot be passed; the bounds need 64 bits.
      Codec::UTF8.max_decoded_size(UInt32::MAX).should eq(12_884_901_888_u64)
      Codec::UTF16LE.max_decoded_size(UInt32::MAX).should eq(6_442_450_944_u64)
      Codec::UTF32LE.max_decoded_size(UInt32::MAX).should eq(4_294_967_298_u64)
      Codec::UTF8.max_encoded_size(UInt32::MAX).should eq(12_884_901_885_u64)
      Codec::UTF16.max_encoded_size(UInt32::MAX).should eq(8_589_934_592_u64)
      Codec::UTF32.max_encoded_size(UInt32::MAX).should eq(17_179_869_184_u64)
      Codec::ShiftJIS.max_encoded_size(UInt32::MAX, ErrorMode::Fatal).should eq(12_884_901_888_u64)
      Codec::ShiftJIS.max_encoded_size(UInt32::MAX, ErrorMode::Replacement).should eq(34_359_738_363_u64)
      # The largest Bytes size, which every caller's input.size.to_u32 is at most.
      Codec::UTF8.max_decoded_size(Int32::MAX.to_u32).should eq(6_442_450_944_u64)
      Codec::ShiftJIS.max_encoded_size(Int32::MAX.to_u32, ErrorMode::Replacement).should eq(17_179_869_179_u64)
    end
  end
end

describe "Mica::Encoding one-shot size caps (WHATWG Encoding 4.1)" do
  # Every input here is a view of a small buffer whose size is set to the
  # case's length: the cap is checked before a byte is read, and the
  # inputs that pass it fail on their first unit, so nothing past the
  # buffer is read.
  invalid_utf32 = Bytes.new(64) { |index| index % 4 == 2 ? 0x11_u8 : 0x00_u8 } # U+110000, little-endian
  invalid_utf8 = Bytes.new(64, 0xFF_u8)
  view = ->(buffer : Bytes, size : Int32) { Bytes.new(buffer.to_unsafe, size, read_only: true) }

  context "just past the boundary: decode with max_decoded_size(n) + 16 = Int32::MAX" do
    it_satisfies "ENC-ONE-SHOT-CAP", "raises ArgumentError for UTF-32LE, UTF-16LE and UTF-8 one byte past their largest n" do
      {
        {Codec::UTF32LE, Int32::MAX - 19, invalid_utf32},
        {Codec::UTF16LE, 1_431_655_752, invalid_utf32},
        {Codec::UTF8, 715_827_876, invalid_utf8},
      }.each do |codec, size, buffer|
        (codec.max_decoded_size(size.to_u32) + MIN_OUTPUT).should eq(Int32::MAX)
        (codec.max_decoded_size((size - 1).to_u32) + MIN_OUTPUT).should be <= Int32::MAX - 1
        expect_raises(ArgumentError, "Input too large to decode into one String") do
          codec.decoder(ErrorMode::Fatal).decode(view.call(buffer, size))
        end
      end
    end
  end

  context "just past the boundary: encode with max_encoded_size(n) + 16 = Int32::MAX + 1" do
    it_satisfies "ENC-ONE-SHOT-CAP", "raises ArgumentError for UTF-8, UTF-16 and windows-1252 past their largest n" do
      {
        {Codec::UTF8, ErrorMode::Fatal, 715_827_878},
        {Codec::UTF16, ErrorMode::Fatal, 1_073_741_815},
        {Codec::Windows1252, ErrorMode::Replacement, 268_435_454},
      }.each do |codec, mode, size|
        (codec.max_encoded_size(size.to_u32, mode) + MIN_OUTPUT).should be > Int32::MAX
        (codec.max_encoded_size((size - 1).to_u32, mode) + MIN_OUTPUT).should be <= Int32::MAX
        expect_raises(ArgumentError, "Input too large to encode in one call") do
          codec.encoder(mode).encode(view.call(invalid_utf8, size))
        end
      end
    end
  end

  context "at the boundary: the largest n each one-shot cap passes" do
    it_satisfies "ENC-ONE-SHOT-CAP", "gives max_decoded_size(n) + 16 = Int32::MAX - 1 and max_encoded_size(n) + 16 = Int32::MAX" do
      (Codec::UTF32LE.max_decoded_size((Int32::MAX - 20).to_u32) + MIN_OUTPUT).should eq(Int32::MAX - 1)
      (Codec::UTF8.max_encoded_size(715_827_877) + MIN_OUTPUT).should eq(Int32::MAX)
    end
  end

  # The two cases at the caps allocate a 2 GiB String (untouched) and a
  # 2 GiB Bytes (zero-filled), so they run with MICA_LARGE_SPECS=1, as
  # spec/deflate/one_shot_limit_spec.cr does; CI's `spec` job sets it.
  if ENV["MICA_LARGE_SPECS"]? == "1"
    context "at the boundary: decode with max_decoded_size(n) + 16 = Int32::MAX - 1" do
      it_satisfies "ENC-ONE-SHOT-CAP", "passes the cap and decodes (UTF-32LE, n = 2,147,483,627)" do
        size = Int32::MAX - 20
        (Codec::UTF32LE.max_decoded_size(size.to_u32) + MIN_OUTPUT).should eq(Int32::MAX - 1)
        # Past the cap the decoder runs and stops at the first invalid unit.
        expect_raises(Mica::Encoding::ConversionError, "UTF-32LE: invalid byte sequence at byte 0") do
          Codec::UTF32LE.decoder(ErrorMode::Fatal).decode(view.call(invalid_utf32, size))
        end
      end
    end

    context "at the boundary: encode with max_encoded_size(n) + 16 = Int32::MAX" do
      it_satisfies "ENC-ONE-SHOT-CAP", "passes the cap and encodes (UTF-8, n = 715,827,877; allocates a 2 GiB output once)" do
        size = 715_827_877
        (Codec::UTF8.max_encoded_size(size.to_u32) + MIN_OUTPUT).should eq(Int32::MAX)
        expect_raises(Mica::Encoding::ConversionError, "UTF-8: invalid byte sequence at byte 0") do
          Codec::UTF8.encoder(ErrorMode::Fatal).encode(view.call(invalid_utf8, size))
        end
      end
    end
  else
    pending "decodes and encodes at the one-shot caps (set MICA_LARGE_SPECS=1)"
  end
end
