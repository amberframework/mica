# Times the two steps every HTTP/2 exchange repeats in the core: the
# `HTTP2::OutboundBin` round trip and receiving a DATA frame. Median ns per
# call of ROUNDS rounds, and the `Mutex` takes per call.
#
# Usage: crystal-alpha build --release bench/http2/outbound_bin_and_data_bench.cr -o bin/outbound_bin_and_data_bench
#        bin/outbound_bin_and_data_bench [ROUNDS]
# Add -Dcount_lock_takes to count lock takes (the counter slows every lock,
# so read the times from a build without it), and
# -Dpreview_mt -Dexecution_context for the shape with several threads.
#
# Shapes:
# - bin_round_trip: one buffer taken and given back.
# - bin_round_trip_4_threads: the same from 4 threads at once, wall time
#   per call of one thread.
# - response: one request read, answered with headers and a 13-byte body,
#   and the bytes taken with the block form of `data_to_send`: the core's
#   share of a small response (two buffers taken and given back).
# - data_lone: 64-byte DATA frames on the only open stream (the Amber game
#   relay), `receive_data` with a block.
# - data_many_same: the same with 64 open streams, all on the last opened.
# - data_many_alternating: 64 open streams, frames alternate between two.
require "../../src/mica/http2"
require "wait_group"

{% if flag?(:count_lock_takes) %}
  class Sync::Mutex
    @@count_of_takes = Atomic(Int64).new(0)

    def self.count_of_takes : Int64
      @@count_of_takes.get
    end

    def lock : Nil
      @@count_of_takes.add(1)
      previous_def
    end
  end
{% end %}

