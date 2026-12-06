module Mica::QUIC
  # One stream of a connection (RFC 9000, section 2): its ID, and the
  # sending and receiving parts its type gives this end. A bidirectional
  # stream has both; a unidirectional one only the part for its direction
  # (the server sends on its own unidirectional streams and receives on
  # the client's).
  #
  # :nodoc:
  class Stream
    getter stream_id : UInt64
    getter sending_part : StreamSendingPart?
    getter receiving_part : StreamReceivingPart?

    def initialize(@stream_id : UInt64, @sending_part : StreamSendingPart?, @receiving_part : StreamReceivingPart?)
    end

    def stream_type : StreamType
      StreamType.of(@stream_id)
    end

    # Returns true when every part the stream has is in a terminal state
    # (section 3.3): the connection then forgets the stream.
    def closed? : Bool
      sending_part = @sending_part
      receiving_part = @receiving_part
      is_the_sending_part_done = sending_part.nil? || sending_part.state.terminal?
      is_the_receiving_part_done = receiving_part.nil? || receiving_part.state.terminal?
      is_the_sending_part_done && is_the_receiving_part_done
    end
  end
end
