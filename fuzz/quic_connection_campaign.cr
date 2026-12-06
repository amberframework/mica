# Release-build fuzz campaign over Mica::QUIC::ServerConnection's streams
# and flow control, the 1-RTT path after the handshake.
#
#   crystal-alpha build --release fuzz/quic_connection_campaign.cr -o bin/quic_connection_campaign
#   bin/quic_connection_campaign SEED COUNT [SECONDS]
#
# Each of COUNT cases (or as many as SECONDS allows, when given) is one
# QUICConnectionFuzz::FuzzCase of 1 to 120 steps: random client packets with
# stream and flow-control frames, some with overwritten bytes, the server
# application's stream calls, clock steps and sends, with the invariants the
# fuzz file lists checked after every step.
#
# Prints one summary line (cases, connections the server closed by error
# code, failures); each failure prints a FAIL line with SEED:INDEX. Exits 1
# on any failure.
require "./quic_connection_fuzz"

usage = "usage: quic_connection_campaign SEED COUNT [SECONDS]"
seed = (ARGV[0]? || abort(usage)).to_i64
count = (ARGV[1]? || abort(usage)).to_i
seconds = ARGV[2]?.try(&.to_f64)
random = Random.new(seed)
failures = 0
cases = 0
application_errors = 0
delivered_bytes = 0_i64
closed_by_code = Hash(String, Int32).new(0)
started = Time.instant

count.times do |index|
  break if seconds && (Time.instant - started).total_seconds >= seconds
  case_seed = random.next_u
  outcome = QUICConnectionFuzz::FuzzCase.new(Random.new(case_seed)).run(Random.new(case_seed).rand(1..120))
  cases += 1
  application_errors += outcome.application_errors
  delivered_bytes += outcome.delivered_bytes
  if code = outcome.closing_error_code
    closed_by_code[Mica::QUIC::TransportErrorCode.new(code).to_s] += 1
  else
    closed_by_code["open"] += 1
  end
  if failure = outcome.failure
    failures += 1
    puts "FAIL #{seed}:#{index} case_seed=#{case_seed} #{failure}" if failures <= 50
  end
end

elapsed = Time.instant - started
closed_summary = closed_by_code.to_a.sort_by! { |(name, _)| name }.map { |(name, total)| "#{name}=#{total}" }.join(",")
puts "quic_connection_campaign seed=#{seed} cases=#{cases} delivered_bytes=#{delivered_bytes} " \
     "application_errors=#{application_errors} outcomes=#{closed_summary} failures=#{failures} " \
     "seconds=#{elapsed.total_seconds.round(1)}"
exit(failures == 0 ? 0 : 1)
