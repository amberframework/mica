#!/usr/bin/ruby
# frozen_string_literal: true

# Keeps every "current version" this repository publishes equal to one source.
#
#   ruby scripts/version_references.rb check   # CI: exits 1 and names each problem
#   ruby scripts/version_references.rb write   # at a release: updates them all, then checks
#
# Everything specific to a repository is in scripts/version_references.yml,
# which documents its own keys. To adopt the script elsewhere, copy it with
# its test and write that one file. Ruby 2.6 or later, standard library only.
require 'yaml'

class VersionReferences
  SETTINGS_PATH = 'scripts/version_references.yml'
  PRERELEASE = /[-.](?:alpha|beta|rc|pre|dev|incremental)[-.]?\d+/.freeze
  VERSION = /(?<![\d.])\d+(?:\.\d+){2,}(?:#{PRERELEASE})?(?!\d|\.\d)/.freeze
  VERSION_OR_SERIES = /(?<![\d.])\d+(?:\.\d+)*\.(?:\d+\.\d+|x\b)(?:#{PRERELEASE})?/i.freeze
  KNOWN_KEYS = %w[source previous references generated scan version_free history_files history_words history_text].freeze

  class SettingsError < StandardError; end

  Problem = Struct.new(:path, :line, :message) do
    def to_s
      "#{[path, line].compact.join(':')}: #{message}"
    end
  end

  def initialize(root)
    @root = root
    @settings = YAML.safe_load(read(SETTINGS_PATH))
    unknown_keys = @settings.keys - KNOWN_KEYS
    raise SettingsError, "#{SETTINGS_PATH}: unknown keys #{unknown_keys.join(', ')}" unless unknown_keys.empty?
  end

  def current_version
    source = @settings.fetch('source')
    versions = versions_at(source)
    return versions.first[0] if versions.size == 1

    raise SettingsError, "#{source['path']}: expected one match for #{source['text'].inspect}, found #{versions.size}"
  end

  # The newest version other than the current one in the `previous` file.
  def previous_version
    previous = @settings['previous']
    return unless previous

    versions_at(previous).map(&:first).find { |version| version != current_version }
  end

  def problems
    problems_with_references + problems_in_version_free_files + undeclared_literals
  end

  # Updates the text references, then runs the generator of each generated
  # group that is out of date. Returns the paths that changed.
  def write
    changed = list('references').select { |reference| write_reference(reference) }.map { |reference| reference['path'] }
    list('generated').each do |group|
      next if problems_with(group['files']).empty?

      command = group.fetch('command')
      system(*command, chdir: @root) || raise(SettingsError, "#{command.join(' ')} failed, so its files are out of date")
      changed.concat(group['files'].map { |file| file['path'] })
    end
    changed.uniq
  end

  private

  def list(key)
    @settings[key] || []
  end

  def read(path)
    File.read(File.join(@root, path), encoding: 'UTF-8')
  rescue Errno::ENOENT
    raise SettingsError, "#{path}: no such file"
  end

  def pattern_for(reference)
    before, after, extra = reference.fetch('text').split('{version}', -1)
    raise SettingsError, "#{reference['path']}: `text` needs exactly one {version}" if after.nil? || extra

    /(?<before>#{Regexp.escape(before)})(?<version>#{VERSION})(?<after>#{Regexp.escape(after)})/
  end

  # Each version the reference's text shows, with the offsets it covers.
  def versions_at(reference)
    matches(read(reference.fetch('path')), pattern_for(reference)).map do |match|
      [match[:version], match.begin(:version)...match.end(:version)]
    end
  end

  def matches(text, pattern)
    text.to_enum(:scan, pattern).map { Regexp.last_match }
  end

  def line_at(text, offset)
    text[0...offset].count("\n") + 1
  end

  def write_reference(reference)
    text = read(reference['path'])
    updated = text.gsub(pattern_for(reference)) { "#{$~[:before]}#{current_version}#{$~[:after]}" }
    return false if updated == text

    File.binwrite(File.join(@root, reference['path']), updated)
    true
  end

  def declared_references
    list('references') + list('generated').flat_map { |group| group['files'] }
  end

  def problems_with_references
    problems_with(declared_references)
  end

  def problems_with(references)
    references.flat_map do |reference|
      path = reference['path']
      versions = versions_at(reference)
      next [Problem.new(path, nil, "the declared reference #{reference['text'].inspect} is missing")] if versions.empty?

      versions.reject { |version, _| version == current_version }.map do |version, offsets|
        Problem.new(path, line_at(read(path), offsets.begin),
                    "shows #{version}, the current version is #{current_version}; run `ruby scripts/version_references.rb write`")
      end
    end
  end

  def problems_in_version_free_files
    list('version_free').flat_map do |path|
      text = read(path)
      matches(text, VERSION_OR_SERIES).map do |match|
        Problem.new(path, line_at(text, match.begin(0)), "names #{match[0]}; this file says \"the latest release\" and no number")
      end
    end
  end

  def undeclared_literals
    (scanned_paths - list('version_free')).flat_map do |path|
      text = read(path)
      next [] if !text.valid_encoding? || text.include?("\0")

      accounted_for = declared_offsets(path) + history_offsets(path, text)
      matches(text, literal_pattern).map do |match|
        next if accounted_for.any? { |offsets| offsets.cover?(match.begin(0)) }

        Problem.new(path, line_at(text, match.begin(0)),
                    "#{match[0]} is not declared; add it to #{SETTINGS_PATH} under `references`, or under `history_text` if it records history")
      end.compact
    end
  end

  def scanned_paths
    expand('scan') - expand('history_files')
  end

  def expand(key)
    list(key).flat_map do |glob|
      paths = Dir.glob(glob, base: @root).select { |path| File.file?(File.join(@root, path)) }
      raise SettingsError, "#{SETTINGS_PATH}: `#{key}` entry #{glob} matches no file" if paths.empty?

      paths
    end.uniq.sort
  end

  # The current and the previous version, and their series ("0.10.x").
  def literal_pattern
    @literal_pattern ||= begin
      versions = [current_version, previous_version].compact
      series = versions.map { |version| "#{version[/\A\d+\.\d+/]}.x" }
      /(?<![\d.])(?:#{Regexp.union(versions + series)})(?!\w|\.\d|#{PRERELEASE})/
    end
  end

  def declared_offsets(path)
    declared_references.select { |reference| reference['path'] == path }.flat_map do |reference|
      versions_at(reference).map(&:last)
    end
  end

  # Versions right after a history word ("since 0.10.1"), and those inside a
  # sentence listed in `history_text`.
  def history_offsets(path, text)
    offsets = list('history_text').select { |entry| entry['path'] == path }.flat_map do |entry|
      found = matches(text, Regexp.new(Regexp.escape(entry.fetch('text'))))
      raise SettingsError, "#{path}: the `history_text` #{entry['text'].inspect} is missing" if found.empty?

      found.map { |match| match.begin(0)...match.end(0) }
    end
    return offsets if list('history_words').empty?

    after_a_word = /\b(?:#{Regexp.union(list('history_words')).source})\s+v?(?<version>#{VERSION})/i
    offsets + matches(text, after_a_word).map { |match| match.begin(:version)...match.end(:version) }
  end
end

if $PROGRAM_NAME == __FILE__
  command = ARGV.first
  abort 'usage: ruby scripts/version_references.rb check|write' unless ARGV.size == 1 && %w[check write].include?(command)

  begin
    version_references = VersionReferences.new(File.expand_path('..', __dir__))
    version_references.write.each { |path| puts "updated #{path}" } if command == 'write'
    problems = version_references.problems
    abort((problems.map(&:to_s) << "#{problems.size} version reference problem(s)").join("\n")) unless problems.empty?

    puts "Every version reference agrees with #{version_references.current_version} " \
         "(previous version: #{version_references.previous_version || 'none declared'})."
  rescue VersionReferences::SettingsError => e
    abort e.message
  end
end
