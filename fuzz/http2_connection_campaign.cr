# Release-build fuzz campaign over Mica::HTTP2::Connection, the sans-IO
# connection core.
#
#   crystal-alpha build --release fuzz/http2_connection_campaign.cr -o bin/http2_connection_campaign
#   bin/http2_connection_campaign SEED COUNT
#
# Each of COUNT cases is one frame sequence from HTTP2ConnectionFuzz (a
# quarter of them with random bytes overwritten). Every sequence is fed at
# once and in random chunks, and the events and output must match; every
# sequence is fed again to a connection whose application answers
# requests, acknowledges bodies and resets streams, and the windows must
# stay within bounds and closed streams closed. Only the application's own
# ConnectionStateError may be raised.
#
# Prints one summary line; each failure prints a FAIL line with SEED:INDEX.
# Exits 1 on any failure.
require "./http2_connection_fuzz"

usage = "usage: http2_connection_campaign SEED COUNT"
seed = (ARGV[0]? || abort(usage)).to_i64
count = (ARGV[1]? || abort(usage)).to_i
random = Random.new(seed)
failures = 0
terminated = 0
started = Time.instant

count.times do |index|
  bytes = HTTP2ConnectionFuzz.random_sequence(random, random.rand(1..40), mutate: index % 4 == 0)
  begin
    whole = HTTP2ConnectionFuzz.outcome(bytes)
    terminated += 1 if whole.any?(&.includes?("ConnectionTerminated"))
    chunks = index % 10 == 0 ? [1] : Array.new(4) { random.rand(1..64) }
    if HTTP2ConnectionFuzz.outcome(bytes, chunks) != whole
      failures += 1
      puts "FAIL #{seed}:#{index} chunked outcome differs bytes=#{bytes.hexstring}" if failures <= 50
    end
    if broken = HTTP2ConnectionFuzz.check_invariants(bytes, random)
      failures += 1
      puts "FAIL #{seed}:#{index} #{broken} bytes=#{bytes.hexstring}" if failures <= 50
    end
  rescue error
    failures += 1
    puts "FAIL #{seed}:#{index} raised #{error.class}: #{error.message} bytes=#{bytes.hexstring}" if failures <= 50
  end
end

elapsed = Time.instant - started
puts "http2_connection_campaign seed=#{seed} cases=#{count} terminated=#{terminated} failures=#{failures} " \
     "seconds=#{elapsed.total_seconds.round(1)}"
exit(failures == 0 ? 0 : 1)
