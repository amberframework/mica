module Mica::QUIC
  # The four types of stream a stream ID names (RFC 9000, section 2.1,
  # Table 1): the two least significant bits of the ID say who initiated
  # the stream (0x01 set for the server) and whether it is unidirectional
  # (0x02 set). The rest of the ID, `stream_id >> 2`, is the stream's index
  # among the streams of its type, which stream limits count.
  #
  # ```
  # Mica::QUIC::StreamType.of(4_u64)                                      # => ClientInitiatedBidirectional
  # Mica::QUIC::StreamType::ServerInitiatedUnidirectional.stream_id_at(2) # => 11
  # ```
  enum StreamType : UInt8
    ClientInitiatedBidirectional  = 0x00
    ServerInitiatedBidirectional  = 0x01
    ClientInitiatedUnidirectional = 0x02
    ServerInitiatedUnidirectional = 0x03

    # Returns the type of the stream *stream_id* names.
    def self.of(stream_id : UInt64) : self
      from_value((stream_id & 0x03_u64).to_u8)
    end

    # Returns the index of *stream_id* among the streams of its type.
    def self.index_of(stream_id : UInt64) : UInt64
      stream_id >> 2
    end

    # Returns the ID of the stream of this type at *index*.
    def stream_id_at(index : UInt64) : UInt64
      (index << 2) | value.to_u64
    end

    # Returns true for the two client-initiated types.
    def was_initiated_by_the_client? : Bool
      value & 0x01 == 0
    end

    # Returns true for the two bidirectional types.
    def can_carry_data_both_ways? : Bool
      value & 0x02 == 0
    end
  end
end
