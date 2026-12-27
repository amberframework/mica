# frozen_string_literal: true

require "yaml"

def verify_archive_jobs(expected)
  actual = {}
  Dir[".github/workflows/*.yml"].sort.each do |file|
    jobs = YAML.safe_load(File.read(file), aliases: true).fetch("jobs")
    jobs.each do |job, definition|
      steps = definition.fetch("steps", [])
      index = steps.each_index.select do |i|
        steps[i]["run"].to_s.lines.any? { |line| line.strip == "bash scripts/install_archives.sh" }
      end
      next if index.empty?
      name = "#{File.basename(file)} #{job}"
      raise "more than one installer for #{name}" unless index.size == 1
      first_use = steps.index do |step|
        step["run"].to_s.match?(%r{(?:^|\s)(?:make dependencies|(?:minecart|shards)(?:-alpha)?\s|(?:crystal(?:-alpha)?|"\$CRYSTAL")\s|(?:bash )?scripts/(?:coverage(?:_test)?|check_beta_contract|compiler_trial(?:_test)?)\.sh)})
      end
      raise "late install for #{name}" if first_use && first_use < index.first
      actual[name] = true
    end
  end
  raise "archive job roster differs: #{expected - actual.keys}, #{actual.keys - expected}" unless expected.sort == actual.keys.sort
  puts "Archive job roster passed for #{actual.size} jobs"
end
verify_archive_jobs([
  'ci.yml spec',
  'ci.yml encoding-conformance',
  'coverage.yml coverage',
])

# Keep the memory reference in one step. Formatting, documentation,
# conformance and the large examples still use the installed release pair.
{"ci" => ["spec", '"$CRYSTAL" spec'], "coverage" => ["coverage", "scripts/coverage.sh"]}.each do |file, target|
  job, command = target
  jobs = YAML.safe_load(File.read(".github/workflows/#{file}.yml"), aliases: true).fetch("jobs")
  calls = jobs.flat_map do |id, definition|
    definition.fetch("steps").select { |step| step["run"].to_s.include?("install_memory_reference") }
              .map { |step| [id, step["run"].lines.map(&:strip), step.key?("if")] }
  end
  expected = ["source scripts/install_archives.sh", "install_memory_reference",
              'export CRYSTAL="$RUNNER_TEMP/crystal-1.21.0-1/bin/crystal"', command]
  raise "Only #{file}/#{job} uses the Deflate reference" unless calls == [[job, expected, false]]
end
