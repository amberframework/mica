module Mica::QUIC
  # Raised when bytes from the peer break RFC 9000 in a way that ends the
  # connection. `error_code` is the code the RFC assigns, and `frame_type`
  # is the type of the frame that broke the rule (0 when no single frame
  # did), as a CONNECTION_CLOSE frame carries them (RFC 9000, section
  # 19.19). `ServerConnection` turns it into CONNECTION_CLOSE.
  class TransportError < Mica::Error
    getter error_code : TransportErrorCode
    getter frame_type : UInt64
    # The message without the code, suitable for a reason phrase.
    getter detail : String

    def initialize(@detail : String, @error_code : TransportErrorCode, @frame_type : UInt64 = 0_u64)
      super("#{@detail} (#{@error_code})")
    end
  end

  # Raised when one packet in a datagram cannot be read: a header that is
  # cut short, a connection ID over 20 bytes, a Length field past the end
  # of the datagram, a cleared fixed bit. A packet like this is discarded,
  # never fatal (RFC 9000, sections 12.2 and 17.2).
  class MalformedPacketError < Mica::Error
  end

  # Raised by a `HandshakeDriver` when the TLS handshake fails. `alert` is
  # the TLS alert, and `transport_error_code` the code the connection
  # closes with: CRYPTO_ERROR, 0x0100 plus the alert (RFC 9001, section
  # 4.8), unless the driver names another, such as PROTOCOL_VIOLATION
  # (0x0a) for the failures RFC 9001 sections 4.1.3 and 8.4 assign it.
  class HandshakeFailure < Mica::Error
    getter alert : UInt8
    getter transport_error_code : UInt64

    def initialize(@alert : UInt8, message : String = "TLS handshake failed with alert #{alert}", *,
                   transport_error_code : UInt64? = nil)
      super(message)
      @transport_error_code = transport_error_code || TransportErrorCode.crypto_error(alert).value
    end
  end
end
