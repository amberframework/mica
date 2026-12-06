#!/usr/bin/ruby
# frozen_string_literal: true

# Runs a line-by-line mutation sweep over Crystal sources and reports which
# mutants the specs fail to kill.
#
#   /usr/bin/ruby scripts/mutation_sweep.rb --base 15208de \
#     --file src/mica/quic/loss_detection.cr --changed-lines src/mica/quic/server_connection.cr \
#     --spec spec/quic --lanes 4 --output tmp/mutation_sweep/results.txt
#
# --file mutates every code line of a file; --changed-lines mutates only the
# lines `git diff BASE..HEAD` adds or changes in it. Both may repeat. Each
# mutant changes one line with one standard operator:
#
# - delete the statement on the line;
# - negate a condition (`if` and `unless` swap, `elsif X` becomes
#   `elsif !(X)`, for a line and for a trailing modifier);
# - swap a comparison (`<` and `<=`, `>` and `>=`, `<` and `>`, `<=` and
#   `>=`, `==` and `!=`);
# - swap `&&` and `||`;
# - add or subtract one from a numeric literal;
# - swap `min` and `max` (`min_by`, `min?` and `Math.min` too).
#
# The sweep runs on the committed HEAD, never the working tree: each lane is
# a `git archive` copy of HEAD with its own CRYSTAL_CACHE_DIR inside it, and
# lanes take mutants from one queue. A lane writes the mutant, runs
# `crystal-alpha spec` on the --spec paths under a deadline, and restores
# the file. A mutant is killed when an example fails or the run passes its
# deadline (a spec that spins), survives when every example passes, and is
# stillborn when it does not compile. Survivors need a spec or a written
# reason; stillborn mutants count for nothing. --only reruns chosen mutants
# (survivors, after new specs) by the numbers the full list gave them, as
# long as the mutated files have not changed since.
require "fileutils"
require "optparse"

