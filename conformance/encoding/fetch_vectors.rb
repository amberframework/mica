#!/usr/bin/ruby
# frozen_string_literal: true

# Fetches the Encoding Standard's index files, the web-platform-tests
# `encoding/` files Mica's encoding conformance runs use, and the glibc
# iconv tables behind the iconv-only codecs (CP874, MACCYRILLIC, CP932),
# each at a pinned commit, and verifies every file's sha256.
#
#   /usr/bin/ruby conformance/encoding/fetch_vectors.rb
#
# Files land in conformance/encoding-vectors/whatwg/,
# conformance/encoding-vectors/wpt/ and conformance/encoding-vectors/glibc/
# (git-ignored). A file already present is
# re-verified, not downloaded again. Each file is tried at every URL its
# source lists, three times each with a growing pause: sourceware.org has
# answered 403 to CI runners, so glibc files fall back to the bminor/glibc
# mirror on GitHub at the same commit. The sha256 check is what makes a file
# acceptable, whichever URL served it: a download with other bytes is
# deleted and the next URL is tried, and when none serves the pinned bytes
# the script exits non-zero, naming every failure. A file already present
# with other bytes is deleted and the script exits non-zero, naming it.
# The specs and scripts/generate_encoding_tables.rb verify the same hashes
# again before they read a file (all three read
# conformance/encoding/MANIFEST).
#
# To move a pin, change the commit, run this script with MICA_REPIN=1 (it then
# prints the new hashes instead of failing), and paste them below.
#
# Only the Ruby standard library is used (system /usr/bin/ruby).

require 'digest'
require 'fileutils'
require 'net/http'
require 'uri'

# whatwg/encoding "Reset TextDecoder when decode() throws" (2026-11-20).
WHATWG_COMMIT = '7d2e3e08e11f57ba1b080390b490d53648c6f69c'
# web-platform-tests: the latest commit touching encoding/ on 2026-11-22.
WPT_COMMIT = 'f0045110fe5cd9736dbd4dee58ede80b0a753ef3'
# glibc 2.43: the commit tag glibc-2.43 points to.
GLIBC_COMMIT = 'f762ccf84f122d1354f103a151cba8bde797d521'
USER_AGENT = 'AgentC-Consulting-research/1.0 (+https://agentc.consulting; agent_c@agentc.consulting)'
TARGET = File.expand_path('../encoding-vectors', __dir__)

SOURCES = {
  'whatwg' => ["https://raw.githubusercontent.com/whatwg/encoding/#{WHATWG_COMMIT}/"],
  'wpt' => ["https://raw.githubusercontent.com/web-platform-tests/wpt/#{WPT_COMMIT}/encoding/"],
  'glibc' => [
    "https://sourceware.org/git/?p=glibc.git;a=blob_plain;hb=#{GLIBC_COMMIT};f=",
    "https://raw.githubusercontent.com/bminor/glibc/#{GLIBC_COMMIT}/"
  ]
}.freeze
ATTEMPTS_PER_URL = 3

class DownloadRefused < StandardError; end

# One line per file: source, path, sha256. The table generator and the specs
# read the same list.
FILES = File.readlines(File.join(__dir__, "MANIFEST"), chomp: true).reject { |line| line.empty? || line.start_with?("#") }.map(&:split).freeze

def download(url, destination, redirects_left = 5)
  uri = URI(url)
  Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https') do |http|
    http.request(Net::HTTP::Get.new(uri, 'User-Agent' => USER_AGENT)) do |response|
      case response
      when Net::HTTPSuccess
        File.open(destination, 'wb') { |file| response.read_body { |chunk| file.write(chunk) } }
      when Net::HTTPRedirection
        raise DownloadRefused, "too many redirects for #{url}" if redirects_left.zero?

        return download(response['location'], destination, redirects_left - 1)
      else
        raise DownloadRefused, "GET #{url}: #{response.code} #{response.message}"
      end
    end
  end
end

# Tries each base URL in turn, ATTEMPTS_PER_URL times each, and keeps the
# first download whose sha256 is *sha256*. A transport error or an HTTP
# error is retried at the same URL; a file with other bytes (an error or
# challenge page served with 200, say) moves on to the next URL at once.
# Under MICA_REPIN=1 the first download is kept and its hash returned.
# Exits non-zero, naming every failure, when no URL serves the file.
def download_from_any(bases, path, destination, sha256, repin)
  failures = []
  bases.each do |base|
    url = base + path
    ATTEMPTS_PER_URL.times do |attempt|
      begin
        download(url, destination)
      rescue DownloadRefused, SocketError, SystemCallError, IOError, Timeout::Error,
             OpenSSL::SSL::SSLError, Net::HTTPBadResponse => e
        File.delete(destination) if File.exist?(destination)
        failures << e.message
        sleep(2**attempt) unless attempt == ATTEMPTS_PER_URL - 1
        next
      end
      actual = Digest::SHA256.file(destination).hexdigest
      return actual if repin || actual == sha256

      File.delete(destination)
      failures << "sha256 mismatch at #{url}: expected #{sha256}, got #{actual} (file deleted)"
      break
    end
  end
  abort "could not download #{path}:\n  #{failures.join("\n  ")}"
end

repin = ENV['MICA_REPIN'] == '1'
FILES.each do |source, path, sha256|
  destination = File.join(TARGET, source, path)
  FileUtils.mkdir_p(File.dirname(destination))
  actual =
    if File.exist?(destination)
      Digest::SHA256.file(destination).hexdigest
    else
      download_from_any(SOURCES.fetch(source), path, destination, sha256, repin)
    end
  next if actual == sha256

  if repin
    puts "#{source} #{path} #{actual}"
  else
    File.delete(destination)
    abort "sha256 mismatch for #{source}/#{path}: expected #{sha256}, got #{actual} (file deleted)"
  end
end
puts "#{FILES.size} encoding vector files verified in #{TARGET} (WHATWG #{WHATWG_COMMIT}, WPT #{WPT_COMMIT}, glibc #{GLIBC_COMMIT})"