module OutboundBinAndDataBench
  alias H2 = Mica::HTTP2

  BIN_CALLS_PER_ROUND = 2_000_000
  # Under the 10,000 streams PUBLIC_SERVER serves before it says GOAWAY.
  RESPONSE_CALLS_PER_ROUND = 8_000
  # DATA frames come in batches that fit the default window; the windows
  # are refilled between batches, outside the timing.
  DATA_FRAMES_PER_BATCH = 500
  DATA_BATCHES          = 400
  PAYLOAD_BYTES         =  64
  THREADS               =   4

  REQUEST = [Mica::HPACK::Header.new(":method", "GET"), Mica::HPACK::Header.new(":scheme", "https"),
             Mica::HPACK::Header.new(":path", "/socket"), Mica::HPACK::Header.new(":authority", "example.com")]
  RESPONSE = [Mica::HPACK::Header.new(":status", "200"), Mica::HPACK::Header.new("content-length", "13")]
  BODY     = "Hello, World!".to_slice

  def self.count_of_lock_takes : Int64?
    {% if flag?(:count_lock_takes) %}
      Sync::Mutex.count_of_takes
    {% end %}
  end

  # A server connection with *stream_count* open streams (ids 1, 3, ...).
  def self.server_with_open_streams(stream_count : Int32) : H2::Connection
    connection = H2::Connection.new(H2::Role::Server, H2::ConnectionLimits::PUBLIC_SERVER)
    encoder = Mica::HPACK::Encoder.new
    io = IO::Memory.new
    io.write(H2::PREFACE)
    H2::SettingsFrame.new.write(io, max_frame_size: H2::DEFAULT_MAX_FRAME_SIZE)
    stream_count.times do |index|
      H2::HeadersFrame.new((1 + index * 2).to_u32, encoder.encode(REQUEST), end_stream: false)
        .write(io, max_frame_size: H2::DEFAULT_MAX_FRAME_SIZE)
    end
    connection.receive_data(io.to_slice)
    connection.data_to_send { }
    connection
  end

  # Runs *rounds* rounds after one warm-up round; the block runs one round
  # and returns the time it took.
  def self.report(shape : String, rounds : Int32, calls_per_round : Int32, & : -> Time::Span) : Nil
    yield
    takes_before = count_of_lock_takes
    times = Array(Float64).new(rounds)
    rounds.times { times << yield.total_nanoseconds / calls_per_round }
    takes_after = count_of_lock_takes
    takes_per_call = "not counted"
    if takes_before && takes_after
      takes_per_call = ((takes_after - takes_before) / (calls_per_round.to_i64 * rounds)).round(3).to_s
    end
    times.sort!
    median = (times[(rounds - 1) // 2] + times[rounds // 2]) / 2
    printf("%s\t%.2f\t%s\t%d\t%d\n", shape, median, takes_per_call, rounds, calls_per_round)
  end

  def self.round_trip_the_bin(calls : Int32) : Time::Span
    bin = H2::OutboundBin::INSTANCE
    started = Time.instant
    calls.times { bin.give_back(bin.take) }
    Time.instant - started
  end

  def self.serve_responses(connection : H2::Connection, list_of_requests : Array(Bytes), first_stream_id : Int32) : Time::Span
    bytes_sent = 0_i64
    started = Time.instant
    list_of_requests.each_with_index do |request, index|
      stream_id = first_stream_id + index * 2
      connection.receive_data(request) { }
      connection.send_headers(stream_id, RESPONSE)
      connection.send_data(stream_id, BODY, end_stream: true)
      connection.data_to_send { |bytes| bytes_sent += bytes.size }
    end
    took = Time.instant - started
    raise "No response came out" if bytes_sent < list_of_requests.size * BODY.size
    took
  end

  # Each round is a connection of its own, so its send window is refilled.
  def self.measure_responses(rounds : Int32) : Nil
    encoder = Mica::HPACK::Encoder.new
    list_of_requests = Array(Bytes).new(RESPONSE_CALLS_PER_ROUND) do |index|
      io = IO::Memory.new
      H2::HeadersFrame.new((1 + index * 2).to_u32, encoder.encode(REQUEST), end_stream: true)
        .write(io, max_frame_size: H2::DEFAULT_MAX_FRAME_SIZE)
      io.to_slice
    end
    report("response", rounds, RESPONSE_CALLS_PER_ROUND) do
      connection = server_with_open_streams(0)
      window = IO::Memory.new
      H2::WindowUpdateFrame.new(0_u32, (H2::MAX_WINDOW_SIZE - H2::DEFAULT_WINDOW_SIZE).to_u32)
        .write(window, max_frame_size: H2::DEFAULT_MAX_FRAME_SIZE)
      connection.receive_data(window.to_slice) { }
      serve_responses(connection, list_of_requests, 1)
    end
  end

  # Receives DATA frames on *first_id* and *second_id* in turn.
  def self.measure_data(shape : String, rounds : Int32, stream_count : Int32, first_id : Int32, second_id : Int32) : Nil
    connection = server_with_open_streams(stream_count)
    first, second = {first_id, second_id}.map do |stream_id|
      io = IO::Memory.new
      H2::DataFrame.new(stream_id.to_u32, Bytes.new(PAYLOAD_BYTES)).write(io, max_frame_size: H2::DEFAULT_MAX_FRAME_SIZE)
      io.to_slice
    end
    report(shape, rounds, DATA_FRAMES_PER_BATCH * DATA_BATCHES) do
      took = Time::Span.zero
      DATA_BATCHES.times do
        bytes_received = 0
        started = Time.instant
        (DATA_FRAMES_PER_BATCH // 2).times do
          connection.receive_data(first) { |event| bytes_received += event.data.size if event.is_a?(H2::DataReceived) }
          connection.receive_data(second) { |event| bytes_received += event.data.size if event.is_a?(H2::DataReceived) }
        end
        took += Time.instant - started
        raise "Only #{bytes_received} bytes arrived" unless bytes_received == DATA_FRAMES_PER_BATCH * PAYLOAD_BYTES
        {first_id, second_id}.each { |stream_id| connection.acknowledge_received_data(stream_id, bytes_received // 2) }
        connection.data_to_send { }
      end
      took
    end
  end

  def self.run(rounds : Int32) : Nil
    puts "shape\tmedian_ns_per_call\tlock_takes_per_call\trounds\tcalls_per_round"
    report("bin_round_trip", rounds, BIN_CALLS_PER_ROUND) { round_trip_the_bin(BIN_CALLS_PER_ROUND) }
    {% if flag?(:execution_context) %}
      context = Fiber::ExecutionContext::Parallel.new("bench", THREADS)
      report("bin_round_trip_#{THREADS}_threads", rounds, BIN_CALLS_PER_ROUND) do
        done = WaitGroup.new(THREADS)
        started = Time.instant
        THREADS.times do
          context.spawn do
            round_trip_the_bin(BIN_CALLS_PER_ROUND)
            done.done
          end
        end
        done.wait
        Time.instant - started
      end
    {% end %}
    measure_responses(rounds)
    measure_data("data_lone", rounds, 1, 1, 1)
    measure_data("data_many_same", rounds, 64, 127, 127)
    measure_data("data_many_alternating", rounds, 64, 1, 127)
  end
end

OutboundBinAndDataBench.run((ARGV[0]? || "15").to_i)
