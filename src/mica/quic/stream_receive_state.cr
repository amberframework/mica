module Mica::QUIC
  # The states of the receiving part of a stream (RFC 9000, section 3.2,
  # Figure 3). Data Read and Reset Read are terminal.
  enum StreamReceiveState
    # Receiving STREAM frames; the final size is not known yet.
    Receive
    # A STREAM frame with the FIN bit set the final size; bytes are missing.
    SizeKnown
    # Every byte up to the final size arrived.
    DataReceived
    # Every byte was delivered to the application.
    DataRead
    # RESET_STREAM arrived before every byte did.
    ResetReceived
    # The application was told of the reset.
    ResetRead

    # Returns true in Data Read and Reset Read.
    def terminal? : Bool
      data_read? || reset_read?
    end

    # Returns true in Recv and Size Known, the states in which data still
    # arrives and STOP_SENDING means something (section 3.5).
    def still_receiving? : Bool
      receive? || size_known?
    end
  end
end
