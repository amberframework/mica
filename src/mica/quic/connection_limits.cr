module Mica::QUIC
  # The transport parameters a `ServerConnection` advertises and the bounds
  # it holds the peer to. A connection takes them as a required argument
  # (there is no default): use a preset (`PUBLIC_SERVER`, `INTERNAL_SERVER`,
  # `CLIENT`) or `ConnectionLimits.custom`.
  #
  # ```
  # limits = Mica::QUIC::ConnectionLimits.custom(max_idle_timeout: 10.seconds)
  # limits.max_crypto_buffer_bytes # => 16_384 (from PUBLIC_SERVER)
  # ```
  struct ConnectionLimits
    # CRYPTO bytes held per encryption level ahead of the next byte the
    # handshake needs. A CRYPTO frame that ends past it closes the
    # connection with CRYPTO_BUFFER_EXCEEDED (RFC 9000, section 7.5); at
    # least 4,096.
    getter max_crypto_buffer_bytes : Int32
    # The max_idle_timeout transport parameter. The connection closes
    # silently after this long without activity (or the peer's shorter
    # timeout, section 10.1).
    getter max_idle_timeout : Time::Span
    # How long the handshake may take from the client's first Initial; past
    # it the connection closes silently.
    getter handshake_timeout : Time::Span
    # Acknowledged ranges kept per packet number space; the oldest are
    # forgotten past it (they will not be acknowledged again).
    getter max_ack_ranges : Int32
    # 1-RTT packets held while the handshake has not completed (RFC 9001,
    # section 5.7); more are dropped.
    getter max_buffered_early_one_rtt_packets : Int32
    # The initial_max_data transport parameter.
    getter initial_max_data : UInt64
    # The initial_max_stream_data_bidi_local, _bidi_remote and _uni
    # transport parameters.
    getter initial_max_stream_data : UInt64
    # The initial_max_streams_bidi transport parameter.
    getter initial_max_streams_bidi : UInt64
    # The initial_max_streams_uni transport parameter.
    getter initial_max_streams_uni : UInt64
    # The max_datagram_frame_size transport parameter (RFC 9221); 0 turns
    # DATAGRAM frames off (the parameter is not sent, and a DATAGRAM frame
    # from the peer is a PROTOCOL_VIOLATION).
    getter max_datagram_frame_size : Int32
    # The active_connection_id_limit transport parameter: connection IDs
    # from the peer held at once, at least 2.
    getter active_connection_id_limit : Int32
    # The max_udp_payload_size transport parameter, at least 1,200.
    getter max_udp_payload_size : Int32
    # Sent-packet records kept per packet number space for loss recovery
    # (RFC 9002, Appendix A.1), at least 4. Past it the oldest records of
    # packets that are neither ack-eliciting nor in flight are forgotten,
    # and while no record can be, the connection sends no new ack-eliciting
    # packet in that space until acknowledgments or losses clear some
    # (probe packets on a PTO still go).
    getter max_sent_packet_records : Int32
    # Holes per stream between the bytes delivered in order and the bytes
    # held out of order (RFC 9000, section 21.7 asks for a bound on the
    # reassembly structure; the bytes themselves are bounded by the stream
    # window, `initial_max_stream_data`). A STREAM frame that would open one
    # hole more closes the connection with INTERNAL_ERROR. At least 1.
    getter max_stream_reassembly_gaps : Int32

    # The sent-packet records per packet number space when the caller
    # names none.
    DEFAULT_MAX_SENT_PACKET_RECORDS = 1_024

    # The reassembly holes per stream when the caller names none.
    DEFAULT_MAX_STREAM_REASSEMBLY_GAPS = 64

    def initialize(*, @max_crypto_buffer_bytes : Int32, @max_idle_timeout : Time::Span, @handshake_timeout : Time::Span,
                   @max_ack_ranges : Int32, @max_buffered_early_one_rtt_packets : Int32, @initial_max_data : UInt64,
                   @initial_max_stream_data : UInt64, @initial_max_streams_bidi : UInt64,
                   @initial_max_streams_uni : UInt64, @max_datagram_frame_size : Int32,
                   @active_connection_id_limit : Int32, @max_udp_payload_size : Int32,
                   @max_sent_packet_records : Int32 = DEFAULT_MAX_SENT_PACKET_RECORDS,
                   @max_stream_reassembly_gaps : Int32 = DEFAULT_MAX_STREAM_REASSEMBLY_GAPS)
      raise ArgumentError.new("max_crypto_buffer_bytes must be at least 4096") if @max_crypto_buffer_bytes < 4_096
      raise ArgumentError.new("max_idle_timeout must not be negative") if @max_idle_timeout.negative?
      raise ArgumentError.new("handshake_timeout must be positive") unless @handshake_timeout.positive?
      raise ArgumentError.new("max_ack_ranges must be positive") if @max_ack_ranges < 1
      raise ArgumentError.new("max_buffered_early_one_rtt_packets must not be negative") if @max_buffered_early_one_rtt_packets < 0
      if @initial_max_streams_bidi > MAXIMUM_STREAM_COUNT || @initial_max_streams_uni > MAXIMUM_STREAM_COUNT
        raise ArgumentError.new("a stream count must be at most 2^60")
      end
      raise ArgumentError.new("max_datagram_frame_size must not be negative") if @max_datagram_frame_size < 0
      raise ArgumentError.new("active_connection_id_limit must be at least 2") if @active_connection_id_limit < 2
      if @max_udp_payload_size < MINIMUM_INITIAL_DATAGRAM_BYTESIZE
        raise ArgumentError.new("max_udp_payload_size must be at least #{MINIMUM_INITIAL_DATAGRAM_BYTESIZE}")
      end
      raise ArgumentError.new("max_sent_packet_records must be at least 4") if @max_sent_packet_records < 4
      raise ArgumentError.new("max_stream_reassembly_gaps must be positive") if @max_stream_reassembly_gaps < 1
    end

    # Returns limits that start from `PUBLIC_SERVER` and change only the
    # values given.
    def self.custom(*, max_crypto_buffer_bytes : Int32 = PUBLIC_SERVER.max_crypto_buffer_bytes,
                    max_idle_timeout : Time::Span = PUBLIC_SERVER.max_idle_timeout,
                    handshake_timeout : Time::Span = PUBLIC_SERVER.handshake_timeout,
                    max_ack_ranges : Int32 = PUBLIC_SERVER.max_ack_ranges,
                    max_buffered_early_one_rtt_packets : Int32 = PUBLIC_SERVER.max_buffered_early_one_rtt_packets,
                    initial_max_data : UInt64 = PUBLIC_SERVER.initial_max_data,
                    initial_max_stream_data : UInt64 = PUBLIC_SERVER.initial_max_stream_data,
                    initial_max_streams_bidi : UInt64 = PUBLIC_SERVER.initial_max_streams_bidi,
                    initial_max_streams_uni : UInt64 = PUBLIC_SERVER.initial_max_streams_uni,
                    max_datagram_frame_size : Int32 = PUBLIC_SERVER.max_datagram_frame_size,
                    active_connection_id_limit : Int32 = PUBLIC_SERVER.active_connection_id_limit,
                    max_udp_payload_size : Int32 = PUBLIC_SERVER.max_udp_payload_size,
                    max_sent_packet_records : Int32 = PUBLIC_SERVER.max_sent_packet_records,
                    max_stream_reassembly_gaps : Int32 = PUBLIC_SERVER.max_stream_reassembly_gaps) : self
      new(max_crypto_buffer_bytes: max_crypto_buffer_bytes, max_idle_timeout: max_idle_timeout,
        handshake_timeout: handshake_timeout, max_ack_ranges: max_ack_ranges,
        max_buffered_early_one_rtt_packets: max_buffered_early_one_rtt_packets, initial_max_data: initial_max_data,
        initial_max_stream_data: initial_max_stream_data, initial_max_streams_bidi: initial_max_streams_bidi,
        initial_max_streams_uni: initial_max_streams_uni, max_datagram_frame_size: max_datagram_frame_size,
        active_connection_id_limit: active_connection_id_limit, max_udp_payload_size: max_udp_payload_size,
        max_sent_packet_records: max_sent_packet_records, max_stream_reassembly_gaps: max_stream_reassembly_gaps)
    end

    # For a server that faces the internet: 16 KiB of CRYPTO reassembly per
    # level, a 30-second idle timeout, a 10-second handshake timeout, 32
    # acknowledged ranges per space, 4 early 1-RTT packets, a 1 MiB
    # connection window and 256 KiB stream windows, 100 streams of each
    # kind, DATAGRAM frames up to 1,200 bytes, 1,024 sent-packet records per
    # packet number space, 64 reassembly holes per stream.
    PUBLIC_SERVER = new(max_crypto_buffer_bytes: 16_384, max_idle_timeout: 30.seconds, handshake_timeout: 10.seconds,
      max_ack_ranges: 32, max_buffered_early_one_rtt_packets: 4, initial_max_data: 1_048_576_u64,
      initial_max_stream_data: 262_144_u64, initial_max_streams_bidi: 100_u64, initial_max_streams_uni: 100_u64,
      max_datagram_frame_size: 1_200, active_connection_id_limit: 4, max_udp_payload_size: 1_472,
      max_sent_packet_records: 1_024, max_stream_reassembly_gaps: 64)

    # For a server behind a proxy the operator runs: 64 KiB of CRYPTO
    # reassembly, a 2-minute idle timeout, 64 ranges, 16 early packets, a
    # 16 MiB connection window, 1 MiB stream windows, 1,000 streams of each
    # kind, DATAGRAM frames up to 65,535 bytes, 4,096 sent-packet records
    # per packet number space and 256 reassembly holes per stream.
    INTERNAL_SERVER = new(max_crypto_buffer_bytes: 65_536, max_idle_timeout: 2.minutes, handshake_timeout: 10.seconds,
      max_ack_ranges: 64, max_buffered_early_one_rtt_packets: 16, initial_max_data: 16_777_216_u64,
      initial_max_stream_data: 1_048_576_u64, initial_max_streams_bidi: 1_000_u64, initial_max_streams_uni: 1_000_u64,
      max_datagram_frame_size: 65_535, active_connection_id_limit: 8, max_udp_payload_size: 1_472,
      max_sent_packet_records: 4_096, max_stream_reassembly_gaps: 256)

    # For a client (`ClientConnection`, card H3-7b, and the load
    # generators): 16 KiB of CRYPTO reassembly, a 30-second idle timeout, a
    # 10-second handshake timeout, 64 ranges, 4 early packets, a 16 MiB
    # connection window and 1 MiB stream windows (downloads run at full
    # speed), 100 streams of each kind the server may open, DATAGRAM frames
    # up to 1,200 bytes, 2,048 sent-packet records per packet number space
    # and 128 reassembly holes per stream.
    CLIENT = new(max_crypto_buffer_bytes: 16_384, max_idle_timeout: 30.seconds, handshake_timeout: 10.seconds,
      max_ack_ranges: 64, max_buffered_early_one_rtt_packets: 4, initial_max_data: 16_777_216_u64,
      initial_max_stream_data: 1_048_576_u64, initial_max_streams_bidi: 100_u64, initial_max_streams_uni: 100_u64,
      max_datagram_frame_size: 1_200, active_connection_id_limit: 4, max_udp_payload_size: 1_472,
      max_sent_packet_records: 2_048, max_stream_reassembly_gaps: 128)
  end
end
