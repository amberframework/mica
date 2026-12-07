# Times `HTTP2::Connection#take_data_frame_header_for_direct_send` the way a
# server sends WebSocket messages over HTTP/2: one DATA frame header per
# message, 64-byte payloads, both send windows raised to their maximum.
# Median ns per call of ROUNDS rounds of CALLS_PER_ROUND calls, and the
# bytes allocated over every timed call.
#
# Usage: crystal-alpha build --release bench/http2/direct_send_bench.cr -o bin/direct_send_bench
#        bin/direct_send_bench [ROUNDS]
#
# Shapes:
# - lone: one open stream, every call on it (the Amber game relay).
# - many_same: 64 open streams, every call on the last one opened.
# - many_alternating: 64 open streams, calls alternate between two of them.
require "../../src/mica/http2"

module DirectSendBench
  alias H2 = Mica::HTTP2

  CALLS_PER_ROUND = 2_000_000
  PAYLOAD_BYTES   =        64

  # A server connection with *stream_count* open streams (ids 1, 3, ...),
  # each with its response headers sent and both windows at 2^31-1.
  def self.server_with_open_streams(stream_count : Int32) : H2::Connection
    connection = H2::Connection.new(H2::Role::Server, H2::ConnectionLimits::PUBLIC_SERVER)
    encoder = Mica::HPACK::Encoder.new
    request = [Mica::HPACK::Header.new(":method", "GET"), Mica::HPACK::Header.new(":scheme", "https"),
               Mica::HPACK::Header.new(":path", "/socket"), Mica::HPACK::Header.new(":authority", "example.com")]
    raise_by = (H2::MAX_WINDOW_SIZE - H2::DEFAULT_WINDOW_SIZE).to_u32
    io = IO::Memory.new
    io.write(H2::PREFACE)
    H2::SettingsFrame.new.write(io, max_frame_size: H2::DEFAULT_MAX_FRAME_SIZE)
    H2::WindowUpdateFrame.new(0_u32, raise_by).write(io, max_frame_size: H2::DEFAULT_MAX_FRAME_SIZE)
    stream_count.times do |index|
      stream_id = (1 + index * 2).to_u32
      H2::HeadersFrame.new(stream_id, encoder.encode(request), end_stream: false).write(io, max_frame_size: H2::DEFAULT_MAX_FRAME_SIZE)
      H2::WindowUpdateFrame.new(stream_id, raise_by).write(io, max_frame_size: H2::DEFAULT_MAX_FRAME_SIZE)
    end
    connection.receive_data(io.to_slice)
    response = [Mica::HPACK::Header.new(":status", "200")]
    stream_count.times { |index| connection.send_headers(1 + index * 2, response) }
    connection.data_to_send { }
    connection
  end

  # Returns the median ns per call and the bytes allocated over the timed
  # rounds, calling `take_data_frame_header_for_direct_send` on the stream
  # id the block gives for each call index.
  def self.measure(connection : H2::Connection, rounds : Int32, & : Int32 -> Int32) : {Float64, UInt64}
    header = Bytes.new(H2::FRAME_HEADER_SIZE)
    taken = 0_i64
    # One warm-up round.
    CALLS_PER_ROUND.times { |call| taken += 1 if connection.take_data_frame_header_for_direct_send(yield(call), PAYLOAD_BYTES, header) }
    allocated_before = GC.stats.total_bytes
    times = Array(Float64).new(rounds)
    rounds.times do
      started = Time.instant
      CALLS_PER_ROUND.times { |call| taken += 1 if connection.take_data_frame_header_for_direct_send(yield(call), PAYLOAD_BYTES, header) }
      times << (Time.instant - started).total_nanoseconds / CALLS_PER_ROUND
    end
    allocated = GC.stats.total_bytes - allocated_before
    expected = CALLS_PER_ROUND.to_i64 * (rounds + 1)
    raise "Only #{taken} of #{expected} calls took a header" unless taken == expected
    times.sort!
    {(times[(rounds - 1) // 2] + times[rounds // 2]) / 2, allocated}
  end

  def self.run(rounds : Int32) : Nil
    puts "shape\tmedian_ns_per_call\tbytes_allocated\trounds\tcalls_per_round"
    lone = server_with_open_streams(1)
    report("lone", rounds, measure(lone, rounds) { 1 })
    many = server_with_open_streams(64)
    report("many_same", rounds, measure(many, rounds) { 127 })
    alternating = server_with_open_streams(64)
    report("many_alternating", rounds, measure(alternating, rounds) { |call| call.even? ? 1 : 127 })
  end

  def self.report(shape : String, rounds : Int32, result : {Float64, UInt64}) : Nil
    median, allocated = result
    printf("%s\t%.2f\t%d\t%d\t%d\n", shape, median, allocated, rounds, CALLS_PER_ROUND)
  end
end

DirectSendBench.run((ARGV[0]? || "15").to_i)
