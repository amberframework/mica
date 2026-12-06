# Release-build fuzz campaign over Mica::QUIC::ServerEndpoint#receive_datagram.
#
#   crystal-alpha build --release fuzz/quic_endpoint_campaign.cr -o bin/quic_endpoint_campaign
#   bin/quic_endpoint_campaign SEED CASES [SECONDS]
#
# Each case is one endpoint (with a random Retry policy and small limits)
# fed a run of random datagrams from QUICEndpointFuzz, from a few client
# addresses, with the monotonic and wall clocks moving forward (the wall
# clock sometimes by more than a token's lifetime). Nothing may raise, and
# after every datagram:
# - each connectionless datagram is a Version Negotiation answering a
#   datagram of at least 1,200 bytes, a Retry or INVALID_TOKEN close
#   answering an Initial of at least 1,200 bytes, or a stateless reset
#   smaller than its trigger and at least 21 bytes;
# - no more connections are routed, and no more datagrams queued, than the
#   limits allow, and each routed connection is found by its own ID.
# With SECONDS, cases run until that many seconds have passed (CASES is
# then the batch between clock checks).
#
# Prints one summary line; each failure prints a FAIL line with SEED:CASE.
# Exits 1 on any failure.
require "./quic_endpoint_fuzz"

alias QUIC = Mica::QUIC

usage = "usage: quic_endpoint_campaign SEED CASES [SECONDS]"
seed = (ARGV[0]? || abort(usage)).to_i64
cases_per_batch = (ARGV[1]? || abort(usage)).to_i
seconds_to_run = ARGV[2]?.try(&.to_f)
random = Random.new(seed)
started = Time.instant
failures = 0
case_count = 0
datagram_count = 0_i64
connections_started = 0_i64
count_by_answer = Hash(String, Int64).new(0_i64)

def check_answer(trigger : Bytes, answer : Bytes) : {String, String?}
  return {"empty", "an empty answer"} if answer.empty?
  if answer[0].bit(7) == 0
    kind = "stateless_reset"
    return {kind, "reset #{answer.size} bytes for a #{trigger.size}-byte trigger"} unless 21 <= answer.size < trigger.size
    return {kind, "reset first byte #{answer[0]}"} unless answer[0] & 0xc0_u8 == 0x40_u8
    return {kind, nil}
  end
  header = QUIC::PacketHeader.parse(answer, short_header_connection_id_bytesize: 8).header
  if header.packet_type.version_negotiation?
    return {"version_negotiation", "Version Negotiation for #{trigger.size} bytes"} if trigger.size < 1_200
    unless header.list_of_supported_versions.first? == QUIC::VERSION_1
      return {"version_negotiation", "Version Negotiation without version 1"}
    end
    return {"version_negotiation", nil}
  end
  kind = header.packet_type.retry? ? "retry" : "initial_close"
  return {kind, "#{kind} for #{trigger.size} bytes"} if trigger.size < 1_200
  return {kind, "#{kind} of #{answer.size} bytes"} if kind == "initial_close" && answer.size != 1_200
  return {kind, "unexpected #{header.packet_type}"} unless header.packet_type.retry? || header.packet_type.initial?
  {kind, nil}
rescue error : QUIC::MalformedPacketError
  {"unreadable", "an answer that does not parse: #{error.message}"}
end

loop do
  cases_per_batch.times do
    case_index = case_count
    case_count += 1
    limits = QUIC::EndpointLimits.custom(max_connections: random.rand(1..12), max_queued_endpoint_datagrams: random.rand(1..8),
      max_endpoint_datagrams_per_send_call: random.rand(1..4))
    retry_policy = case random.rand(3)
                   when 0 then QUIC::RetryPolicy.always
                   when 1 then QUIC::RetryPolicy.never
                   else        QUIC::RetryPolicy.decided_by { |peer_address, _| peer_address.port.odd? }
                   end
    secrets = QUICEndpointFuzz::EndpointSecrets.new
    provider = QUICEndpointFuzz::InitialKeysProvider.new
    endpoint = QUIC::ServerEndpoint.new(endpoint_secrets: secrets, initial_keys_provider: provider, limits: limits,
      retry_policy: retry_policy, random: Random.new(random.rand(Int64::MAX))) do |request|
      request.start_server_connection(limits: QUIC::ConnectionLimits::PUBLIC_SERVER, initial_keys_provider: provider) do
        QUICEndpointFuzz::HandshakeDriver.new
      end
    end
    list_of_retries = [] of {Bytes, Bytes}
    now = Time::Span.zero
    wall_clock_time = Time.utc(2026, 12, 6) + random.rand(0..1_000_000).seconds
    begin
      random.rand(1..60).times do
        datagram = QUICEndpointFuzz.random_datagram(random, endpoint, secrets, list_of_retries, wall_clock_time)
        peer_address = QUICEndpointFuzz::LIST_OF_ADDRESSES.sample(random)
        datagram_count += 1
        connections_before = endpoint.connection_count
        endpoint.receive_datagram(datagram, peer_address, now, wall_clock_time)
        connections_started += endpoint.connection_count - connections_before
        list_of_answers = [] of {Bytes, QUIC::PeerAddress}
        endpoint.each_datagram_to_send(now) { |answer, answer_address| list_of_answers << {answer.dup, answer_address} }
        raise "#{list_of_answers.size} answers to one datagram" if list_of_answers.size > 1
        list_of_answers.each do |answer, answer_address|
          raise "answer to #{answer_address}, not #{peer_address}" unless answer_address == peer_address
          kind, problem = check_answer(datagram, answer)
          count_by_answer[kind] += 1
          raise problem if problem
        end
        QUICEndpointFuzz.record_retries(list_of_answers, list_of_retries)
        raise "#{endpoint.connection_count} connections past #{limits.max_connections}" if endpoint.connection_count > limits.max_connections
        endpoint.each_connection do |connection|
          raise "a routed connection is not found by its own ID" unless endpoint.connection_for(connection.local_connection_id).same?(connection)
          connection.each_datagram_to_send(now) { }
        end
        now += random.rand(0..3_000).milliseconds
        wall_clock_time += random.rand(10) == 0 ? random.rand(5..30).seconds : random.rand(0..2_000).milliseconds
        if random.rand(8) == 0
          endpoint.each_connection { |connection| connection.handle_deadline(now + 1.minute) }
          endpoint.forget_closed_connections
        end
      end
    rescue error
      failures += 1
      puts "FAIL #{seed}:#{case_index} #{error.class}: #{error.message}" if failures <= 50
    end
  end
  break unless seconds_to_run && (Time.instant - started).total_seconds < seconds_to_run
end

elapsed = Time.instant - started
answers = count_by_answer.to_a.sort_by!(&.[0]).map { |kind, count| "#{kind}=#{count}" }.join(" ")
puts "quic_endpoint_campaign seed=#{seed} cases=#{case_count} datagrams=#{datagram_count} " \
     "connections_started=#{connections_started} #{answers} failures=#{failures} seconds=#{elapsed.total_seconds.round(1)}"
exit(failures == 0 ? 0 : 1)
