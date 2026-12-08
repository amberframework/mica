#!/usr/bin/ruby
# Rebuilds ../badges-light.svg and ../badges-dark.svg with the version in
# shard.yml. Run by `ruby scripts/version_references.rb write`. Needs macOS
# with the Xcode command line tools (textpath.swift draws with CoreText).
# Downloads the one font the badges use when ../fonts lacks it, and checks
# its sha256 on every run.
require 'digest'
require 'fileutils'

SOURCE = __dir__
FONT = File.join(SOURCE, '..', 'fonts', 'Manrope-Variable.woff2')
FONT_SHA256 = '52ecbc78831e7ae0431b4a5cbe4aaaae27255c9d370659b0b0bb9bd2f19ec42b'
FONT_URL = 'https://raw.githubusercontent.com/amberframework/amberframework.org/' \
           '8076b7717fca735858a3805f209a50ae69508844/app/assets/fonts/Manrope-Variable.woff2'

def run(*command)
  system(*command) || abort("build_badges: #{command.first} failed")
end

abort 'build_badges: the badges are drawn with CoreText, so run this on macOS' unless RUBY_PLATFORM.include?('darwin')

unless File.exist?(FONT)
  FileUtils.mkdir_p(File.dirname(FONT))
  run('curl', '-fsSL', '--retry', '3', '-o', FONT, FONT_URL)
end
unless Digest::SHA256.file(FONT).hexdigest == FONT_SHA256
  abort "build_badges: #{File.expand_path(FONT)} does not match its sha256; delete it and run again"
end

run('swiftc', '-O', File.join(SOURCE, 'textpath.swift'), '-o', File.join(SOURCE, 'textpath'))
# The badges use no art, so the art folder is not read.
run('/usr/bin/ruby', File.join(SOURCE, 'assets.rb'), SOURCE, File.join(SOURCE, '..'), 'badges')
