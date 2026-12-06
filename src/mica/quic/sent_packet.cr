module Mica::QUIC
  # What a sent packet carried that must be sent again, in a new frame of a
  # new packet, if the packet is lost (RFC 9000, section 13.3). ACK,
  # PADDING and PING frames have no record: an ACK is never resent as it
  # was (the current acknowledgment state goes out instead), and PADDING
  # and PING carry nothing to repeat. CONNECTION_CLOSE has none either
  # (section 10.2 says when it is sent again).
  #
  # Each retransmittable frame type has one small struct here, built by
  # `SentFrame.for`, and `ServerConnection` gives each one branch where it
  # requeues lost frames and one where it forgets acknowledged ones.
  # NEW_CONNECTION_ID and RETIRE_CONNECTION_ID (connection IDs, the next
  # piece of card H3-3) add their records the same way: a struct here, a
  # line in `SentFrame.for`, and a branch in each of those two methods.
  abstract struct SentFrame
    # Returns the record for a frame this end sends, nil for a frame that
    # is never resent.
    def self.for(frame : Frame) : SentFrame?
      if frame.is_a?(CryptoFrame)
        SentCryptoRange.new(frame.offset, frame.crypto_data.size)
      elsif frame.is_a?(HandshakeDoneFrame)
        SentHandshakeDone.new
      elsif frame.is_a?(StreamFrame)
        SentStreamRange.new(frame.stream_id, frame.offset, frame.stream_data.size, carried_the_fin: frame.ends_the_stream?)
      elsif frame.is_a?(ResetStreamFrame)
        SentResetStream.new(frame.stream_id)
      elsif frame.is_a?(StopSendingFrame)
        SentStopSending.new(frame.stream_id)
      elsif frame.is_a?(MaxDataFrame)
        SentMaxData.new(frame.maximum_data)
      elsif frame.is_a?(MaxStreamDataFrame)
        SentMaxStreamData.new(frame.stream_id, frame.maximum_stream_data)
      elsif frame.is_a?(MaxStreamsFrame)
        SentMaxStreams.new(frame.for_bidirectional_streams?, frame.maximum_streams)
      elsif frame.is_a?(DataBlockedFrame)
        SentDataBlocked.new(frame.maximum_data)
      elsif frame.is_a?(StreamDataBlockedFrame)
        SentStreamDataBlocked.new(frame.stream_id, frame.maximum_stream_data)
      elsif frame.is_a?(StreamsBlockedFrame)
        SentStreamsBlocked.new(frame.for_bidirectional_streams?, frame.maximum_streams)
      elsif frame.is_a?(NewTokenFrame)
        SentNewToken.new(frame.token)
      end
    end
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

  # A range of a stream (RFC 9000, section 19.8), and whether its frame
  # carried the FIN. A lost range is sent again unless the stream was
  # reset; an acknowledged one may complete the stream.
  struct SentStreamRange < SentFrame
    getter stream_id : UInt64
    getter offset : UInt64
    getter length : Int32
    getter? carried_the_fin : Bool

    def initialize(@stream_id : UInt64, @offset : UInt64, @length : Int32, *, @carried_the_fin : Bool)
    end
  end

  # A RESET_STREAM (section 19.4): sent again, unchanged, until it is
  # acknowledged.
  struct SentResetStream < SentFrame
    getter stream_id : UInt64

    def initialize(@stream_id : UInt64)
    end
  end

  # A STOP_SENDING (section 19.5): sent again while the stream still
  # receives data.
  struct SentStopSending < SentFrame
    getter stream_id : UInt64

    def initialize(@stream_id : UInt64)
    end
  end

  # A MAX_DATA (section 19.9): when lost, the current limit goes out if
  # this was the latest.
  struct SentMaxData < SentFrame
    getter maximum_data : UInt64

    def initialize(@maximum_data : UInt64)
    end
  end

  # A MAX_STREAM_DATA (section 19.10), resent like MAX_DATA while the
  # stream is in Recv.
  struct SentMaxStreamData < SentFrame
    getter stream_id : UInt64
    getter maximum_stream_data : UInt64

    def initialize(@stream_id : UInt64, @maximum_stream_data : UInt64)
    end
  end

  # A MAX_STREAMS (section 19.11), resent like MAX_DATA.
  struct SentMaxStreams < SentFrame
    getter? for_bidirectional_streams : Bool
    getter maximum_streams : UInt64

    def initialize(@for_bidirectional_streams : Bool, @maximum_streams : UInt64)
    end
  end

  # A DATA_BLOCKED (section 19.12): sent again only while still blocked at
  # the same limit.
  struct SentDataBlocked < SentFrame
    getter maximum_data : UInt64

    def initialize(@maximum_data : UInt64)
    end
  end

  # A STREAM_DATA_BLOCKED (section 19.13), resent like DATA_BLOCKED.
  struct SentStreamDataBlocked < SentFrame
    getter stream_id : UInt64
    getter maximum_stream_data : UInt64

    def initialize(@stream_id : UInt64, @maximum_stream_data : UInt64)
    end
  end

  # A STREAMS_BLOCKED (section 19.14), resent like DATA_BLOCKED.
  struct SentStreamsBlocked < SentFrame
    getter? for_bidirectional_streams : Bool
    getter maximum_streams : UInt64

    def initialize(@for_bidirectional_streams : Bool, @maximum_streams : UInt64)
    end
  end

  # A NEW_TOKEN (section 19.7): the same token goes out again when lost.
  struct SentNewToken < SentFrame
    getter token : Bytes

    def initialize(@token : Bytes)
    end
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
