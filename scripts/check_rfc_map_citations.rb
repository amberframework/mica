#!/usr/bin/ruby
# frozen_string_literal: true

# ruby scripts/check_rfc_map_citations.rb [MAP] [ROOT]
#
# Checks that every file citation in docs/rfc-map.md still resolves.
# A source citation names a file and a method, type or constant in it:
# `src/mica/http2/connection.cr#send_headers`. A bare path cites a whole
# file (or a directory ending in `/`, or a glob that must match a file).
# Line numbers are refused in every form (`src/x.cr:120-140`, a short
# `x.cr:120`, or a `:120` after another citation): they drift with every
# change above them, and a checker cannot tell which code they meant.
#
# Exits 0 when every citation resolves, and 1 naming each row whose
# citation does not: a file that is gone, a name the file no longer
# defines, or a line-number citation.
class CheckRfcMapCitations
  ROOTS = %w[src spec scripts conformance bench fuzz].freeze
  CITATION = %r{`((?:#{ROOTS.join('|')})/[^`\s]*)`}.freeze
  LINE_FORM = /\A[^#:]+:\d+(?:-\d+)?(?:,\d+(?:-\d+)?)*\z/.freeze
  LINES = '\d+(?:-\d+)?(?:,\d+(?:-\d+)?)*'
  # Line numbers in any other form: a short path (`inflater.cr:964-966`,
  # bare or backticked) or a backticked `:79` that continues the citation
  # before it.
  OTHER_LINE_CITATION = %r{`:#{LINES}`|(?<![\w/.-])[\w/.-]*\.cr:#{LINES}}.freeze

  # The declarations a `path#name` citation may name, each capturing the
  # name. A `def self.{{ ... }}` a macro writes names nothing here.
  DECLARATIONS = [
    /^\s*(?:private |protected )?(?:abstract )?(?:def|macro) (?:self\.)?(?!self\.)([a-z_]\w*[?!=]?|[+\-*\/<=>!%&|^~\[\]]+)/,
    /^\s*(?:private )?(?:abstract )?(?:class|struct|module|enum|lib|annotation) (?:[A-Z]\w*::)*([A-Z]\w*)/,
    /^\s*(?:private )?(?:record|alias) ([A-Z]\w*)/,
    /^\s*(?:private )?([A-Z][A-Z0-9_]*)\s*=/,
    /^\s*(?:class_)?(?:getter|property|setter)[?!]? ([a-z_]\w*)/,
    /^\s*fun ([a-z_]\w*)/
  ].freeze

  LINE_REASON = 'cites line numbers, which drift as code moves; cite the file and a method, type or constant (path#name)'

  Problem = Struct.new(:map_name, :line_number, :feature, :citation, :reason) do
    def to_s
      "#{map_name}:#{line_number}: row \"#{feature}\": `#{citation}`: #{reason}"
    end
  end

  attr_reader :citation_count

  def initialize(map_path, root)
    @map_path = map_path
    @root = root
    @names_by_path = {}
    @citation_count = 0
  end

  # Returns a Problem for every citation that does not resolve.
  def problems
    list_of_problems = []
    File.readlines(@map_path, encoding: 'UTF-8').each_with_index do |line, index|
      list_of_spans = []
      line.to_enum(:scan, CITATION).each do
        match = Regexp.last_match
        list_of_spans << (match.begin(0)...match.end(0))
        @citation_count += 1
        reason = reason_for(match[1])
        list_of_problems << Problem.new(map_name, index + 1, feature_of(line), match[1], reason) if reason
      end
      line.to_enum(:scan, OTHER_LINE_CITATION).each do
        match = Regexp.last_match
        next if list_of_spans.any? { |span| span.cover?(match.begin(0)) }

        @citation_count += 1
        list_of_problems << Problem.new(map_name, index + 1, feature_of(line), match[0].delete('`'), LINE_REASON)
      end
    end
    list_of_problems
  end

  # The map's path as the problems name it: relative to the root when
  # it is inside it.
  def map_name
    prefix = File.join(File.expand_path(@root), '')
    full_path = File.expand_path(@map_path)
    full_path.start_with?(prefix) ? full_path.delete_prefix(prefix) : @map_path
  end

  private

  # The first cell of a table row, or the start of a prose line.
  def feature_of(line)
    text = line.start_with?('|') ? line.split('|')[1].to_s : line
    text.strip[0, 80]
  end

  def reason_for(citation)
    return LINE_REASON if LINE_FORM.match?(citation)

    path, name = citation.split('#', 2)
    full_path = File.join(@root, path)
    if path.include?('*')
      return Dir.glob(full_path).empty? ? 'the pattern matches no file' : nil
    end
    return 'no such file' unless path.end_with?('/') ? Dir.exist?(full_path) : File.file?(full_path)
    return nil if name.nil?
    return 'names nothing after #' if name.empty?
    return nil if names_in(path).include?(name)

    "#{path} defines no method, type or constant named #{name}"
  end

  def names_in(path)
    @names_by_path[path] ||= File.readlines(File.join(@root, path), encoding: 'UTF-8').each_with_object({}) do |line, names|
      DECLARATIONS.each do |declaration|
        match = declaration.match(line)
        if match
          names[match[1]] = true
          break
        end
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  root = ARGV[1] || File.expand_path('..', __dir__)
  map_path = ARGV[0] || File.join(root, 'docs/rfc-map.md')
  checker = CheckRfcMapCitations.new(map_path, root)
  list_of_problems = checker.problems
  if list_of_problems.empty?
    puts "#{checker.citation_count} citations in #{checker.map_name} resolve"
    exit 0
  end
  list_of_problems.each { |problem| warn problem }
  warn "#{list_of_problems.size} of #{checker.citation_count} citations in #{checker.map_name} do not resolve"
  exit 1
end
