#!/usr/bin/ruby
# frozen_string_literal: true

# ruby scripts/check_rfc_map_citations_test.rb
#
# Runs scripts/check_rfc_map_citations.rb against small maps and sources of
# its own, and once against this repository's docs/rfc-map.md.
require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'tmpdir'

class CheckRfcMapCitationsTest < Minitest::Test
  SCRIPT = File.join(__dir__, 'check_rfc_map_citations.rb')

  SOURCE = <<~CRYSTAL
    module Mica::HTTP2
      MAX_WINDOW_SIZE = 2_147_483_647

      class Connection
        getter? closed : Bool = false

        def send_headers(stream_id : Int32) : Nil
        end

        def self.check_response(status : String) : Bool
          true
        end

        private def count_reset : Nil
        end

        def ==(other : self) : Bool
          true
        end
      end

      record Result, violation : String?
    end
  CRYSTAL

  def setup
    @root = Dir.mktmpdir
    put('src/mica/http2/connection.cr', SOURCE)
    put('spec/http2/connection_spec.cr', "describe \"x\" do\nend\n")
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def put(path, text)
    FileUtils.mkdir_p(File.dirname(File.join(@root, path)))
    File.write(File.join(@root, path), text)
  end

  # Writes a map with one row citing *sources*, runs the check on it and
  # returns its output and whether it passed.
  def check_row(sources, feature: 'Sends headers')
    put('docs/rfc-map.md', <<~MARKDOWN)
      # RFC map

      | Feature | RFC section | Source | Specs |
      |---|---|---|---|
      | #{feature} | RFC 9113 8.3 | #{sources} | `spec/http2/connection_spec.cr` |
    MARKDOWN
    output, status = Open3.capture2e(RbConfig.ruby, SCRIPT, File.join(@root, 'docs/rfc-map.md'), @root)
    [output, status.success?]
  end

  def assert_resolves(sources)
    output, passed = check_row(sources)
    assert passed, output
    output
  end

  def assert_refuses(sources, reason)
    output, passed = check_row(sources)
    refute passed, output
    assert_includes output, 'docs/rfc-map.md:5: row "Sends headers"'
    assert_includes output, reason
    output
  end

  def test_resolves_methods_class_methods_private_methods_and_operators
    output = assert_resolves('`src/mica/http2/connection.cr#send_headers`, ' \
                             '`src/mica/http2/connection.cr#check_response`, ' \
                             '`src/mica/http2/connection.cr#count_reset`, `src/mica/http2/connection.cr#==`')
    assert_includes output, '5 citations in docs/rfc-map.md resolve'
  end

  def test_resolves_types_records_constants_and_accessors
    assert_resolves('`src/mica/http2/connection.cr#Connection`, `src/mica/http2/connection.cr#Result`, ' \
                    '`src/mica/http2/connection.cr#MAX_WINDOW_SIZE`, `src/mica/http2/connection.cr#closed`')
  end

  def test_resolves_a_whole_file_a_directory_and_a_glob
    assert_resolves('`src/mica/http2/connection.cr`, `src/mica/http2/`, `spec/http2/*_spec.cr`')
  end

  def test_refuses_a_line_range_a_single_line_and_a_list_of_lines
    output = assert_refuses('`src/mica/http2/connection.cr:7-8`', 'cites line numbers, which drift')
    assert_includes output, '`src/mica/http2/connection.cr:7-8`'
    assert_refuses('`src/mica/http2/connection.cr:7`', 'cites line numbers, which drift')
    assert_refuses('`src/mica/http2/connection.cr:2,7-8`', 'cites line numbers, which drift')
  end

  def test_refuses_a_line_continuation_after_a_citation
    output = assert_refuses('`src/mica/http2/connection.cr#send_headers`, `:7`', 'cites line numbers, which drift')
    assert_includes output, '`:7`'
    assert_refuses('`src/mica/http2/connection.cr#send_headers`, `:7-8`', 'cites line numbers, which drift')
  end

  def test_refuses_a_short_path_with_line_numbers_bare_or_backticked
    output = assert_refuses('`src/mica/http2/connection.cr#send_headers` (checked at connection.cr:7)',
                            'cites line numbers, which drift')
    assert_includes output, '`connection.cr:7`'
    assert_refuses('`src/mica/http2/connection.cr#send_headers` (`connection.cr:7-8`)', 'cites line numbers')
    assert_refuses('`src/mica/http2/connection.cr#send_headers` (http2/connection.cr:2,7)', 'cites line numbers')
  end

  def test_counts_a_full_path_line_citation_once
    output, passed = check_row('`src/mica/http2/connection.cr:7`')
    refute passed
    assert_includes output, '1 of 2 citations in docs/rfc-map.md do not resolve'
  end

  def test_refuses_a_name_the_file_no_longer_defines
    assert_refuses('`src/mica/http2/connection.cr#send_trailers`',
                   'src/mica/http2/connection.cr defines no method, type or constant named send_trailers')
  end

  def test_refuses_a_name_only_a_comment_or_a_call_mentions
    put('src/mica/http2/connection.cr', "# def send_trailers is planned\nsend_trailers(1)\n")
    assert_refuses('`src/mica/http2/connection.cr#send_trailers`', 'defines no method, type or constant')
  end

  def test_refuses_a_file_that_is_gone_and_an_empty_name
    assert_refuses('`src/mica/http2/stream.cr#Stream`', 'no such file')
    assert_refuses('`src/mica/http2/connection.cr#`', 'names nothing after #')
    assert_refuses('`spec/http2/*_test.cr`', 'the pattern matches no file')
  end

  def test_names_every_broken_citation_and_counts_them
    output, passed = check_row('`src/mica/http2/connection.cr:7`, `src/mica/http2/connection.cr#send_headers`, ' \
                               '`src/mica/http2/connection.cr#gone`')
    refute passed
    assert_includes output, '2 of 4 citations in docs/rfc-map.md do not resolve'
  end

  def test_this_repository_map_resolves
    output, status = Open3.capture2e(RbConfig.ruby, SCRIPT)
    assert status.success?, output
  end
end
