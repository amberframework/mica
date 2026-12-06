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

  # The client opened a stream (RFC 9000, section 2.1): its first frame
  # arrived, or a frame for a higher-numbered stream of the same type did
  # (section 3.2). One event per stream, lowest stream ID first.
  struct StreamOpened < Event
    getter stream_id : UInt64

    def initialize(@stream_id : UInt64)
    end
  end

  # Bytes of a stream, in order (RFC 9000, section 2.2): `stream_data`
  # starts at `offset` and follows the previous event's bytes without a
  # gap. `ends_the_stream?` is true on the last event of a stream the
  # client finished; its `stream_data` may be empty. The application calls
  # `ServerConnection#mark_stream_data_consumed` as it consumes them, which
  # returns flow-control credit to the client.
  struct StreamDataReceived < Event
    getter stream_id : UInt64
    getter offset : UInt64
    getter stream_data : Bytes
    getter? ends_the_stream : Bool

    def initialize(@stream_id : UInt64, @offset : UInt64, @stream_data : Bytes, *, @ends_the_stream : Bool)
    end
  end

  # The client reset its sending part of a stream with RESET_STREAM (RFC
  # 9000, section 19.4): no more bytes arrive on it, and bytes not yet
  # delivered are discarded.
  struct StreamReset < Event
    getter stream_id : UInt64
    getter application_protocol_error_code : UInt64
    getter final_size : UInt64

    def initialize(@stream_id : UInt64, @application_protocol_error_code : UInt64, @final_size : UInt64)
    end
  end

  # The client asked this end to stop sending on a stream with
  # STOP_SENDING (RFC 9000, section 19.5). The connection has already
  # answered with RESET_STREAM carrying the same error code (section 3.5);
  # data queued on the stream afterward is dropped.
  struct StopSendingReceived < Event
    getter stream_id : UInt64
    getter application_protocol_error_code : UInt64

    def initialize(@stream_id : UInt64, @application_protocol_error_code : UInt64)
    end
  end
end
