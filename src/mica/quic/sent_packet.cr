module Mica::QUIC
  # What a sent packet carried that must be sent again, in a new frame of a
  # new packet, if the packet is lost (RFC 9000, section 13.3). ACK,
  # PADDING and PING frames have no record: an ACK is never resent as it
  # was (the current acknowledgment state goes out instead), and PADDING
  # and PING carry nothing to repeat.
  #
  # Each retransmittable frame type has one small struct here; STREAM
  # ranges, MAX_DATA, MAX_STREAM_DATA, MAX_STREAMS, NEW_CONNECTION_ID and the
  # rest of H3-3's frames each add one, and `ServerConnection` gives each
  # one branch where it requeues lost frames and forgets acknowledged ones.
  abstract struct SentFrame
  end

  # A range of the CRYPTO stream of the packet's own encryption level.
  struct SentCryptoRange < SentFrame
    getter offset : UInt64
    getter length : Int32

    def initialize(@offset : UInt64, @length : Int32)
    end
  end

  # A HANDSHAKE_DONE frame (RFC 9000, section 19.20): resent until one is
  # acknowledged.
  struct SentHandshakeDone < SentFrame
  end

  # One packet this end sent, as loss recovery tracks it (RFC 9002,
  # Appendix A.1.1): its packet number, when it was sent, its size, whether
  # it is ack-eliciting and in flight, and the frames it would need to send
  # again. A value: loss recovery never changes one after it is built, and
  # finds records by packet number, never by identity.
  struct SentPacket
    getter packet_number : UInt64
    getter time_sent : Time::Span
    # The bytes of the whole packet (header, payload and AEAD tag), which
    # count toward bytes in flight when the packet is in flight.
    getter sent_bytes : Int32
    getter? ack_eliciting : Bool
    # True when the packet counts toward bytes in flight: it is
    # ack-eliciting or carries PADDING (RFC 9002, section 2).
    getter? in_flight : Bool
    getter list_of_sent_frames : Array(SentFrame)

    def initialize(@packet_number : UInt64, @time_sent : Time::Span, @sent_bytes : Int32, *, @ack_eliciting : Bool,
                   @in_flight : Bool, @list_of_sent_frames : Array(SentFrame) = [] of SentFrame)
    end

    # Returns true when a packet counts toward bytes in flight (RFC 9002,
    # section 2): it carries an ack-eliciting frame or a PADDING frame of
    # any length, the datagram padding to 1,200 bytes and the few bytes
    # added for the header protection sample alike.
    def self.counts_toward_bytes_in_flight?(*, has_ack_eliciting_frames : Bool, has_padding_frames : Bool) : Bool
      has_ack_eliciting_frames || has_padding_frames
    end

    # Returns true when dropping this record under the sent-packet record
    # bound loses nothing loss recovery needs: the packet is neither
    # ack-eliciting nor in flight, so it is never declared lost, never arms
    # a timer and holds no bytes in flight.
    def forgettable? : Bool
      !@ack_eliciting && !@in_flight
    end
  end
end
