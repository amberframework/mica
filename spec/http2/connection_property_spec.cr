require "./connection_support"
require "../../fuzz/http2_connection_fuzz"

private alias F = HTTP2ConnectionFuzz

# Property checks with fixed seeds; fuzz/http2_connection_campaign.cr runs
# the same properties over millions of sequences.
describe "Mica::HTTP2::Connection properties" do
  it_satisfies "H2-CORE-PROPERTY", "never raises on random valid and invalid sequences, and chunked feeding equals whole feeding" do
    random = Random.new(9113_3)
    terminated = 0
    1_500.times do |index|
      bytes = F.random_sequence(random, random.rand(1..30), mutate: index.odd?)
      whole = F.outcome(bytes)
      terminated += 1 if whole.any?(&.includes?("ConnectionTerminated"))
      F.outcome(bytes, [1]).should eq whole if index % 10 == 0
      F.outcome(bytes, Array.new(4) { random.rand(1..50) }).should eq whole
      F.outcome(bytes, [9, 4_096]).should eq whole
    end
    # Both endings are exercised.
    terminated.should be > 100
    terminated.should be < 1_500
  end

  it_satisfies "H2-CORE-PROPERTY", "keeps every window within bounds and never reopens a closed stream while an application answers" do
    random = Random.new(5_1)
    2_000.times do |index|
      bytes = F.random_sequence(random, random.rand(1..40), mutate: index % 4 == 0)
      F.check_invariants(bytes, random).should be_nil
    end
  end
end
