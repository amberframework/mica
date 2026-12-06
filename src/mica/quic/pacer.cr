module Mica::QUIC
  # Spreads in-flight packets over the round trip instead of sending a
  # window at once (RFC 9002, section 7.7): a leaky bucket that fills at
  # the congestion controller's pacing rate (about 1.25 *
  # congestion_window / smoothed_rtt) and holds at most a burst of
  # `burst_packet_count` full-size packets, never more than the initial
  # congestion window (section 7.7). Packets that carry only ACK frames
  # are not paced.
  #
  # ```
  # pacer = Mica::QUIC::Pacer.new(max_datagram_size: 1_200)
  # bytes_per_second = 150_000.0 # 1.25 * 12,000 bytes / 100 ms
  # now = Time::Span.zero
  # pacer.refill_bucket_until(now, bytes_per_second)
  # pacer.earliest_send_time(now, 1_200) # => 00:00:00, while the burst lasts
  # pacer.record_packet_sent(1_200, now, bytes_per_second)
  # ```
  class Pacer
    # N in rate = N * congestion_window / smoothed_rtt (section 7.7).
    RATE_MULTIPLIER = 1.25
    # The packets that may leave back to back after an idle period.
    DEFAULT_BURST_PACKET_COUNT = 10

    getter max_datagram_size : Int32
    getter burst_packet_count : Int32
    # The bytes that may be sent now without waiting, as of the last
    # update.
    getter available_bytes : Float64

    @updated_at : Time::Span? = nil
    @bytes_per_second = 0.0

    def initialize(*, @max_datagram_size : Int32 = MINIMUM_INITIAL_DATAGRAM_BYTESIZE,
                   @burst_packet_count : Int32 = DEFAULT_BURST_PACKET_COUNT)
      raise ArgumentError.new("burst_packet_count must be positive") if @burst_packet_count < 1
      @available_bytes = burst_bytesize.to_f64
    end

    # Returns the largest burst in bytes: `burst_packet_count` full-size
    # packets, at most the initial congestion window (RFC 9002, section 7.7).
    def burst_bytesize : Int32
      packet_burst_bytesize = @max_datagram_size.to_i64 * @burst_packet_count
      {packet_burst_bytesize, CongestionController.initial_window_for(@max_datagram_size)}.min.to_i32
    end

    # Adds the bytes the bucket gained between its last update and *now*,
    # up to one burst, and fills it at *bytes_per_second* from *now* on.
    # Call it before `earliest_send_time` with the current pacing rate.
    def refill_bucket_until(now : Time::Span, bytes_per_second : Float64) : Nil
      if updated_at = @updated_at
        elapsed_seconds = {(now - updated_at).total_seconds, 0.0}.max
        @available_bytes = {@available_bytes + elapsed_seconds * @bytes_per_second, burst_bytesize.to_f64}.min
      end
      @updated_at = now
      @bytes_per_second = bytes_per_second
    end

    # Returns when a packet of *packet_bytesize* may be sent, as of the
    # last refill at *now*: *now* when the bucket holds enough, otherwise
    # the time it will. Changes nothing.
    def earliest_send_time(now : Time::Span, packet_bytesize : Int32) : Time::Span
      time_when_bucket_holds(packet_bytesize) || now
    end

    # Takes *packet_bytesize* out of the bucket. A probe sent past the
    # pacer leaves the bucket below zero, and later packets wait for it.
    def record_packet_sent(packet_bytesize : Int32, now : Time::Span, bytes_per_second : Float64) : Nil
      refill_bucket_until(now, bytes_per_second)
      @available_bytes -= packet_bytesize
    end

    # Returns when the bucket will hold *packet_bytesize*, from the last
    # update; nil when it already does.
    def time_when_bucket_holds(packet_bytesize : Int32) : Time::Span?
      return nil if @available_bytes >= packet_bytesize
      updated_at = @updated_at
      return nil unless updated_at
      return nil unless @bytes_per_second > 0
      seconds_to_wait = (packet_bytesize - @available_bytes) / @bytes_per_second
      updated_at + Time::Span.new(nanoseconds: (seconds_to_wait * 1_000_000_000).ceil.to_i64)
    end
  end
end
