require "./support"

private alias Header = Mica::HPACK::Header

# A field whose name is "x" then *byte*.
private def name_with(byte : UInt8) : String
  String.new(Bytes['x'.ord.to_u8, byte])
end

# A value of "a", *byte*, "b".
private def value_with(byte : UInt8) : String
  String.new(Bytes['a'.ord.to_u8, byte, 'b'.ord.to_u8])
end

private def checked(name : String, value : String) : Header
  Header.new(name, value).with_syntax_checked
end

describe Mica::HPACK::Header do
  describe "#syntax_violation (RFC 9113 8.2.1)" do
    context "at the boundary: the first and last byte of each allowed name range" do
      it_satisfies "H2-9113-8.2.1-names", "breaks no rule for name bytes 0x21, 0x40, 0x5b and 0x7e, or a leading colon" do
        {0x21_u8, 0x40_u8, 0x5b_u8, 0x7e_u8}.each do |byte|
          Header.new(name_with(byte), "v").syntax_violation.should be_nil
        end
        Header.new(":status", "200").syntax_violation.should be_nil
      end
    end

    context "just past the boundary: the byte next to each allowed name range" do
      it_satisfies "H2-9113-8.2.1-names", "names the byte for 0x20, 0x41, 0x5a, 0x7f, 0xff and an inner colon" do
        {0x20_u8 => "0x20", 0x41_u8 => "0x41", 0x5a_u8 => "0x5a", 0x7f_u8 => "0x7f", 0xff_u8 => "0xff", 0x3a_u8 => "0x3a"}.each do |byte, hex|
          name = name_with(byte)
          Header.new(name, "v").syntax_violation.should eq "Field name #{name.inspect} holds byte #{hex}"
        end
        Header.new("", "v").syntax_violation.should eq "Empty field name"
      end
    end

    context "at the boundary: a value with a trailing byte that is not whitespace" do
      it_satisfies "H2-9113-8.2.1-values", "breaks no rule for an inner HTAB or a value ending in 0x21" do
        Header.new("x", value_with(0x09)).syntax_violation.should be_nil
        Header.new("x", "a!").syntax_violation.should be_nil
      end
    end

    context "just past the boundary: a trailing HTAB" do
      it_satisfies "H2-9113-8.2.1-values", "reports a value that ends in HTAB" do
        Header.new("x", "a\t").syntax_violation.should eq "Field x value starts or ends with whitespace"
      end
    end
  end

  describe "#fits_http1_field_syntax? (RFC 9110 5.5, 5.6.2)" do
    context "at the boundary: token name bytes and HTAB, SP, 0x21-0x7e and 0x80-0xff value bytes" do
      it_satisfies "HPACK-API-http1-field-syntax", "is true for the edges of the token and field-value byte sets" do
        {0x21_u8, 0x23_u8, 0x27_u8, 0x2a_u8, 0x2b_u8, 0x2d_u8, 0x2e_u8, 0x30_u8, 0x39_u8, 0x5e_u8, 0x60_u8, 0x7a_u8, 0x7c_u8, 0x7e_u8}.each do |byte|
          checked(name_with(byte), "v").fits_http1_field_syntax?.should be_true
        end
        checked(":status", "200").fits_http1_field_syntax?.should be_true
        {0x09_u8, 0x20_u8, 0x21_u8, 0x7e_u8, 0x80_u8, 0xff_u8}.each do |byte|
          checked("x", value_with(byte)).fits_http1_field_syntax?.should be_true
        end
      end
    end

    context "just past the boundary: well-formed HTTP/2 bytes outside those sets" do
      it_satisfies "HPACK-API-http1-field-syntax", "is false for a well-formed field holding a non-token name byte or a control value byte" do
        {0x22_u8, 0x28_u8, 0x29_u8, 0x2c_u8, 0x2f_u8, 0x3b_u8, 0x40_u8, 0x5b_u8, 0x5d_u8, 0x7b_u8, 0x7d_u8}.each do |byte|
          field = checked(name_with(byte), "v")
          field.known_well_formed?.should be_true
          field.fits_http1_field_syntax?.should be_false
        end
        {0x01_u8, 0x08_u8, 0x0b_u8, 0x1f_u8, 0x7f_u8}.each do |byte|
          field = checked("x", value_with(byte))
          field.known_well_formed?.should be_true
          field.fits_http1_field_syntax?.should be_false
        end
        # A malformed field is never marked.
        checked("x", "a\t").fits_http1_field_syntax?.should be_false
        checked("x", "a\t").known_well_formed?.should be_false
      end
    end
  end
end
