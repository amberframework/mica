module Mica::QUIC
  # Something that happened on a `ServerConnection`, returned in order by
  # `ServerConnection#take_list_of_events`. Branch on the type with `is_a?`.
  abstract struct Event
  end

  # The TLS handshake completed and was confirmed (on a server both happen
  # when the client's Finished is verified, RFC 9001 section 4.1.2).
  # `alpn_protocol` is the protocol the handshake chose.
  struct HandshakeCompleted < Event
    getter alpn_protocol : String?

    def initialize(@alpn_protocol : String?)
    end
  end

  # The connection ended. `error_code` is a transport error code
  # (`transport_error_code`) unless `application_error?`. `closed_by_peer?`
  # is true when the peer sent CONNECTION_CLOSE, false when this end closed
  # it: for an error it found (it sent CONNECTION_CLOSE), or silently for an
  # idle or handshake timeout (code NO_ERROR, the timeout as the reason).
  struct ConnectionClosed < Event
    getter error_code : UInt64
    getter reason_phrase : String
    getter? closed_by_peer : Bool
    getter? application_error : Bool

    def initialize(@error_code : UInt64, @reason_phrase : String, *, @closed_by_peer : Bool,
                   @application_error : Bool = false)
    end

    # Returns the transport error code, nil for an application error.
    def transport_error_code : TransportErrorCode?
      TransportErrorCode.new(@error_code) unless @application_error
    end
  end
end
