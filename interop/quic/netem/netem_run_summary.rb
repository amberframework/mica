# Summarizes an H3-2 netem run folder (written by run_in_container.sh).
#
#   /usr/bin/ruby netem_run_summary.rb RESULTS_FOLDER
#
# Writes runs.tsv (one line per handshake), summary.json and summary.md (cell,
# client, completed of N, median and max time) into RESULTS_FOLDER and prints
# the table. Plain Ruby, no gems, runs on the system Ruby of macOS.
require "json"

class NetemRunSummary
  CLIENT_COMPLETION_RULES = {
    "curl" => "curl's verbose log shows a TLSv1.3 connection and the HTTP/3 stream [0] opened; time is curl's time_appconnect",
    "quic_go" => "DialAddr returned a connection whose ConnectionState().TLS.HandshakeComplete is true; time is the DialAddr call"
  }.freeze

  def initialize(results_folder)
    @results_folder = results_folder
  end

  def perform
    list_of_runs = Dir.glob(File.join(@results_folder, "cells", "loss_*", "*", "run_*")).sort.map { |folder| read_run(folder) }
    write_runs_tsv(list_of_runs)
    list_of_rows = summary_rows(list_of_runs)
    File.write(File.join(@results_folder, "summary.json"), JSON.pretty_generate("rows" => list_of_rows, "runs" => list_of_runs))
    table = markdown_table(list_of_rows)
    File.write(File.join(@results_folder, "summary.md"), summary_markdown(table))
    puts table
  end

  private

  def read_run(folder)
    parts = folder.split(File::SEPARATOR)
    run = { "loss_percent" => parts[-3].sub("loss_", "").to_i, "client" => parts[-2], "run" => parts[-1].sub("run_", "").to_i }
    run.merge!(parts[-2] == "curl" ? read_curl(folder) : read_quic_go(folder))
    run.merge!(read_server_events(folder))
    run["client_exit_code"] = read_text(folder, "client_exit_code").to_s.strip
    run["qlog_files"] = Dir.glob(File.join(folder, "qlog", "*")).size
    run["folder"] = folder.sub(@results_folder + File::SEPARATOR, "")
    run
  end

  def read_curl(folder)
    verbose = read_text(folder, "curl_verbose.txt").to_s
    write_out = parse_json(read_text(folder, "curl_writeout.json"))
    tls13 = verbose.include?("SSL connection using TLSv1.3")
    stream_opened = !(verbose =~ /\[HTTP\/3\] \[0\] OPENED stream/).nil?
    appconnect_seconds = write_out && write_out["time_appconnect"].to_f
    {
      "completed" => tls13 && stream_opened,
      "tls13_established" => tls13,
      "http3_stream_opened" => stream_opened,
      "time_ms" => (tls13 && stream_opened && appconnect_seconds && appconnect_seconds > 0) ? (appconnect_seconds * 1000).round(1) : nil,
      "client_error" => write_out ? write_out["errormsg"].to_s : "no write-out"
    }
  end

  def read_quic_go(folder)
    result = parse_json(read_text(folder, "quic_go_result.json").to_s.lines.last)
    return { "completed" => false, "time_ms" => nil, "client_error" => "no result line" } unless result
    completed = result["handshake_complete"] == true
    {
      "completed" => completed,
      "time_ms" => completed ? result["handshake_ms"].to_f.round(1) : nil,
      "tls_version" => result["tls_version"],
      "closed_during_linger" => result["closed_during_linger"],
      "client_error" => result["error"].to_s
    }
  end

  def read_server_events(folder)
    list_of_events = read_text(folder, "server_events.jsonl").to_s.lines.map { |line| parse_json(line) }.compact
    first_received = list_of_events.find { |event| event["event"] == "datagram_received" }
    completed = list_of_events.find { |event| event["event"] == "handshake_completed" }
    server_ms = (first_received && completed) ? (completed["at_ms"].to_f - first_received["at_ms"].to_f).round(1) : nil
    {
      "server_handshake_completed" => !completed.nil?,
      "server_handshake_ms" => server_ms,
      "server_datagrams_received" => list_of_events.count { |event| event["event"] == "datagram_received" },
      "server_datagrams_sent" => list_of_events.count { |event| event["event"] == "datagram_sent" },
      "server_connections_opened" => list_of_events.count { |event| event["event"] == "connection_opened" }
    }
  end

  def summary_rows(list_of_runs)
    list_of_runs.group_by { |run| [run["loss_percent"], run["client"]] }.sort.map do |(loss_percent, client), runs|
      list_of_times = runs.select { |run| run["completed"] }.map { |run| run["time_ms"] }.compact.sort
      list_of_server_times = runs.map { |run| run["server_handshake_ms"] }.compact.sort
      {
        "loss_percent" => loss_percent, "client" => client, "runs" => runs.size,
        "completed" => runs.count { |run| run["completed"] },
        "server_logged_handshake_completed" => runs.count { |run| run["server_handshake_completed"] },
        "median_ms" => median(list_of_times), "max_ms" => list_of_times.last,
        "server_median_ms" => median(list_of_server_times), "server_max_ms" => list_of_server_times.last
      }
    end
  end

  def median(sorted_values)
    return nil if sorted_values.empty?
    middle = sorted_values.size / 2
    sorted_values.size.odd? ? sorted_values[middle] : ((sorted_values[middle - 1] + sorted_values[middle]) / 2.0).round(1)
  end

  def markdown_table(list_of_rows)
    lines = ["| loss per direction | client | completed | median ms | max ms | server logged handshake_completed | server median ms | server max ms |",
             "|---|---|---|---|---|---|---|---|"]
    list_of_rows.each do |row|
      lines << "| #{row["loss_percent"]}% | #{row["client"]} | #{row["completed"]} of #{row["runs"]} | #{format_ms(row["median_ms"])} | " \
               "#{format_ms(row["max_ms"])} | #{row["server_logged_handshake_completed"]} of #{row["runs"]} | " \
               "#{format_ms(row["server_median_ms"])} | #{format_ms(row["server_max_ms"])} |"
    end
    lines.join("\n") + "\n"
  end

  def summary_markdown(table)
    environment = read_text(@results_folder, "environment.txt").to_s
    host = read_text(@results_folder, "host.txt").to_s
    "# H3-2 handshake under netem loss\n\n#{table}\n" \
      "Client time: #{CLIENT_COMPLETION_RULES.map { |client, rule| "#{client}: #{rule}" }.join("; ")}.\n" \
      "Server time: from the first datagram the server received to its `handshake_completed` event.\n" \
      "Each run's files: `cells/loss_<P>/<client>/run_<NN>/` (server_events.jsonl, qlog/, client log).\n\n" \
      "## Host\n\n```\n#{host}```\n\n## Environment\n\n```\n#{environment}```\n"
  end

  def write_runs_tsv(list_of_runs)
    columns = %w[loss_percent client run completed time_ms server_handshake_completed server_handshake_ms
                 server_datagrams_received server_datagrams_sent server_connections_opened closed_during_linger client_exit_code qlog_files client_error folder]
    File.open(File.join(@results_folder, "runs.tsv"), "w") do |file|
      file.puts columns.join("\t")
      list_of_runs.each { |run| file.puts columns.map { |column| run[column].to_s.gsub(/\s+/, " ") }.join("\t") }
    end
  end

  def format_ms(value)
    value.nil? ? "-" : value.to_s
  end

  def read_text(folder, name)
    path = File.join(folder, name)
    File.exist?(path) ? File.read(path) : nil
  end

  def parse_json(text)
    return nil if text.nil? || text.strip.empty?
    JSON.parse(text)
  rescue JSON::ParserError
    nil
  end
end

NetemRunSummary.new(ARGV.fetch(0)).perform
