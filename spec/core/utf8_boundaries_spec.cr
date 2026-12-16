require "../spec_helper"

# Boundary specs for RFC 3629 section 3 in Mica::Core: the UTF-32 code unit
# range the transcoder accepts, and the edges of each strict UTF-8
# sequence form that Mica::Core::UTF8 decodes.

private alias UTF8Problem = Mica::Core::UTF8::Problem

private def transcode_utf32(units : Array(UInt32), encoding : Mica::Core::Encoding) : Bytes
  source = IO::Memory.new
  format = encoding.utf32_be? ? IO::ByteFormat::BigEndian : IO::ByteFormat::LittleEndian
  units.each { |unit| source.write_bytes(unit, format) }
  source.rewind
  transcoder = Mica::Core::Transcoder.new(source, encoding)
  output = IO::Memory.new
  buffer = Bytes.new(64)
  while (count = transcoder.read(buffer)) > 0
    output.write(buffer[0, count])
  end
  output.to_slice
end

# Returns *sequence* after a non-ASCII prefix of *prefix_bytes* bytes ("é"
# repeated), so `first_invalid_offset` reaches it through its DFA and, past
# 512 bytes, through its two-stream pass.
private def after_prefix(sequence : Bytes, prefix_bytes : UInt16) : Bytes
  io = IO::Memory.new
  (prefix_bytes // 2).times { io.write(Bytes[0xC3, 0xA9]) }
  io.write(sequence)
  io.write(Bytes[0x61])
  io.to_slice
end

describe "Mica::Core::Transcoder UTF-32 code unit range (RFC 3629 3)" do
  invalid = Mica::Core::Transcoder::INVALID_UNIT
  {Mica::Core::Encoding::UTF32BE, Mica::Core::Encoding::UTF32LE}.each do |encoding|
    context "at the boundary: #{encoding} units 0x0, 0xD7FF, 0xE000 and 0x10FFFF" do
      it "encodes each as UTF-8" do
        transcode_utf32([0x0_u32], encoding).should eq(Bytes[0x00])
        transcode_utf32([0xD7FF_u32], encoding).should eq(Bytes[0xED, 0x9F, 0xBF])
        transcode_utf32([0xE000_u32], encoding).should eq(Bytes[0xEE, 0x80, 0x80])
        transcode_utf32([0x10FFFF_u32], encoding).should eq(Bytes[0xF4, 0x8F, 0xBF, 0xBF])
      end
    end

    context "just past the boundary: #{encoding} units 0xD800, 0xDFFF, 0x110000 and 0xFFFFFFFF" do
      it "turns each into one INVALID_UNIT byte and goes on" do
        {0xD800_u32, 0xDFFF_u32, 0x110000_u32, 0xFFFFFFFF_u32}.each do |unit|
          transcode_utf32([unit, 0x41_u32], encoding).should eq(Bytes[invalid, 0x41])
        end
      end
    end
  end
end

describe "Mica::Core::UTF8 sequence edges (RFC 3629 3)" do
  context "at the boundary: the smallest and largest 2- and 4-byte sequences" do
    it "decodes each and finds no invalid offset" do
      {
        Bytes[0xC2, 0x80]             => {0x80, 2},
        Bytes[0xDF, 0xBF]             => {0x7FF, 2},
        Bytes[0xF0, 0x90, 0x80, 0x80] => {0x10000, 4},
        Bytes[0xF4, 0x8F, 0xBF, 0xBF] => {0x10FFFF, 4},
      }.each do |bytes, expected|
        Mica::Core::UTF8.decode(bytes).should eq(expected)
        Mica::Core::UTF8.first_invalid_offset(bytes).should be_nil
        {64_u16, 600_u16}.each do |prefix_bytes|
          Mica::Core::UTF8.first_invalid_offset(after_prefix(bytes, prefix_bytes)).should be_nil
        end
      end
    end
  end

  context "just past the boundary: one below the smallest 2- and 4-byte sequences" do
    it "rejects C1 BF and F0 8F BF BF as Overlong at offset 0" do
      {Bytes[0xC1, 0xBF], Bytes[0xF0, 0x8F, 0xBF, 0xBF]}.each do |bytes|
        code, length = Mica::Core::UTF8.decode(bytes)
        length.should eq(0)
        Mica::Core::UTF8.problem(code).should eq(UTF8Problem::Overlong)
        Mica::Core::UTF8.problem(code).describe.should eq("overlong UTF-8 encoding")
        Mica::Core::UTF8.first_invalid_offset(bytes).should eq(0)
        {64_u16, 600_u16}.each do |prefix_bytes|
          Mica::Core::UTF8.first_invalid_offset(after_prefix(bytes, prefix_bytes)).should eq(prefix_bytes)
        end
      end
    end
  end

  context "just past the boundary: above U+10FFFF" do
    it "rejects F4 90 80 80 and the F5 and F7 leads as OutOfRange at offset 0" do
      {Bytes[0xF4, 0x90, 0x80, 0x80], Bytes[0xF5, 0x80, 0x80, 0x80], Bytes[0xF7, 0xBF, 0xBF, 0xBF]}.each do |bytes|
        code, length = Mica::Core::UTF8.decode(bytes)
        length.should eq(0)
        Mica::Core::UTF8.problem(code).should eq(UTF8Problem::OutOfRange)
        Mica::Core::UTF8.problem(code).describe.should eq("UTF-8 sequence above U+10FFFF")
        Mica::Core::UTF8.first_invalid_offset(bytes).should eq(0)
        {64_u16, 600_u16}.each do |prefix_bytes|
          Mica::Core::UTF8.first_invalid_offset(after_prefix(bytes, prefix_bytes)).should eq(prefix_bytes)
        end
      end
    end
  end

  context "just past the boundary: the F8 lead after the last 4-byte lead F7" do
    it "rejects F8 88 80 80 as InvalidLeadByte at offset 0" do
      bytes = Bytes[0xF8, 0x88, 0x80, 0x80]
      code, length = Mica::Core::UTF8.decode(bytes)
      length.should eq(0)
      Mica::Core::UTF8.problem(code).should eq(UTF8Problem::InvalidLeadByte)
      Mica::Core::UTF8.first_invalid_offset(bytes).should eq(0)
    end
  end
end
