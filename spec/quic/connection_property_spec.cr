require "./support"
require "../../fuzz/quic_connection_fuzz"

describe "Mica::QUIC::ServerConnection streams under random traffic" do
  it_satisfies({"QUIC-MICA-stream-fuzz-invariants", "QUIC-9000-2.2-ordered-delivery"},
    "keeps every fuzz invariant over 300 random 1-RTT cases") do
    random = Random.new(20_261_206)
    list_of_failures = [] of String
    300.times do |index|
      case_seed = random.next_u
      outcome = QUICConnectionFuzz::FuzzCase.new(Random.new(case_seed)).run(Random.new(case_seed).rand(1..120))
      if failure = outcome.failure
        list_of_failures << "case #{index} (seed #{case_seed}): #{failure}"
      end
    end
    list_of_failures.should eq [] of String
  end
end
