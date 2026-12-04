#!/usr/bin/ruby
# frozen_string_literal: true

# Places a pinned copy of Mica components inside another library, for a
# library that cannot name the Mica shard as a dependency.
#
#   /usr/bin/ruby scripts/vendor_into.rb --commit COMMIT --component deflate --namespace Amber --destination ../amber/src/amber/vendor
#   /usr/bin/ruby scripts/vendor_into.rb --commit COMMIT --component compression,http2 --namespace Amber --destination ../amber/src/amber/vendor
#   /usr/bin/ruby scripts/vendor_into.rb --check --destination ../amber/src/amber/vendor
#
# The copy is taken from one commit of this repository with `git archive`,
# so the working tree and any uncommitted edit play no part. Every constant
# moves under the namespace given (`Mica::Gzip` becomes `Amber::Mica::Gzip`),
# so that two libraries which each carry a copy, and an application that
# uses the Mica shard itself, can be compiled into one program, at different
# versions if need be.
#
# --component takes one component or several separated by commas: one
# destination holds one copy, so a library that needs several components
# vendors them together (the union of their files and entry files; the
# manifest records the list as given).
#
# Components:
#
#   deflate      Mica::Deflate, Mica::Zlib and Mica::Gzip (decoders and
#                encoders) with Mica::Core. The library requires
#                "<destination>/mica/deflate".
#   compression  deflate plus Mica::Brotli. The library requires
#                "<destination>/mica/deflate" and "<destination>/mica/brotli".
#   decimal      Mica::Decimal128, Mica::Currency and Mica::Money, with no
#                Mica::Core, plus the opt-in JSON and YAML conversions. The
#                library requires "<destination>/mica/decimal" and, for the
#                conversions, "<destination>/mica/decimal/json" and
#                "<destination>/mica/decimal/yaml". The BigDecimal conversions
#                (src/mica/decimal/big.cr) stay out, so the copy never
#                requires "big" and links no libgmp.
#   http2        Mica::HTTP2 (frame codec and the sans-IO connection core)
#                and Mica::HPACK, with Mica::Core. The library requires
#                "<destination>/mica/http2".
#
# The destination receives:
#
#   mica/**                   the source, under the new namespace and laid
#                             out by `crystal tool format`
#   MICA_LICENSE              the license
#   MICA_VENDORED.json        the commit, the component, the namespace, the
#                             formatter (command and --version), and
#                             each file sha256
#
# `--check` recomputes every sha256 in the manifest and exits 1 on the first
# file that is missing, extra or different. The same check belongs in the
# spec suite of the library that carries the copy.

require "digest"
require "fileutils"
require "json"
require "open3"
require "optparse"
require "rubygems/package"
require "stringio"

REPOSITORY_ROOT = File.expand_path("..", __dir__)
MANIFEST_NAME = "MICA_VENDORED.json"
LICENSE_NAME = "MICA_LICENSE"
SOURCE_REPOSITORY = "https://github.com/amberframework/mica"
NAMESPACE_PATTERN = /\A[A-Z][A-Za-z0-9]*(::[A-Z][A-Za-z0-9]*)*\z/.freeze

def fail_with(message)
  warn "vendor_into: #{message}"
  exit 1
end

def run_git(*arguments)
  output, status = Open3.capture2("git", "-C", REPOSITORY_ROOT, *arguments)
  fail_with("git #{arguments.join(" ")} failed") unless status.success?
  output
end

# The paths each component takes from `src/mica`.
LIST_OF_PATHS_BY_COMPONENT = {
  "deflate"     => ["src/mica/core.cr", "src/mica/core", "src/mica/deflate.cr", "src/mica/deflate", "src/mica/zlib.cr",
                    "src/mica/gzip.cr"],
  "compression" => ["src/mica/core.cr", "src/mica/core", "src/mica/deflate.cr", "src/mica/deflate", "src/mica/zlib.cr",
                    "src/mica/gzip.cr", "src/mica/brotli.cr", "src/mica/brotli"],
  "decimal"     => ["src/mica/decimal.cr", "src/mica/decimal"],
  "http2"       => ["src/mica/core.cr", "src/mica/core", "src/mica/hpack.cr", "src/mica/hpack", "src/mica/http2.cr",
                    "src/mica/http2"],
}.freeze

# Files inside those paths that a component leaves out.
LIST_OF_EXCLUDED_PATHS_BY_COMPONENT = {
  "decimal" => ["src/mica/decimal/big.cr"],
}.freeze

