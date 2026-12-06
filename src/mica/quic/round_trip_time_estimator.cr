module Mica::QUIC
  # Estimates the round-trip time of a connection from its acknowledgments
  # (RFC 9002, section 5). It keeps the four values the RFC names:
  # latest_rtt (`latest_round_trip_time`), smoothed_rtt
  # (`smoothed_round_trip_time`), rttvar (`round_trip_time_variation`) and
  # min_rtt (`minimum_round_trip_time`).
  #
  # ```
  # estimator = Mica::QUIC::RoundTripTimeEstimator.new
  # estimator.smoothed_round_trip_time # => 333.milliseconds, before any sample
  # estimator.record_sample(40.milliseconds, ack_delay: 0.seconds, now: 1.second,
  #   has_the_handshake_been_confirmed: false, max_ack_delay: 25.milliseconds)
  # estimator.smoothed_round_trip_time # => 40.milliseconds
  # ```
  class RoundTripTimeEstimator
    # The RTT assumed before any is measured (RFC 9002, section 6.2.2).
    INITIAL_ROUND_TRIP_TIME = 333.milliseconds

    # The system timer granularity, kGranularity (RFC 9002, section 6.1.2):
    # the shortest loss delay and the smallest variance term of a PTO.
    TIMER_GRANULARITY = 1.millisecond

    # latest_rtt: the most recent sample, zero before the first.
    getter latest_round_trip_time : Time::Span = Time::Span.zero
    # smoothed_rtt: the exponentially weighted average (section 5.3).
    getter smoothed_round_trip_time : Time::Span = INITIAL_ROUND_TRIP_TIME
    # rttvar: the mean deviation of the samples (section 5.3).
    getter round_trip_time_variation : Time::Span = INITIAL_ROUND_TRIP_TIME / 2
    # min_rtt: the smallest sample seen, never adjusted for ack delay
    # (section 5.2); zero before the first sample.
    getter minimum_round_trip_time : Time::Span = Time::Span.zero
    # When the first sample was taken, nil before it (the pseudocode's
    # first_rtt_sample, Appendix A.3).
    getter first_sample_taken_at : Time::Span?

    # Returns true once a sample has been taken.
    def has_a_sample? : Bool
      !@first_sample_taken_at.nil?
    end

    # Takes one sample (RFC 9002, sections 5.1 to 5.3, and UpdateRtt in
    # Appendix A.7). *latest_round_trip_time* is the time from sending the
    # largest newly acknowledged packet to receiving its acknowledgment;
    # *ack_delay* is the delay the peer reported, already decoded. The
    # first sample sets every value; after it, *ack_delay* is capped by
    # the peer's *max_ack_delay* once the handshake is confirmed, and taken
    # off the sample only when that leaves it at or above min_rtt.
    def record_sample(latest_round_trip_time : Time::Span, *, ack_delay : Time::Span, now : Time::Span,
                      has_the_handshake_been_confirmed : Bool, max_ack_delay : Time::Span) : Nil
      @latest_round_trip_time = latest_round_trip_time
      unless @first_sample_taken_at
        @first_sample_taken_at = now
        @minimum_round_trip_time = latest_round_trip_time
        @smoothed_round_trip_time = latest_round_trip_time
        @round_trip_time_variation = latest_round_trip_time / 2
        return
      end
      @minimum_round_trip_time = {@minimum_round_trip_time, latest_round_trip_time}.min
      effective_ack_delay = has_the_handshake_been_confirmed ? {ack_delay, max_ack_delay}.min : ack_delay
      adjusted_round_trip_time = latest_round_trip_time
      if latest_round_trip_time >= @minimum_round_trip_time + effective_ack_delay
        adjusted_round_trip_time = latest_round_trip_time - effective_ack_delay
      end
      deviation = (@smoothed_round_trip_time - adjusted_round_trip_time).abs
      @round_trip_time_variation = (@round_trip_time_variation * 3 + deviation) / 4
      @smoothed_round_trip_time = (@smoothed_round_trip_time * 7 + adjusted_round_trip_time) / 8
    end

    # Returns the base probe timeout before backoff: smoothed_rtt +
    # max(4 * rttvar, kGranularity) (RFC 9002, section 6.2.1). The caller
    # adds max_ack_delay for the Application Data space.
    def probe_timeout_base : Time::Span
      @smoothed_round_trip_time + {@round_trip_time_variation * 4, TIMER_GRANULARITY}.max
    end

    # Returns how long a packet waits, after a later one was acknowledged,
    # before it is declared lost: 9/8 * max(smoothed_rtt, latest_rtt), at
    # least kGranularity (RFC 9002, section 6.1.2).
    def loss_delay : Time::Span
      longer_round_trip_time = {@smoothed_round_trip_time, @latest_round_trip_time}.max
      {longer_round_trip_time * 9 / 8, TIMER_GRANULARITY}.max
    end
  end
end
