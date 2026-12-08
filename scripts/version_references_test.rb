#!/usr/bin/ruby
# frozen_string_literal: true

# ruby scripts/version_references_test.rb
#
# ThisRepositoryTest reads scripts/version_references.yml, so it tests the
# settings of whichever repository holds it. The other tests use a small
# project of their own.
require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'yaml'

module RunsTheScript
  SCRIPT = File.join(__dir__, 'version_references.rb')

  def setup
    @root = Dir.mktmpdir
    put('scripts/version_references.rb', File.read(SCRIPT, encoding: 'UTF-8'))
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def put(path, text)
    FileUtils.mkdir_p(File.dirname(File.join(@root, path)))
    File.binwrite(File.join(@root, path), text)
  end

  def get(path)
    File.read(File.join(@root, path), encoding: 'UTF-8')
  end

  def run_script(command)
    output, status = Open3.capture2e(RbConfig.ruby, File.join(@root, 'scripts/version_references.rb'), command)
    [output.force_encoding('UTF-8'), status.success?]
  end

  def assert_passes(command = 'check')
    output, passed = run_script(command)
    assert passed, output
    output
  end

  def assert_check_names(*list_of_texts)
    output, passed = run_script('check')
    refute passed, 'check passed'
    list_of_texts.each { |text| assert_includes output, text }
  end
end