# The files a library requires for each component; each must exist at the
# commit taken.
LIST_OF_ENTRY_FILES_BY_COMPONENT = {
  "deflate"     => ["src/mica/deflate.cr"],
  "compression" => ["src/mica/deflate.cr", "src/mica/brotli.cr"],
  "decimal"     => ["src/mica/decimal.cr", "src/mica/decimal/json.cr", "src/mica/decimal/yaml.cr"],
  "http2"       => ["src/mica/http2.cr"],
}.freeze

# Returns true when *path* is *root* or lies inside it.
def path_within?(path, root)
  path == root || path.start_with?("#{root}/")
end

# Returns {path => contents} for the files of *list_of_components* and
# LICENSE at *commit*, read from the tar stream of `git archive`. A file
# one component leaves out stays when another listed component takes it.
def files_at(commit, list_of_components)
  list_of_paths = list_of_components.flat_map { |component| LIST_OF_PATHS_BY_COMPONENT.fetch(component) }.uniq
  archive = run_git("archive", "--format=tar", commit, *list_of_paths, "LICENSE")
  files = {}
  Gem::Package::TarReader.new(StringIO.new(archive)) do |tar|
    tar.each { |entry| files[entry.full_name] = entry.read if entry.file? }
  end
  files.reject do |path, _|
    list_of_takers = list_of_components.select do |component|
      LIST_OF_PATHS_BY_COMPONENT.fetch(component).any? { |root| path_within?(path, root) }
    end
    !list_of_takers.empty? && list_of_takers.all? do |component|
      LIST_OF_EXCLUDED_PATHS_BY_COMPONENT.fetch(component, []).include?(path)
    end
  end
end

# The Crystal compiler whose formatter lays out the renamed sources:
# MICA_CRYSTAL when set, else crystal-alpha (the house toolchain), else
# crystal, whichever answers `--version` first.
def crystal_command
  @crystal_command ||= begin
    list_of_candidates = [ENV["MICA_CRYSTAL"], "crystal-alpha", "crystal"].compact.reject(&:empty?)
    found = list_of_candidates.find do |candidate|
      _output, status = Open3.capture2e(candidate, "--version")
      status.success?
    rescue SystemCallError
      false
    end
    found || fail_with("no Crystal compiler to format the copy: install crystal or set MICA_CRYSTAL")
  end
end

# The formatter as the manifest records it: the command's name and the
# first line of its `--version`. Formatters of different versions can lay
# out the same source differently, so a re-run must use the recorded one.
def formatter_identity
  @formatter_identity ||= begin
    output, _status = Open3.capture2e(crystal_command, "--version")
    { "command" => File.basename(crystal_command), "version" => output.lines.first.to_s.strip }
  end
end

# Fails when *destination* holds a copy laid out by another formatter,
# unless the caller allows the change.
def check_formatter(destination, allow_change)
  manifest_path = File.join(destination, MANIFEST_NAME)
  return unless File.file?(manifest_path)

  recorded = JSON.parse(File.read(manifest_path))["formatter"]
  return if recorded.nil? || recorded == formatter_identity || allow_change

  fail_with("the copy in #{destination} was formatted by #{recorded["command"]} (#{recorded["version"]}), " \
            "this run would use #{formatter_identity["command"]} (#{formatter_identity["version"]}): set MICA_CRYSTAL " \
            "to the recorded compiler, or pass --allow-formatter-change")
end

# Returns *source* as `crystal tool format` lays it out. The namespace
# rename lengthens lines, which moves aligned `# =>` comments, so the copy
# is formatted before it is pinned and passes the carrier's format check.
def formatted(source, path)
  output, errors, status = Open3.capture3(crystal_command, "tool", "format", "-", stdin_data: source)
  fail_with("crystal tool format failed on #{path}: #{errors}") unless status.success?
  output
end

# Moves every constant of the source under *namespace*.
def under_namespace(source, namespace)
  source
    .gsub(/^module Mica$/, "module #{namespace}::Mica")
    .gsub(/(?<![\w:])Mica::/, "#{namespace}::Mica::")
end

def sha256_of(bytes)
  Digest::SHA256.hexdigest(bytes)
end