module MutationSweep
  COMPARISON_SWAPS = {
    "<"  => ["<=", ">"],
    "<=" => ["<", ">="],
    ">"  => [">=", "<"],
    ">=" => [">", "<="],
    "==" => ["!="],
    "!=" => ["=="],
  }
  MIN_MAX_SWAPS = {"min" => "max", "max" => "min", "min_by" => "max_by", "max_by" => "min_by",
                   "min?" => "max?", "max?" => "min?", "min_of" => "max_of", "max_of" => "min_of"}
  BLOCK_KEYWORDS = /\A(if|unless|while|until|case|when|elsif|else|end|def|private|protected|abstract|rescue|ensure|begin|class|struct|module|record|alias|require|macro|annotation|enum|getter|property|include|extend|\})\b/
  CONTINUATION_ENDINGS = /(&&|\|\||,|\(|=|\+|-|\*|\\|\bdo|\{|\||\[|<<|\?|:)\s*\z/

  Mutant = Struct.new(:identifier, :path, :line_number, :operator, :original_line, :mutated_line)

  # Returns the parts of *line* outside string literals and comments, as
  # {start, end} character ranges, so literals in messages stay as they are.
  def self.code_ranges(line)
    list_of_ranges = []
    in_string = false
    start = 0
    index = 0
    while index < line.size
      character = line[index]
      if in_string
        if character == "\\"
          index += 1
        elsif character == "\""
          in_string = false
          start = index + 1
        end
      elsif character == "\""
        list_of_ranges << [start, index]
        in_string = true
      elsif character == "#"
        list_of_ranges << [start, index]
        return list_of_ranges
      end
      index += 1
    end
    list_of_ranges << [start, line.size] unless in_string
    list_of_ranges
  end

  def self.in_code?(line, position)
    code_ranges(line).any? { |(range_start, range_end)| position >= range_start && position < range_end }
  end

  # Yields {operator, mutated_line} for each mutation of one line.
  def self.each_mutation(line, previous_line)
    stripped = line.strip
    return if stripped.empty? || stripped.start_with?("#")
    code = code_ranges(line).map { |(range_start, range_end)| line[range_start...range_end] }.join
    # Statement deletion.
    balanced = code.count("(") == code.count(")") && code.count("[") == code.count("]") && code.count("{") == code.count("}")
    continues = previous_line && previous_line.sub(/#.*\z/, "").rstrip.match?(CONTINUATION_ENDINGS)
    if balanced && !continues && !stripped.match?(BLOCK_KEYWORDS) && !code.rstrip.match?(CONTINUATION_ENDINGS) &&
       !stripped.match?(/\A[A-Z_][A-Z0-9_]*\s*=/) && !stripped.match?(/\A@\w+\s*:/)
      yield "delete statement", ""
    end
    # Negated conditions.
    if (match = line.match(/\A(\s*)(if|unless)( .*)\z/m))
      yield "negate condition", "#{match[1]}#{match[2] == "if" ? "unless" : "if"}#{match[3]}"
    elsif (match = line.match(/\A(\s*)(while|until)( .*)\z/m))
      yield "negate condition", "#{match[1]}#{match[2] == "while" ? "until" : "while"}#{match[3]}"
    elsif (match = line.match(/\A(\s*)elsif (.*?)(\s*)\z/m))
      yield "negate condition", "#{match[1]}elsif !(#{match[2]})#{match[3]}"
    end
    line.to_enum(:scan, / (if|unless) /).each do
      position = Regexp.last_match.begin(1)
      keyword = Regexp.last_match[1]
      next unless in_code?(line, position) && position > line.index(/\S/)
      yield "negate modifier", line[0...position] + (keyword == "if" ? "unless" : "if") + line[(position + keyword.size)..]
    end
    # Comparisons, with spaces on both sides so `<<`, `=>` and `->` stay.
    line.to_enum(:scan, /(?<= )(<=|>=|==|!=|<|>)(?= )/).each do
      position = Regexp.last_match.begin(0)
      operator = Regexp.last_match[0]
      next unless in_code?(line, position)
      COMPARISON_SWAPS[operator].each do |replacement|
        yield "#{operator} to #{replacement}", line[0...position] + replacement + line[(position + operator.size)..]
      end
    end
    # Logical operators.
    line.to_enum(:scan, /&&|\|\|/).each do
      position = Regexp.last_match.begin(0)
      operator = Regexp.last_match[0]
      next unless in_code?(line, position)
      replacement = operator == "&&" ? "||" : "&&"
      yield "#{operator} to #{replacement}", line[0...position] + replacement + line[(position + 2)..]
    end
    # Numeric literals, off by one.
    line.to_enum(:scan, /(?<![\w.])(\d[\d_]*)(\.\d+)?(_[iuf]\d+)?(?![\w.])/).each do
      position = Regexp.last_match.begin(0)
      literal = Regexp.last_match[0]
      next unless in_code?(line, position)
      digits = Regexp.last_match[1].delete("_")
      fraction = Regexp.last_match[2]
      suffix = Regexp.last_match[3].to_s
      value = fraction ? (digits + fraction).to_f : digits.to_i
      [value + 1, value - 1].each do |changed|
        next if changed.is_a?(Integer) && changed < 0 && suffix.start_with?("_u")
        text = changed.is_a?(Float) ? changed.round(6).to_s : changed.to_s
        yield "#{literal} to #{text}#{suffix}", line[0...position] + text + suffix + line[(position + literal.size)..]
      end
    end
    # min and max.
    line.to_enum(:scan, /(?<=[.]|Math\.)(min_by|max_by|min_of|max_of|min\?|max\?|min|max)\b/).each do
      position = Regexp.last_match.begin(0)
      name = Regexp.last_match[0]
      next unless in_code?(line, position)
      yield "#{name} to #{MIN_MAX_SWAPS[name]}", line[0...position] + MIN_MAX_SWAPS[name] + line[(position + name.size)..]
    end
  end

  def self.changed_line_numbers(base, path)
    diff = `git diff -U0 #{base}..HEAD -- #{path}`
    list_of_line_numbers = []
    diff.scan(/^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@/) do |start, count|
      length = count ? count.to_i : 1
      list_of_line_numbers.concat((start.to_i...(start.to_i + length)).to_a)
    end
    list_of_line_numbers
  end

  def self.list_of_mutants(list_of_whole_files, list_of_changed_files, base)
    list_of_mutants = []
    targets = list_of_whole_files.map { |path| [path, nil] } +
              list_of_changed_files.map { |path| [path, changed_line_numbers(base, path)] }
    targets.each do |path, only_line_numbers|
      list_of_lines = `git show HEAD:#{path}`.lines
      list_of_lines.each_with_index do |line, index|
        line_number = index + 1
        next if only_line_numbers && !only_line_numbers.include?(line_number)
        previous_line = index > 0 ? list_of_lines[index - 1] : nil
        each_mutation(line, previous_line) do |operator, mutated_line|
          next if mutated_line == line
          identifier = "M#{(list_of_mutants.size + 1).to_s.rjust(4, "0")}"
          list_of_mutants << Mutant.new(identifier, path, line_number, operator, line, mutated_line)
        end
      end
    end
    list_of_mutants
  end

  # Runs the specs in *lane_directory*; returns [verdict, summary].
  def self.run_specs(lane_directory, list_of_spec_paths, timeout_seconds)
    environment = {"CRYSTAL_CACHE_DIR" => File.join(lane_directory, ".crystal", "cache")}
    log_path = File.join(lane_directory, ".crystal", "last_run.log")
    process_id = Process.spawn(environment, "crystal-alpha", "spec", *list_of_spec_paths,
      chdir: lane_directory, out: log_path, err: [:child, :out], pgroup: true)
    deadline = Time.now + timeout_seconds
    status = nil
    loop do
      _, status = Process.wait2(process_id, Process::WNOHANG)
      break if status
      if Time.now > deadline
        Process.kill("KILL", -process_id) rescue nil
        Process.wait(process_id) rescue nil
        return ["KILLED", "timed out after #{timeout_seconds} s"]
      end
      sleep 0.2
    end
    output = File.read(log_path).scrub
    summary = output.lines.grep(/\d+ examples, /).last.to_s.strip
    return ["STILLBORN", output.lines.grep(/Error/).first.to_s.strip[0, 160]] if summary.empty?
    summary.match?(/ 0 failures, 0 errors/) ? ["SURVIVED", summary] : ["KILLED", summary]
  end
end

base = nil
list_of_whole_files = []
list_of_changed_files = []
list_of_spec_paths = []
lane_count = 4
timeout_seconds = 180
output_path = "tmp/mutation_sweep/results.txt"
work_directory = "tmp/mutation_sweep"
only_list = false
list_of_only_identifiers = nil
OptionParser.new do |parser|
  parser.on("--base REV") { |value| base = value }
  parser.on("--file PATH") { |value| list_of_whole_files << value }
  parser.on("--changed-lines PATH") { |value| list_of_changed_files << value }
  parser.on("--spec PATH") { |value| list_of_spec_paths << value }
  parser.on("--lanes N", Integer) { |value| lane_count = value }
  parser.on("--timeout SECONDS", Integer) { |value| timeout_seconds = value }
  parser.on("--output PATH") { |value| output_path = value }
  parser.on("--work-directory PATH") { |value| work_directory = value }
  parser.on("--list", "print the mutants and stop") { only_list = true }
  parser.on("--only IDS", "run only these mutants (M0001,M0002), as numbered by the full list") { |value| list_of_only_identifiers = value.split(",") }
end.parse!
abort "--changed-lines needs --base" if !list_of_changed_files.empty? && base.nil?
abort "give at least one --spec" if list_of_spec_paths.empty?

list_of_mutants = MutationSweep.list_of_mutants(list_of_whole_files, list_of_changed_files, base)
list_of_mutants.select! { |mutant| list_of_only_identifiers.include?(mutant.identifier) } if list_of_only_identifiers
if only_list
  list_of_mutants.each { |mutant| puts "#{mutant.identifier} #{mutant.path}:#{mutant.line_number} #{mutant.operator}" }
  puts "#{list_of_mutants.size} mutants"
  exit
end

head_commit = `git rev-parse HEAD`.strip
work_directory = File.expand_path(work_directory)
list_of_lane_directories = (1..lane_count).map { |lane_number| File.join(work_directory, "lane-#{lane_number}") }
list_of_lane_directories.each do |lane_directory|
  FileUtils.rm_rf(lane_directory)
  FileUtils.mkdir_p(File.join(lane_directory, ".crystal", "cache"))
  system("git archive HEAD | tar -x -C #{lane_directory}", exception: true)
  verdict, summary = MutationSweep.run_specs(lane_directory, list_of_spec_paths, timeout_seconds)
  abort "the unmutated specs do not pass in #{lane_directory}: #{verdict} #{summary}" unless verdict == "SURVIVED"
end

FileUtils.mkdir_p(File.dirname(File.expand_path(output_path)))
results = File.open(output_path, "w")
results.puts "# Mutation sweep of #{head_commit} (base #{base}), specs: #{list_of_spec_paths.join(" ")}"
results.puts "# #{list_of_mutants.size} mutants, #{lane_count} lanes, deadline #{timeout_seconds} s per run"
results.flush
queue = Queue.new
list_of_mutants.each { |mutant| queue << mutant }
lock = Mutex.new
list_of_verdicts = {}
started_at = Time.now
list_of_threads = list_of_lane_directories.map do |lane_directory|
  Thread.new do
    loop do
      mutant = begin
        queue.pop(true)
      rescue ThreadError
        break
      end
      path = File.join(lane_directory, mutant.path)
      original = File.read(path)
      list_of_lines = original.lines
      list_of_lines[mutant.line_number - 1] = mutant.mutated_line
      File.write(path, list_of_lines.join)
      begin
        verdict, summary = MutationSweep.run_specs(lane_directory, list_of_spec_paths, timeout_seconds)
      ensure
        File.write(path, original)
      end
      lock.synchronize do
        list_of_verdicts[mutant.identifier] = verdict
        shown = mutant.mutated_line.strip.empty? ? "(deleted)" : mutant.mutated_line.strip
        results.puts "#{mutant.identifier} | #{verdict} | #{mutant.path}:#{mutant.line_number} | #{mutant.operator} | " \
                     "#{mutant.original_line.strip} => #{shown} | #{summary}"
        results.flush
        done = list_of_verdicts.size
        $stderr.puts "#{done}/#{list_of_mutants.size} #{mutant.identifier} #{verdict} (#{(Time.now - started_at).round} s)"
      end
    end
  end
end
list_of_threads.each(&:join)
counts = list_of_verdicts.values.group_by(&:itself).transform_values(&:size)
results.puts "# Totals: #{list_of_mutants.size} mutants; killed #{counts.fetch("KILLED", 0)}, " \
             "survived #{counts.fetch("SURVIVED", 0)}, stillborn #{counts.fetch("STILLBORN", 0)}; " \
             "#{(Time.now - started_at).round} s"
results.close
puts File.read(output_path).lines.last
