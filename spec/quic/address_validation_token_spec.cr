require "./support"

private CLIENT_IP_ADDRESS = Bytes[192, 0, 2, 1]
private ISSUED_AT         = Time.utc(2026, 12, 6, 12, 0, 0)

private def retry_token(issued_at : Time = ISSUED_AT) : QUIC::AddressValidationToken
  QUIC::AddressValidationToken.for_retry(client_ip_address_bytes: CLIENT_IP_ADDRESS, issued_at: issued_at,
    original_destination_connection_id: Bytes[1, 2, 3, 4, 5, 6, 7, 8],
    retry_source_connection_id: Bytes[9, 9, 9, 9, 9, 9, 9, 9])
end

describe Mica::QUIC::AddressValidationToken do
  describe ".decode" do
    it_satisfies "QUIC-9000-8.1.3-token-encoding", "reads back what encode wrote, for both kinds and both address families" do
      list_of_tokens = [
        retry_token,
        QUIC::AddressValidationToken.for_new_token(client_ip_address_bytes: CLIENT_IP_ADDRESS, issued_at: ISSUED_AT),
        QUIC::AddressValidationToken.for_new_token(client_ip_address_bytes: Bytes.new(16, 0x20_u8), issued_at: ISSUED_AT),
      ]
      list_of_tokens.each do |token|
        QUIC::AddressValidationToken.decode(token.encode).should eq token
      end
      decoded = QUIC::AddressValidationToken.decode(retry_token.encode).should_not be_nil
      decoded.token_kind.retry?.should be_true
      decoded.original_destination_connection_id.should eq Bytes[1, 2, 3, 4, 5, 6, 7, 8]
      decoded.retry_source_connection_id.should eq Bytes[9, 9, 9, 9, 9, 9, 9, 9]
      decoded.issued_at.should eq ISSUED_AT
    end

    it_satisfies "QUIC-9000-8.1.3-token-encoding", "refuses every truncation, every trailing byte, and out-of-range fields" do
      encoded = retry_token.encode
      (0...encoded.size).each do |bytesize|
        QUIC::AddressValidationToken.decode(encoded[0, bytesize]).should be_nil
      end
      with_trailing_byte = Bytes.new(encoded.size + 1)
      with_trailing_byte.copy_from(encoded)
      QUIC::AddressValidationToken.decode(with_trailing_byte).should be_nil

      unknown_kind = encoded.dup
      unknown_kind[0] = 3_u8
      QUIC::AddressValidationToken.decode(unknown_kind).should be_nil
      five_byte_address = encoded.dup
      five_byte_address[1] = 5_u8
      QUIC::AddressValidationToken.decode(five_byte_address).should be_nil
      # The original Destination Connection ID length byte follows the
      # kind, address length, 4 address bytes and 8 time bytes.
      short_original = encoded.dup
      short_original[14] = 7_u8
      QUIC::AddressValidationToken.decode(short_original).should be_nil
      long_original = encoded.dup
      long_original[14] = 21_u8
      QUIC::AddressValidationToken.decode(long_original).should be_nil
      far_time = encoded.dup
      far_time[6, 8].copy_from(Bytes[0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff])
      QUIC::AddressValidationToken.decode(far_time).should be_nil
    end
  end

  describe "#valid_for_client_at?" do
    it_satisfies "QUIC-9000-8.1.3-token-lifetime", "accepts a Retry token for 10 seconds and a NEW_TOKEN token for 24 hours" do
      token = retry_token
      token.valid_for_client_at?(CLIENT_IP_ADDRESS, ISSUED_AT).should be_true
      token.valid_for_client_at?(CLIENT_IP_ADDRESS, ISSUED_AT + 10.seconds).should be_true
      token.valid_for_client_at?(CLIENT_IP_ADDRESS, ISSUED_AT + 10.seconds + 1.millisecond).should be_false
      new_token = QUIC::AddressValidationToken.for_new_token(client_ip_address_bytes: CLIENT_IP_ADDRESS, issued_at: ISSUED_AT)
      new_token.valid_for_client_at?(CLIENT_IP_ADDRESS, ISSUED_AT + 24.hours).should be_true
      new_token.valid_for_client_at?(CLIENT_IP_ADDRESS, ISSUED_AT + 24.hours + 1.millisecond).should be_false
    end

    it_satisfies "QUIC-9000-8.1.3-token-lifetime", "refuses a token from another address or issued in the future" do
      token = retry_token
      token.valid_for_client_at?(Bytes[192, 0, 2, 2], ISSUED_AT).should be_false
      token.valid_for_client_at?(Bytes.new(16), ISSUED_AT).should be_false
      token.valid_for_client_at?(CLIENT_IP_ADDRESS, ISSUED_AT - 1.millisecond).should be_false
    end
  end

  it "refuses to build a token with an address or connection ID of the wrong length" do
    expect_raises(ArgumentError) do
      QUIC::AddressValidationToken.for_new_token(client_ip_address_bytes: Bytes[1, 2, 3], issued_at: ISSUED_AT)
    end
    expect_raises(ArgumentError) do
      QUIC::AddressValidationToken.for_retry(client_ip_address_bytes: CLIENT_IP_ADDRESS, issued_at: ISSUED_AT,
        original_destination_connection_id: Bytes[1, 2, 3], retry_source_connection_id: Bytes[1])
    end
    expect_raises(ArgumentError) do
      QUIC::AddressValidationToken.for_retry(client_ip_address_bytes: CLIENT_IP_ADDRESS, issued_at: ISSUED_AT,
        original_destination_connection_id: Bytes.new(8), retry_source_connection_id: Bytes.empty)
    end
  end
end
