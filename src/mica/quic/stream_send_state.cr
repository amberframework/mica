module Mica::QUIC
  # The states of the sending part of a stream (RFC 9000, section 3.1,
  # Figure 2). Data Recvd and Reset Recvd are terminal.
  enum StreamSendState
    # Created, nothing sent yet.
    Ready
    # Sending STREAM or STREAM_DATA_BLOCKED frames.
    Send
    # Every byte and the FIN were sent once; lost data is still resent.
    DataSent
    # RESET_STREAM was sent; it is resent until acknowledged.
    ResetSent
    # The peer acknowledged every byte and the FIN.
    DataReceived
    # The peer acknowledged the RESET_STREAM.
    ResetReceived

    # Returns true in Data Recvd and Reset Recvd.
    def terminal? : Bool
      data_received? || reset_received?
    end

    # Returns true while the application may still queue data and
    # STREAM frames go out: Ready, Send and Data Sent.
    def sends_stream_frames? : Bool
      ready? || send? || data_sent?
    end
  end
end
