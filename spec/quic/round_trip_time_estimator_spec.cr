require "./support"

private def sample(estimator : QUIC::RoundTripTimeEstimator, latest : Time::Span, ack_delay : Time::Span = 0.seconds,
                   has_the_handshake_been_confirmed : Bool = true, max_ack_delay : Time::Span = 25.milliseconds) : Nil
  estimator.record_sample(latest, ack_delay: ack_delay, now: 1.second, has_the_handshake_been_confirmed: has_the_handshake_been_confirmed,
    max_ack_delay: max_ack_delay)
end

describe Mica::QUIC::RoundTripTimeEstimator do
  it_satisfies "QUIC-9002-5-first-sample", "starts from a 333 ms RTT and takes the first sample whole, ack delay ignored" do
    estimator = QUIC::RoundTripTimeEstimator.new
    estimator.has_a_sample?.should be_false
    estimator.smoothed_round_trip_time.should eq 333.milliseconds
    estimator.round_trip_time_variation.should eq 166_500.microseconds
    # RFC 9002, section 6.2.1: PTO = 333 + 4 * 166.5 ms before a sample.
    estimator.probe_timeout_base.should eq 999.milliseconds
    sample(estimator, 100.milliseconds, ack_delay: 40.milliseconds)
    estimator.has_a_sample?.should be_true
    estimator.first_sample_taken_at.should eq 1.second
    estimator.latest_round_trip_time.should eq 100.milliseconds
    estimator.minimum_round_trip_time.should eq 100.milliseconds
    estimator.smoothed_round_trip_time.should eq 100.milliseconds
    estimator.round_trip_time_variation.should eq 50.milliseconds
  end

  it_satisfies "QUIC-9002-5.3-smoothing", "weights later samples 1/8 into smoothed_rtt and 1/4 into rttvar" do
    estimator = QUIC::RoundTripTimeEstimator.new
    sample(estimator, 100.milliseconds)
    sample(estimator, 180.milliseconds)
    # rttvar = 3/4 * 50 + 1/4 * |100 - 180| = 57.5; smoothed = 7/8 * 100 + 1/8 * 180 = 110.
    estimator.round_trip_time_variation.should eq 57_500.microseconds
    estimator.smoothed_round_trip_time.should eq 110.milliseconds
    estimator.minimum_round_trip_time.should eq 100.milliseconds
    sample(estimator, 60.milliseconds)
    estimator.minimum_round_trip_time.should eq 60.milliseconds
  end

  it_satisfies "QUIC-9002-5.3-ack-delay", "takes off ack_delay only when plausible, capped by max_ack_delay once confirmed, never from min_rtt" do
    capped = QUIC::RoundTripTimeEstimator.new
    sample(capped, 100.milliseconds)
    # Confirmed: a 60 ms delay is capped at max_ack_delay 25 ms, so the
    # adjusted sample is 175 ms.
    sample(capped, 200.milliseconds, ack_delay: 60.milliseconds)
    capped.smoothed_round_trip_time.should eq (100.milliseconds * 7 + 175.milliseconds) / 8
    capped.minimum_round_trip_time.should eq 100.milliseconds

    uncapped = QUIC::RoundTripTimeEstimator.new
    sample(uncapped, 100.milliseconds, has_the_handshake_been_confirmed: false)
    # Not confirmed: the whole 60 ms comes off, leaving 140 ms.
    sample(uncapped, 200.milliseconds, ack_delay: 60.milliseconds, has_the_handshake_been_confirmed: false)
    uncapped.smoothed_round_trip_time.should eq (100.milliseconds * 7 + 140.milliseconds) / 8

    implausible = QUIC::RoundTripTimeEstimator.new
    sample(implausible, 100.milliseconds)
    # 110 ms - 20 ms would fall under min_rtt (100 ms): the delay is ignored.
    sample(implausible, 110.milliseconds, ack_delay: 20.milliseconds)
    implausible.smoothed_round_trip_time.should eq (100.milliseconds * 7 + 110.milliseconds) / 8
    implausible.minimum_round_trip_time.should eq 100.milliseconds
  end

  it_satisfies "QUIC-9002-5.3-ack-delay", "takes off an ack delay that leaves the sample exactly at min_rtt" do
    estimator = QUIC::RoundTripTimeEstimator.new
    sample(estimator, 100.milliseconds)
    # 120 ms less a 20 ms delay is 100 ms, equal to min_rtt: RFC 9002
    # section 5.3 subtracts it (latest_rtt >= min_rtt + ack_delay), so the
    # adjusted sample is 100 ms and smoothed_rtt stays 100 ms.
    sample(estimator, 120.milliseconds, ack_delay: 20.milliseconds)
    estimator.smoothed_round_trip_time.should eq 100.milliseconds
  end

  it_satisfies "QUIC-9002-6.1.2-time-threshold", "sets the loss delay to 9/8 of the larger RTT, at least 1 ms" do
    estimator = QUIC::RoundTripTimeEstimator.new
    sample(estimator, 80.milliseconds)
    sample(estimator, 160.milliseconds)
    # smoothed = 90 ms, latest = 160 ms: 9/8 * 160 = 180 ms.
    estimator.loss_delay.should eq 180.milliseconds
    tiny = QUIC::RoundTripTimeEstimator.new
    sample(tiny, 100.microseconds)
    tiny.loss_delay.should eq 1.millisecond
  end
end
