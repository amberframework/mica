require "./support"

describe Mica::QUIC::VariableLengthInteger do
  it_satisfies "QUIC-9000-16-varint", "decodes the RFC 9000 Appendix A.1 examples and encodes them back" do
    {
      "c2197c5eff14e88c" => 151_288_809_941_952_652_u64,
      "9d7f3e7d"         => 494_878_333_u64,
      "7bbd"             => 15_293_u64,
      "25"               => 37_u64,
    }.each do |hex, value|
      QUIC::VariableLengthInteger.decode(QUICSpec.hex(hex)).should eq({value, hex.size // 2})
      QUIC::VariableLengthInteger.encode(value).should eq QUICSpec.hex(hex)
    end
    # The two-byte encoding of 37 decodes to the same value.
    QUIC::VariableLengthInteger.decode(Bytes[0x40, 0x25]).should eq({37_u64, 2})
  end

  it_satisfies "QUIC-9000-16-varint", "uses each length up to 2^62 - 1 and refuses larger values" do
    {0_u64 => 1, 63_u64 => 1, 64_u64 => 2, 16_383_u64 => 2, 16_384_u64 => 4, 1_073_741_823_u64 => 4,
     1_073_741_824_u64 => 8, QUIC::MAXIMUM_VARIABLE_LENGTH_INTEGER => 8}.each do |value, bytesize|
      QUIC::VariableLengthInteger.bytesize_of(value).should eq bytesize
      QUIC::VariableLengthInteger.decode(QUIC::VariableLengthInteger.encode(value)).should eq({value, bytesize})
    end
    expect_raises(ArgumentError) { QUIC::VariableLengthInteger.encode(QUIC::MAXIMUM_VARIABLE_LENGTH_INTEGER + 1) }
    io = IO::Memory.new
    QUIC::VariableLengthInteger.write(io, 5_u64, 4)
    io.to_slice.should eq Bytes[0x80, 0, 0, 5]
  end

  it_satisfies "QUIC-9000-16-varint", "raises FRAME_ENCODING_ERROR for a cut-short integer" do
    [Bytes.empty, Bytes[0x40], Bytes[0x80, 0, 0], Bytes[0xc0, 0, 0, 0, 0, 0, 0]].each do |bytes|
      error = expect_raises(QUIC::TransportError) { QUIC::VariableLengthInteger.decode(bytes) }
      error.error_code.should eq QUIC::TransportErrorCode::FrameEncodingError
    end
  end
end