class ThisRepositoryTest < Minitest::Test
  include RunsTheScript

  REPOSITORY = File.expand_path('..', __dir__)
  SETTINGS = YAML.safe_load(File.read(File.join(__dir__, 'version_references.yml'), encoding: 'UTF-8'))
  LIST_OF_REFERENCES = (SETTINGS['references'] || []) + (SETTINGS['generated'] || []).flat_map { |group| group['files'] }

  def setup
    super
    globs = %w[source previous].map { |key| SETTINGS.dig(key, 'path') }.compact +
            LIST_OF_REFERENCES.map { |reference| reference['path'] } +
            %w[scan version_free history_files].flat_map { |key| SETTINGS[key] || [] } + ['scripts/version_references.yml']
    globs.flat_map { |glob| Dir.glob(glob, base: REPOSITORY) }.uniq.each do |path|
      full_path = File.join(REPOSITORY, path)
      put(path, File.binread(full_path)) if File.file?(full_path)
    end
  end

  def test_check_passes
    assert_passes
  end

  def test_check_catches_each_declared_reference_when_it_is_stale
    LIST_OF_REFERENCES.each do |reference|
      path = reference['path']
      before, after = reference['text'].split('{version}', -1)
      original = get(path)
      put(path, original.sub(/(#{Regexp.escape(before)})\d[\w.-]*?(#{Regexp.escape(after)})/) { "#{$1}0.0.1#{$2}" })
      refute_equal original, get(path)
      assert_check_names(path, 'shows 0.0.1')
      put(path, original)
    end
  end

  def test_check_catches_a_version_in_each_version_free_file
    (SETTINGS['version_free'] || []).each do |path|
      original = get(path)
      put(path, "#{original}\n| 0.2.x | yes |\n")
      assert_check_names("#{path}:", 'names 0.2.x')
      put(path, original)
    end
  end
end

class SmallProjectTest < Minitest::Test
  include RunsTheScript

  SETTINGS = <<~'YAML'
    source: {path: shard.yml, text: "\nversion: {version}\n"}
    previous: {path: CHANGELOG.md, text: "\n## {version} ("}
    references:
      - {path: README.md, text: "github: example/pebble\n    version: {version}\n"}
    generated:
      - command: [ruby, draw_badge.rb]
        files: [{path: docs/badge.svg, text: "Version {version}."}]
    scan: [README.md, docs/**/*]
    version_free: [SECURITY.md]
    history_files: [docs/benchmarks.md]
    history_words: [since]
    history_text: [{path: docs/guide.md, text: "libpebble 1.4.0"}]
  YAML

  def setup
    super
    put('scripts/version_references.yml', SETTINGS)
    put('shard.yml', "name: pebble\nversion: 1.4.0\n")
    put('CHANGELOG.md', "# Changelog\n\n## 1.4.0 (2026-12-01)\n\n## 1.3.9 (2026-11-01)\n")
    put('README.md', "  pebble:\n    github: example/pebble\n    version: 1.4.0\n  other:\n    github: example/other\n    version: 1.2.3\n")
    put('SECURITY.md', "The latest release is supported, over TLS 1.3.\n")
    put('docs/guide.md', "Streams, since 1.3.9, read what libpebble 1.4.0 reads.\n")
    put('docs/benchmarks.md', "Measured on 1.3.9.\n")
    put('docs/badge.svg', '<desc>Version 1.4.0.</desc>')
    put('docs/photo.png', "\x89PNG\x00 1.4.0".b)
    put('draw_badge.rb', %q(File.write('docs/badge.svg', "<desc>Version #{File.read('shard.yml')[/^version: (.+)$/, 1]}.</desc>")))
  end

  def test_history_other_projects_and_binary_files_pass
    assert_includes assert_passes, 'agrees with 1.4.0 (previous version: 1.3.9)'
  end

  def test_check_catches_a_stale_support_table
    put('SECURITY.md', "| Version | Fixes |\n|---|---|\n| 0.2.x | yes |\n| 1.4.0 | yes |\n")
    assert_check_names('SECURITY.md:3: names 0.2.x', 'SECURITY.md:4: names 1.4.0')
  end

  def test_check_catches_a_stale_readme_and_badge
    put('README.md', get('README.md').sub('1.4.0', '1.3.9'))
    put('docs/badge.svg', '<desc>Version 1.3.9.</desc>')
    assert_check_names('README.md:3: shows 1.3.9', 'docs/badge.svg:1: shows 1.3.9', '2 version reference problem(s)')
  end

  def test_check_catches_undeclared_current_and_previous_versions_and_series
    put('docs/guide.md', "#{get('docs/guide.md')}Install 1.4.0.\nOr v1.3.9.\nAny 1.4.x works.\n")
    assert_check_names('docs/guide.md:2: 1.4.0 is not declared', 'docs/guide.md:3: 1.3.9 is not', 'docs/guide.md:4: 1.4.x is not')
  end

  def test_longer_versions_are_other_versions
    put('docs/guide.md', "#{get('docs/guide.md')}11.4.0, 1.4.01, 1.4.0.2 and 1.4.0-beta.2\n")
    assert_passes
  end

  def test_check_catches_a_declared_reference_that_is_gone
    put('README.md', "Pebble\n")
    assert_check_names('README.md: the declared reference', 'is missing')
  end

  def test_check_refuses_a_scan_entry_that_matches_nothing
    put('scripts/version_references.yml', SETTINGS.sub('docs/**/*', 'guides/*'))
    assert_check_names('`scan` entry guides/* matches no file')
  end

  def test_write_updates_text_and_generated_files_and_leaves_history
    history = %w[CHANGELOG.md SECURITY.md docs/guide.md docs/benchmarks.md].map { |path| [path, get(path)] }
    put('shard.yml', "name: pebble\nversion: 1.5.0-beta.1\n")
    assert_check_names('README.md:3: shows 1.4.0, the current version is 1.5.0-beta.1')

    output = assert_passes('write')
    assert_includes output, 'updated README.md'
    assert_includes output, 'updated docs/badge.svg'
    assert_includes get('README.md'), "example/pebble\n    version: 1.5.0-beta.1\n"
    assert_includes get('README.md'), "example/other\n    version: 1.2.3\n"
    assert_equal '<desc>Version 1.5.0-beta.1.</desc>', get('docs/badge.svg')
    history.each { |path, text| assert_equal text, get(path) }
    refute_includes assert_passes('write'), 'updated'
  end

  def test_write_fails_when_a_generator_fails
    put('draw_badge.rb', 'exit 1')
    put('shard.yml', "name: pebble\nversion: 1.5.0\n")
    output, passed = run_script('write')
    refute passed
    assert_includes output, 'draw_badge.rb failed'
  end
end
