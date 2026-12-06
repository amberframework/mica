module Mica::QUIC
  # The transport error codes of RFC 9000, section 20.1, carried by
  # CONNECTION_CLOSE frames of type 0x1c and by every `TransportError`.
  #
  # CRYPTO_ERROR is a range (0x0100 to 0x01ff): the low byte is the TLS
  # alert that ended the handshake (RFC 9001, section 4.8). `CryptoError` is
  # its base; build one code with `TransportErrorCode.crypto_error(alert)`.
  # Codes this enum does not name keep their raw value.
  enum TransportErrorCode : UInt64
    NoError                 =   0x00
    InternalError           =   0x01
    ConnectionRefused       =   0x02
    FlowControlError        =   0x03
    StreamLimitError        =   0x04
    StreamStateError        =   0x05
    FinalSizeError          =   0x06
    FrameEncodingError      =   0x07
    TransportParameterError =   0x08
    ConnectionIdLimitError  =   0x09
    ProtocolViolation       =   0x0a
    InvalidToken            =   0x0b
    ApplicationError        =   0x0c
    CryptoBufferExceeded    =   0x0d
    KeyUpdateError          =   0x0e
    AeadLimitReached        =   0x0f
    NoViablePath            =   0x10
    CryptoError             = 0x0100

    # Returns the CRYPTO_ERROR code for the TLS alert *alert* (0x0100 plus
    # the alert).
    def self.crypto_error(alert : UInt8) : self
      new(0x0100_u64 + alert)
    end

    # Returns true for a code in the CRYPTO_ERROR range.
    def in_the_crypto_error_range? : Bool
      0x0100_u64 <= value <= 0x01ff_u64
    end

    # Returns the TLS alert of a CRYPTO_ERROR code, nil for any other code.
    def tls_alert : UInt8?
      (value - 0x0100_u64).to_u8 if in_the_crypto_error_range?
    end
  end
end
