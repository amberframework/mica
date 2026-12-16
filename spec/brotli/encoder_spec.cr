require "./support/encoder_inputs"

private def round_trip(input : Bytes, quality : Int32, window_bits : Int32 = 22) : Bytes
  encoded = Mica::Brotli.encode(input, quality: quality, window_bits: window_bits)
  BrotliEncoderInputs.decode(encoded).should eq(input)
  encoded
end

# *block* random bytes, random bytes up to *distance*, then the first
# *block* bytes again: the repeat starts exactly *distance* bytes after
# its source, and random bytes have nothing else to match.
private def repeat_at(distance : UInt32, block : UInt16) : Bytes
  random = Random.new(11)
  input = Bytes.new(distance.to_i32 + block.to_i32)
  distance.times { |index| input[index] = random.rand(256).to_u8 }
  input[distance.to_i32, block.to_i32].copy_from(input[0, block.to_i32])
  input
end

# Text of exactly *size* bytes that compresses well (few literals).
private def compressible_text(size : UInt32) : Bytes
  chunk = BrotliEncoderInputs.text(65_536)
  Bytes.new(size.to_i32) { |index| chunk[index % chunk.size] }
end

describe Mica::Brotli do
  describe ".encode" do
    it_satisfies "BROTLI-ENC-roundtrip-qualities", "round-trips every input shape at every quality" do
      BrotliEncoderInputs.all.each do |name, input|
        (0..11).each do |quality|
          encoded = round_trip(input, quality)
          (name == "random" || input.size < 2 || encoded.size < input.size).should be_true
        end
      end
    end

    it_satisfies "BROTLI-ENC-roundtrip-windows", "round-trips with windows from 10 to 24 bits, also with matches the window cuts off" do
      input = BrotliEncoderInputs.join(BrotliEncoderInputs.text(5_000), BrotliEncoderInputs.random_bytes(3_000), BrotliEncoderInputs.text(5_000))
      {0, 1, 4, 5, 9, 10}.each do |quality|
        (10..24).each { |bits| round_trip(input, quality, bits) }
      end
    end

    it_satisfies "BROTLI-ENC-reference-files", "round-trips google/brotli's test files" do
      files = BrotliEncoderInputs.reference_files
      pending!("run conformance/brotli/fetch_testdata.rb") if files.empty?
      files.each do |name, input|
        (0..11).each do |quality|
          next if quality >= 10 && input.size > 200_000
          round_trip(input, quality, quality.even? ? 22 : 16)
        end
      end
    end

    it_satisfies "BROTLI-ENC-metablocks", "splits input larger than a metablock across several, with matches reaching back across them" do
      text = BrotliEncoderInputs.text(300_000)
      input = BrotliEncoderInputs.join(text, text, text, text)
      {1, 5}.each { |quality| round_trip(input, quality) }
    end

    it_satisfies "BROTLI-ENC-uncompressed", "stores incompressible input in uncompressed metablocks, a few bytes over its size" do
      input = BrotliEncoderInputs.random_bytes(50_000)
      {0, 5, 11}.each do |quality|
        round_trip(input, quality).size.should be <= input.size + 8
      end
    end

    it_satisfies "BROTLI-ENC-dictionary", "uses static dictionary words for short text with nothing to match" do
      input = "the information about government and development".to_slice
      round_trip(input, 11).size.should be < input.size - 10
    end

    it_satisfies "BROTLI-ENC-deterministic", "gives the same bytes for the same input and options" do
      input = BrotliEncoderInputs.html(20_000)
      (0..11).each do |quality|
        Mica::Brotli.encode(input, quality: quality).should eq(Mica::Brotli.encode(input, quality: quality))
      end
    end

    it_satisfies "BROTLI-ENC-quality-ladder", "compresses text smaller at quality 5 than at 1, and at 11 than at 5" do
      input = BrotliEncoderInputs.html(60_000)
      sizes = {1, 5, 11}.map { |quality| round_trip(input, quality).size }
      sizes[1].should be < sizes[0]
      sizes[2].should be < sizes[1]
    end

    it_satisfies "BROTLI-ENC-arguments", "raises ArgumentError for a quality outside 0 to 11 or a window outside 10 to 24" do
      {-1, 12}.each do |quality|
        expect_raises(ArgumentError, /quality/) { Mica::Brotli.encode(Bytes[1], quality: quality) }
      end
      {9, 25}.each do |bits|
        expect_raises(ArgumentError, /window_bits/) { Mica::Brotli.encode(Bytes[1], window_bits: bits) }
      end
    end

    # #89: no match reaches past (1 << window_bits) - 16 bytes. A repeat
    # the encoder matches shrinks the stream by about the repeat's size;
    # one it cannot reach leaves random bytes the size of the input.
    describe "the max backward distance" do
      context "at the boundary: a repeat at exactly (1 << window_bits) - 16" do
        it_satisfies "BROTLI-ENC-roundtrip-windows", "matches a repeat at distance 1,008 under window_bits 10 at every quality" do
          input = repeat_at(1_008_u32, 900_u16)
          (0..11).each do |quality|
            round_trip(input, quality, 10).size.should be < input.size - 450
          end
        end

        it_satisfies "BROTLI-ENC-roundtrip-windows", "matches a repeat at distance 16,777,200 under window_bits 24 at quality 9" do
          input = repeat_at(16_777_200_u32, 4_096_u16)
          round_trip(input, 9, 24).size.should be < input.size - 2_048
        end
      end

      context "just past the boundary: a repeat one byte farther" do
        it_satisfies "BROTLI-ENC-roundtrip-windows", "leaves a repeat at distance 1,009 under window_bits 10 unmatched at every quality" do
          input = repeat_at(1_009_u32, 900_u16)
          (0..11).each do |quality|
            encoded = round_trip(input, quality, 10)
            encoded.size.should be >= input.size
            Mica::Brotli.decode(encoded, limits: Mica::Brotli::DecodeLimits.custom(max_window_bytes: 1_024), timeout: nil)
              .should eq(input)
          end
        end

        it_satisfies "BROTLI-ENC-roundtrip-windows", "leaves a repeat at distance 16,777,201 under window_bits 24 unmatched at quality 9" do
          input = repeat_at(16_777_201_u32, 4_096_u16)
          round_trip(input, 9, 24).size.should be >= input.size
        end
      end
    end

    # #90: MLEN is at most 16,777,216 (2^24). A meta-block longer than that
    # has no MLEN encoding, so its header would be wrong and the round trip
    # would fail.
    describe "meta-block lengths" do
      context "at the boundary: empty, 1 byte and 2^24 bytes" do
        it_satisfies "BROTLI-ENC-metablocks", "writes the empty stream for empty input and one meta-block for 1 byte" do
          {0, 11}.each do |quality|
            # WBITS 22 (bits 1, 101), then ISLAST and ISLASTEMPTY: 0x3b.
            round_trip(Bytes.empty, quality).should eq(Bytes[0x3b])
            # One uncompressed meta-block of MLEN 1 (4 nibbles of 0), the
            # byte, then the empty last meta-block.
            round_trip(Bytes[0x61], quality).should eq(Bytes[0x0b, 0x00, 0x80, 0x61, 0x03])
          end
        end

        it_satisfies "BROTLI-ENC-metablocks", "round-trips 2^24 bytes under window_bits 24" do
          input = compressible_text(16_777_216_u32)
          {1, 5, 9}.each { |quality| round_trip(input, quality, 24) }
        end
      end

      context "just past the boundary: 2^24 + 1 bytes" do
        it_satisfies "BROTLI-ENC-metablocks", "splits 2^24 + 1 bytes into meta-blocks that round-trip under window_bits 24" do
          input = compressible_text(16_777_217_u32)
          {1, 5, 9}.each { |quality| round_trip(input, quality, 24) }
        end
      end
    end
  end
end