def vendor(commit, list_of_components, namespace, destination, allow_formatter_change: false)
  check_formatter(destination, allow_formatter_change)
  component = list_of_components.join(",")
  full_commit = run_git("rev-parse", "--verify", "#{commit}^{commit}").strip
  files = files_at(full_commit, list_of_components)
  list_of_components.flat_map { |each_component| LIST_OF_ENTRY_FILES_BY_COMPONENT.fetch(each_component) }.uniq.each do |entry_file|
    fail_with("commit #{full_commit} holds no #{entry_file}") unless files.key?(entry_file)
  end

  FileUtils.rm_rf(File.join(destination, "mica"))
  FileUtils.rm_f([File.join(destination, MANIFEST_NAME), File.join(destination, LICENSE_NAME)])
  FileUtils.mkdir_p(destination)

  list_of_files = []
  files.sort.each do |path, contents|
    if path == "LICENSE"
      relative_path = LICENSE_NAME
      written = contents
    else
      relative_path = path.delete_prefix("src/")
      # Data files (the Brotli dictionary) are copied byte for byte.
      written = path.end_with?(".cr") ? formatted(under_namespace(contents, namespace), path) : contents
    end
    target = File.join(destination, relative_path)
    FileUtils.mkdir_p(File.dirname(target))
    File.binwrite(target, written)
    list_of_files << { "path" => relative_path, "sha256" => sha256_of(written), "source_sha256" => sha256_of(contents) }
  end

  manifest = {
    "source" => SOURCE_REPOSITORY,
    "commit" => full_commit,
    "component" => component,
    "namespace" => "#{namespace}::Mica",
    "made_by" => "scripts/vendor_into.rb",
    "formatter" => formatter_identity,
    "note" => "A pinned copy. Change Mica in its own repository, then run the script again; edits made here fail the check.",
    "list_of_files" => list_of_files,
  }
  File.write(File.join(destination, MANIFEST_NAME), JSON.pretty_generate(manifest) + "\n")
  puts "vendored #{list_of_files.size} files (#{component}) from #{full_commit} into #{destination} as #{namespace}::Mica"
end

def check(destination)
  manifest_path = File.join(destination, MANIFEST_NAME)
  fail_with("#{manifest_path} is missing") unless File.file?(manifest_path)

  manifest = JSON.parse(File.read(manifest_path))
  list_of_paths = manifest.fetch("list_of_files").map { |entry| entry.fetch("path") }
  manifest.fetch("list_of_files").each do |entry|
    target = File.join(destination, entry.fetch("path"))
    fail_with("#{target} is missing") unless File.file?(target)
    observed = sha256_of(File.binread(target))
    next if observed == entry.fetch("sha256")

    fail_with("#{target} does not match its pin: sha256 is #{observed}, the manifest pins #{entry.fetch("sha256")}")
  end

  list_of_present = Dir.glob("mica/**/*", base: destination).select { |path| File.file?(File.join(destination, path)) }
  list_of_extra = list_of_present - list_of_paths
  fail_with("files with no pin: #{list_of_extra.join(", ")}") unless list_of_extra.empty?

  puts "#{list_of_paths.size} files match #{manifest.fetch("commit")} (#{manifest.fetch("namespace")}, #{manifest.fetch("component")})"
end

options = {}
OptionParser.new do |parser|
  parser.on("--commit COMMIT") { |value| options[:commit] = value }
  parser.on("--component COMPONENT") { |value| options[:component] = value }
  parser.on("--namespace NAMESPACE") { |value| options[:namespace] = value }
  parser.on("--destination DIRECTORY") { |value| options[:destination] = value }
  parser.on("--check") { options[:check] = true }
  parser.on("--allow-formatter-change") { options[:allow_formatter_change] = true }
end.parse!

destination = options[:destination] || fail_with("--destination is required")
destination = File.expand_path(destination)

if options[:check]
  check(destination)
else
  commit = options[:commit] || fail_with("--commit is required: the copy is pinned to one commit")
  component = options[:component] || fail_with("--component is required: one of #{LIST_OF_PATHS_BY_COMPONENT.keys.join(", ")}")
  list_of_components = component.split(",").map(&:strip).reject(&:empty?).uniq
  fail_with("--component names no component") if list_of_components.empty?
  list_of_components.each do |each_component|
    next if LIST_OF_PATHS_BY_COMPONENT.key?(each_component)

    fail_with("#{each_component} is not a component: use one of #{LIST_OF_PATHS_BY_COMPONENT.keys.join(", ")}")
  end
  namespace = options[:namespace] || fail_with("--namespace is required")
  fail_with("#{namespace} is not a constant path such as Amber or Amber::Support") unless namespace.match?(NAMESPACE_PATTERN)
  vendor(commit, list_of_components, namespace, destination, allow_formatter_change: options.fetch(:allow_formatter_change, false))
end
