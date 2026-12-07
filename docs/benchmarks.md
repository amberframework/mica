# Benchmarks

Mica has three benchmark harnesses:

- **XML** (`bench/run.sh`): Mica::XML against libxml2. See the README,
  "Benchmarks".
- **Regex** (`bench/regex/`): Mica::Regex against PCRE2 as Crystal uses it
  today. This page covers it.
- **Inflate** (`bench/deflate/`): Mica's raw DEFLATE, zlib and gzip
  decoders against the system zlib. See "Inflate" at the end of this page.

## The bar

Mica::Regex must perform equal to or better than PCRE2 **as Crystal uses it
today**: stdlib `Regex`, PCRE2 with JIT on (Seth, 2026-11-18). Every search
must also be bounded by a work budget and a deadline, so a complex pattern
on a large input cannot run unbounded. The harness measures both.

## Run it against a Mica branch (one command)

```sh
bench/regex/run.sh --mica-ref origin/feature/regex-r2
```

This fetches and verifies the rebar corpus, checks the ref out into a
detached worktree under `bench/data/regex/`, builds every program with
`--release` (the Mica runner against that worktree's `src/`), runs all three
corpora in all three engines, and prints the path of the report
(`bench/data/regex/runs/<UTC time>/REPORT.md`, with `report.json`,
`results.jsonl` and `run.json` beside it).

Without `--mica-ref` it measures this checkout's `src/`. Other options:

| Option | Effect |
|---|---|
| `--engines pcre2-jit,pcre2-interpreter,mica` | engines to run; `pcre2-jit` (the baseline) is required |
| `--corpora rebar,amber,redos` | corpora to run |
| `--out DIR` | where results and the report go |
| `--quick` | Amber haystacks up to 1 MiB, 5 samples, 0.3 s phases |
| `--title TEXT` | report title |
| `-- --only redos/` | anything after `--` goes to the driver (`--only TEXT` filters case ids; `--case-timeout`, `--redos-timeout`, `--max-samples`, `--min-samples`, `--phase-seconds`, `--max-amber-bytes`) |

Requirements: `crystal-alpha`, `/usr/bin/ruby`, `git`, and libpcre2-8
(already required by Crystal's stdlib `Regex`). The rebar download is about
43 MB; extracted haystacks take about 120 MB under `bench/data/` (git
ignores it). The harness's own specs:

```sh
crystal-alpha spec bench/regex/spec
# with release runners built (bench/regex/run.sh builds them into bench/bin/regex):
REGEX_BENCH_RUNNERS=bench/bin/regex crystal-alpha spec bench/regex/spec/first_case_process_cold_spec.cr
```

The second command proves that the first case a runner binary meets gets
the process-cold time it measures standalone: over 9 interleaved rounds it
pairs a run of rebar's `captures/contiguous-letters` on a never-touched
copy of the runners with a run on a copy that has run it before, and
requires the 99% paired-bootstrap interval of their ratio to contain 1. As
a control it shows that, without the page-in, a never-touched Mica runner
is still slow on its first case. The samples go to
`bench/data/regex/spec-runs/<id>/first_case_process_cold.json`.

## Engines

Each engine is its own program, and every case runs in a fresh process of
it, one process at a time, so linkage and memory stay separate.

Cases run in an order shuffled by a seed (random unless `--seed N` is
given, and recorded in `run.json` and the report), and the engines run in
a shuffled order per case, so no case is always the first one a runner
binary meets. Each ReDoS family keeps its sizes ascending, so a timeout
still skips the larger sizes. The report lists cases in corpus order.

Every timed runner process starts right after an untimed `--page-in`
process of the same binary: it reads one byte of every file-backed page of
the runner and of each library it loaded from outside the system's shared
cache, and does no regex work. The first process to touch a page of a
freshly built binary pays to bring it into the page cache and, on macOS, to
check it against the code signature; that cost is paid once per binary, and
before this pass it landed inside the process-cold time of whichever case
ran first (rebar `captures/contiguous-letters`: Mica 986 us as the first case
against 84 us once paged in).

| Engine | Program | What it is |
|---|---|---|
| `pcre2-jit` | `bench/regex/pcre2_jit_runner.cr` | The baseline. Stdlib `Regex` exactly as a Crystal program uses it: `Regex.new` (UTF, UCP, DUPNAMES, then JIT compile), `match_at_byte_index` with a `MatchData` per match, `NO_UTF_CHECK` after the first search over a haystack (as `String#scan` does), groups read with `MatchData#[]?`. |
| `pcre2-interpreter` | `bench/regex/pcre2_interpreter_runner.cr` | PCRE2's interpreter through a direct binding in the harness only: `pcre2_compile_8` with the same options and no JIT compile, so compile and cold-search times are the interpreter's own; `pcre2_match_8` with one reused match-data block. |
| `mica` | `bench/regex/mica_runner.cr` | Mica::Regex through `bench/regex/src/regex_bench/engines/mica_engine.cr`. It references no stdlib `Regex`, so the program links no PCRE2. |
| `mica-static` | `bench/regex/mica_static_runner.cr` | `Mica::Regex.static` (docs/regex.md, "Static patterns"): every corpus pattern is compiled while the runner builds (`bench/regex/scripts/write_static_patterns.rb` writes the table; `run.sh` does both when `--engines` names it). Its "compile" is a lookup in the runner's index plus the first read of the pattern's constant; the index (the harness's own, which an application does not have) is built before any case is timed. Searches use the same limits and deadlines as `mica`. A pattern outside the static limits reports `unsupported` (outside the static limits), so the row holds static searches only. Not in the default `--engines`. |

The Mica adapter is written against the native API in the design
(followup-17 section 6.2.6): `Mica::Regex.compile(pattern, dialect:,
compile_limits:)` and `regex.search(haystack, offset, limits:, deadline:)`.
Until `Mica::Regex.compile` exists on the branch being measured, the adapter
compiles to a pending stand-in and every Mica case reports `pending`. If
the engine lands with a different signature, `mica_engine.cr` is the one
file to change. Throughput cases search with `SearchLimits::TRUSTED_INPUT`;
ReDoS cases with `SearchLimits::REQUEST` and the case's deadline.

## Corpora

**rebar**: the benchmark definitions of
[rebar](https://github.com/BurntSushi/rebar) at the commit pinned in
`bench/regex/corpus/rebar_source.json`. `bench/regex/scripts/rebar_corpus.rb`
(system `/usr/bin/ruby`, standard library only) downloads the tarball,
verifies it against the recorded sha256 (a mismatch deletes the download and
fails), extracts `benchmarks/` and converts the TOML definitions to
`bench/data/regex/rebar-<commit>/rebar.json`. That JSON is generated from
the verified tarball on every run, not committed: it is a pure function of
the pinned tarball, and rebar's fixtures include credential-shaped test
strings that stay out of this repository. A
benchmark is kept when rebar runs `pcre2/jit` on it, its model is one the
harness implements (all but `regex-redux`), and it has one pattern; the
excluded ones are listed in the JSON with the reason. To move the pin, edit
`rebar_source.json` (commit, URL, sha256 and size) and run
`/usr/bin/ruby bench/regex/scripts/rebar_corpus.rb`.

rebar's expected counts assume PCRE2 without UTF/UCP when a benchmark turns
Unicode off. Crystal always compiles with UTF and UCP, so the baseline's own
count is the reference every engine must match; the report lists the cases
where it differs from rebar's.

**Amber** (`bench/regex/corpus/amber.json`): 26 patterns taken from Amber
V2, Grant and amber_cli source (each entry cites file and line): route
constraints, the Grant email and URL validators, Markdown inline and block
rules, Crystal backtrace frames, Grant's SQL normalizers, CSV and Accept
separators, identifier and template rules. Each runs over a generated
haystack of 1 KiB, 64 KiB, 1 MiB and 100 MiB. The generators
(`haystack_generator.cr`) are deterministic, and each result records the
haystack's FNV-1a checksum. Each engine process builds its haystack in memory, so the
100 MiB haystacks never touch the disk.

**ReDoS** (`bench/regex/corpus/redos.json`): 13 families, including every
n-family in followup-17 section 6.8 (`(a+)+$`, `(a|a)*b`, `(a|aa)*c`,
`(x+x+)+y`, `(.*a){20}`, `^(\w+\s?)*$`, the OWASP email pattern, the
Cloudflare 2019 and Stack Overflow 2016 patterns) plus alternation blowups
and a long non-matching input. Each runs one search over
`prepend + unit * n + append` for n from 16 to 1,048,576 under a 1 s
deadline. A PCRE2 run records its time or the limit it stopped on
(`pcre2-match-limit`, `pcre2-jit-stack-limit`, ...); the driver stops a
process after 10 s and skips the larger sizes of that family.

## What is measured

Per case and engine:

- **compile**: compile alone;
- **cold first search**: compile plus one search, a new compiled pattern
  each sample, in a process that has already run the case once;
- **process-cold**: compile plus the first search as the first regex work
  of a fresh runner process: `--process-cold-samples` (default 5, 3 with
  `--quick`) fresh `--process-cold` processes per case and engine, each
  doing nothing else, in rounds that alternate the engines; the median is
  reported and every sample is kept in `results.jsonl`
  (`list_of_process_cold_seconds`). The runner builds the haystack, then
  runs a full collection outside the clock, so the window opens with the
  collector at rest: the garbage the haystack builder leaves is the
  harness's, and the collection it is owed (about 150 us in any Crystal
  process) would otherwise land inside the window of whichever engine
  allocates on the GC heap first. PCRE2 allocates with `malloc`, so it
  never did; a collection the engine's own allocation causes is still
  timed;
- **warm search**: one full iteration of the case's model (rebar's
  `count`, `count-spans`, `count-captures`, `grep`, `grep-captures`, or
  `first-match` for ReDoS) with a compiled pattern;
- every timed cold and warm search gets its own String, equal to the
  haystack but a separate object, as a web app gets a new String with
  every request. The copies for a batch are made before its clock starts
  (`HaystackCopies`), so the copy is not timed, for every engine alike;
  a batch whose copies would pass 256 MiB rotates through as many as fit,
  never fewer than two, so consecutive searches still differ. An engine
  that remembers the last String it validated by identity therefore pays
  validation on every search, as PCRE2 does on a first search;
- **peak memory**: the process's peak RSS, and the part above the RSS
  right after the haystack was built.

Method: one verified iteration (its count must equal the baseline's), up to
3 warm-up iterations within 0.5 s, then samples until 11, or until 1 s has
passed with at least 3. An iteration slower than 2 s is sampled once.
An operation shorter than 10 us (a few ticks of the 41.67 ns Apple Silicon
clock) is timed in calibrated batches, by the same code for every engine:
the batch doubles until two timed loops of it in a row each take at
least 10 us, then each sample times one batch and divides by the batch
size; when the median sample still fell short of 10 us, the batch
doubles and the phase is sampled again. Longer operations are timed one
at a time, as before. Each metric records its
batch as `iterations_per_sample` in `results.jsonl`, and the slower-cases
table shows the primary metric's batch for both engines. The
report gives the median, p25/p75 and min/max; ratios use medians, and group
summaries are geometric means of ratios over eligible cases (both engines
finished and their counts agree), each shown with the geometric means of
both engines' medians behind it. `run.json` records the machine, the
toolchain, the commits and the settings.

## The report

`REPORT.md` and `report.json` hold:

1. engine status counts and the headline geometric means;
2. per group: cases, eligible cases, and the geometric-mean ratio to
   `pcre2-jit` for warm search, compile, cold first search and
   process-cold, each with its absolute times;
3. every case where Mica is slower than PCRE2-JIT, with the margin;
4. the ReDoS table (family by n, every engine);
5. the deadline and budget suite: for each engine and ReDoS family, whether
   every search returned a result or a named limit error within the
   deadline, and the log-log slope of time over n (sizes n >= 1024 that
   completed; at most 1.3 counts as linear). The gate is Mica's; PCRE2 rows
   are the contrast;
6. method, machine and toolchain;
7. cases outside the comparison (unsupported, rebar count differences);
8. every case, with the baseline's times and spread and each engine's
   ratio.

## GC-free study tools (`bench/regex/gc_study/`)

The tools behind the GC-free study (what the collector costs the runtime
engine, and what `Mica::Regex.static` gains), kept for re-measuring:

- `measure_allocations.cr` counts the heap allocations (calls and bytes)
  of a compile, a process's first search and a warm search for every
  corpus case, times each warm workload with the collector on and off
  (interleaved), and records each pattern's table shapes.
  `summarize_allocations.rb` turns its JSON lines into per-group tables.
- `allocation_cost.cr` measures one `GC.malloc` at the sizes searches use.
- `run_study.sh OUT_DIR [CASE_LIST]` builds the PCRE2-JIT, Mica and
  Mica-static runners with `--release` and runs the cases a list names
  (`case_list.txt`: the Amber corpus and the rebar cases whose haystack is
  at most 4 KiB), and `compare_engines.rb` compares the three engines per
  group. `run.sh --engines pcre2-jit,mica,mica-static` measures every case.
- `static_differential.cr` checks the static path against the runtime
  engine and PCRE2 on the Amber patterns and a generated sample
  (`list_differential_patterns.cr`, `write_differential_patterns.rb`) over
  generated Amber haystacks, and sums the heap bytes the static searches
  allocate. `spec/regex/static_corpus_differential_spec.cr` is the
  differential the spec suite runs on every corpus pattern.
- `build_cost.rb OUT_DIR` measures the build-time program per corpus
  pattern and the build of a small application with and without static
  patterns, and the size of each binary.

## Inflate (`bench/deflate/`)

Mica's Inflate decoders (`Mica::Deflate`, `Mica::Zlib`, `Mica::Gzip`)
against the system zlib. The bar is a speed of at least 1.0x zlib's on
every case, one-shot and streaming, with zlib allocating its output buffer
per decode as Mica's one-shot API does; the report lists every case below
it.

**Measured** (2026-11-22, Apple M1 Max, zlib 1.2.12, 93 cases, 8 to 12
interleaved rounds on a shared machine with a 1-minute load average
between 26 and 152):

| | Geometric mean, Mica / zlib (95% interval) | Cases at or above 1.0x | Cases whose whole interval is at or above 1.0x |
|---|---|---|---|
| One-shot | 1.023 (1.016 to 1.029) | 54 of 93 | 27 of 93 |
| Streaming, 64 KiB buffers | 1.082 (1.075 to 1.090) | 84 of 93 | 70 of 93 |

The Z1 run of 2026-11-21 measured 0.691 one-shot and 0.548 streaming. The
bar is met at the geometric mean and not on every case. The one-shot cases
furthest below it are 0.79 to 0.92: `ptt5`, the 64 KiB and 1 MiB JSON
bodies, the 1 MiB HTML body and `kennedy.xls`. For an output over 160 KiB
zlib's engine is handed the output size and Mica's decoder is not; and in
a process that only decodes 0.5 to 1 MiB outputs, the collector ran once
per decode for Mica against once every two or three decodes for zlib at
the same bytes allocated. With a 256 MiB initial heap for both engines the
one-shot geometric mean over the Canterbury and HTTP cases is 1.094 and
the lowest case 0.91. The same cases built with a newer compiler measured
1.041 one-shot and 1.063 streaming at the geometric mean, with the 64 KiB
JSON body at 1.29 to 1.49 one-shot and the 1 MiB JSON body at 0.84 to 0.87.

```sh
bench/deflate/run.sh            # every corpus; 8 rounds, 16 where an interval reaches 0.5x or 1.0x
bench/deflate/run.sh --quick    # Canterbury and the HTTP bodies, 3 rounds, for iteration
```

One command fetches and verifies the corpus, builds the three runners with
`--release`, runs the rounds and prints the path of the report
(`bench/data/deflate/runs/<UTC time>/REPORT.md`, with `results.json`,
`run.json`, `samples.jsonl`, `memory.jsonl` and `run.log` beside it).
Other options: `--out DIR` (a run directory is resumable: samples it
already holds are kept, so a long run can be done in pieces),
`--engines LIST`, `--corpora canterbury,silesia,http`, and anything after
`--` goes to the driver (`--only silesia/mozilla` filters case ids,
`--rounds`, `--max-rounds`, `--samples`, `--skip-memory`, `--timeout`).
Requirements: `crystal-alpha`, `/usr/bin/ruby` and macOS's `/usr/bin/time`,
`otool` and `dyld_info`. The downloads take 69 MB and the extracted and
compressed files about 500 MB under `bench/data/deflate/` (git ignores
it).

**Corpus** (`bench/deflate/corpus.tsv`, every row pinned by sha256 with
the source of the hash): the Canterbury corpus (11 files) and the Silesia
corpus (12 files, 212 MB), downloaded by
`bench/deflate/scripts/fetch_corpus.rb`, which deletes a download whose
sha256 differs and fails; and seven real HTTP response bodies committed
under `bench/deflate/corpus/http/` (HTML at about 1 KiB, 16 KiB, 64 KiB
and 1 MiB, JSON at about 1 KiB, 16 KiB and 64 KiB; `parts.tsv` lists each
URL and capture date, and `scripts/capture_http_bodies.rb` is how they
were captured). Each file is compressed once by the system zlib at level 6
as gzip, zlib and raw DEFLATE, so a case is a file in one format: 90
cases. (The Z1 run of 2026-11-21 also measured a 1 MiB JSON body of
joined Amber issue pages, 93 cases in all; it is not committed because
the issue bodies quote git commit hashes that the pre-commit secret
scanner reads as keys.)

**Engines**, each measured in its own release-built process, one process
at a time:

| Engine | Program | What it is |
|---|---|---|
| `zlib-oneshot-fresh` | `bench/deflate/zlib_runner.cr` | The baseline of the gate. System zlib through the harness's own `lib` binding: one `inflate(Z_FINISH)` into an output buffer of the known size, allocated untouched from the collector for every decode, as Mica's one-shot API allocates the `Bytes` it returns. |
| `zlib-oneshot-reused` | `bench/deflate/zlib_runner.cr` | zlib's best case: the same call into one buffer allocated when the process starts and reused by every decode. |
| `zlib-stream` | `bench/deflate/zlib_runner.cr` | The same binding with 64 KiB input and output buffers. |
| `mica-oneshot` | `bench/deflate/mica_runner.cr` | `Mica::Gzip.decode`, `Mica::Zlib.decode`, `Mica::Deflate.decode` with `DecodeLimits::TRUSTED_ASSET` and no timeout. The program links no libz. |
| `mica-stream` | `bench/deflate/mica_runner.cr` | `Mica::Gzip::Reader` and its siblings, read through a 64 KiB slice. |
| `stdlib-reader` | `bench/deflate/stdlib_runner.cr` | Crystal's `Compress::Gzip::Reader` and siblings, read through a 64 KiB slice. A context row. |

**Method.** A process does one warm-up decode and 11 timed samples, and
reports the median and the minimum as milliseconds and as MB (1,000,000
bytes) of decoded output per second; a decode under 10 ms is timed in
batches. Every sample's output is hashed after its clock stops and must
equal the original file's sha256, or the runner exits non-zero. Rounds
interleave the engines (Mica before its zlib pair in even rounds, the
reverse order in odd ones) and record the load average, because the ratio of two engines
measured back to back holds up on a busy machine where absolute times do
not. The Mica/zlib speed ratio of a case is the geometric mean of its
per-round ratios, with a 95% paired-bootstrap interval over the rounds
(10,000 resamples, fixed seed); the headline is the geometric mean over
the cases. Peak memory is the maximum resident set size of a separate
process doing one decode (`/usr/bin/time -l`). `run.json` records the
macOS build, the CPU, the `crystal-alpha` version and the zlib identity
(`zlibVersion()`, the sha256 of the SDK's `libz.tbd`, and the `dyld_info`
UUID of `/usr/lib/libz.1.dylib`).

**The report** lists the gate result and the gap, geometric means per
corpus and format, every case where Mica is slower than zlib with its
margin, every case's absolute numbers for both engines with the ratio and
interval, peak memory, the load averages, and the method and machine.

### Z3 run: every case

Run at `8c1f61e` on 2026-11-22: an M1 Max with macOS's zlib 1.2.12, four
engines (`mica-oneshot`, `zlib-oneshot-fresh`, `mica-stream`,
`zlib-stream`), 8 rounds and 16 for every case whose interval reached
1.0, one runner process at a time. The machine was shared: the 1-minute
load average ran from 20.5 to 104 (median 30) on 10 cores. The Silesia
archive host was unreachable, so each extracted file was checked against
its sha256 in `corpus.tsv` and the driver was called directly; the
uncommitted `json_1m.json` body was added for its three cases at the
sha256 the encoder driver pins.

- One-shot: 1.09× as fast as zlib [1.08, 1.09]; 74 of 93 cases at or
  above zlib.
- Streaming: 1.12× as fast as zlib [1.11, 1.12]; 92 of 93 cases at or
  above zlib.

Each cell reads "N× as fast" or "N× slower" than zlib; the interval is
the 95% paired-bootstrap interval of the speed ratio (zlib time over Mica
time), so above 1.0 Mica is faster.

| case | one-shot | 95% interval | streaming | 95% interval |
|---|---|---|---|---|
| http/json_1m.json:deflate | 1.21× slower | [0.78, 0.88] | 1.09× as fast | [1.08, 1.10] |
| http/json_1m.json:zlib | 1.17× slower | [0.78, 0.93] | 1.08× as fast | [1.04, 1.14] |
| http/html_1m.html:zlib | 1.14× slower | [0.83, 0.94] | 1.10× as fast | [1.08, 1.13] |
| canterbury/kennedy.xls:zlib | 1.13× slower | [0.88, 0.90] | 1.02× as fast | [1.00, 1.03] |
| http/html_1m.html:gzip | 1.12× slower | [0.81, 0.98] | 1.11× as fast | [1.08, 1.15] |
| canterbury/cp.html:gzip | 1.12× slower | [0.88, 0.91] | 1.06× as fast | [1.05, 1.07] |
| canterbury/cp.html:zlib | 1.10× slower | [0.88, 0.95] | 1.07× as fast | [1.06, 1.09] |
| http/html_1m.html:deflate | 1.09× slower | [0.83, 0.98] | 1.10× as fast | [1.05, 1.14] |
| canterbury/kennedy.xls:gzip | 1.08× slower | [0.90, 0.96] | 1.03× as fast | [1.02, 1.04] |
| canterbury/cp.html:deflate | 1.08× slower | [0.85, 1.02] | 1.13× as fast | [1.08, 1.20] |
| http/json_1m.json:gzip | 1.08× slower | [0.86, 1.00] | 1.09× as fast | [1.07, 1.14] |
| canterbury/ptt5:zlib | 1.05× slower | [0.88, 1.04] | 1.10× as fast | [1.06, 1.15] |
| canterbury/kennedy.xls:deflate | 1.04× slower | [0.93, 0.99] | 1.08× as fast | [1.04, 1.14] |
| canterbury/ptt5:gzip | 1.03× slower | [0.90, 1.03] | 1.10× as fast | [1.07, 1.12] |
| silesia/nci:zlib | 1.03× slower | [0.93, 1.00] | 1.10× as fast | [1.06, 1.16] |
| silesia/xml:gzip | 1.02× slower | [0.92, 1.04] | 1.10× as fast | [1.06, 1.13] |
| canterbury/asyoulik.txt:zlib | 1.02× slower | [0.96, 1.00] | 1.01× as fast | [0.94, 1.08] |
| canterbury/plrabn12.txt:deflate | 1.01× slower | [0.92, 1.04] | 1.15× as fast | [1.13, 1.17] |
| canterbury/ptt5:deflate | 1.01× slower | [0.94, 1.04] | 1.11× as fast | [1.05, 1.15] |
| silesia/sao:deflate | 1.01× as fast | [0.95, 1.05] | 1.09× as fast | [1.05, 1.13] |
| silesia/x-ray:gzip | 1.01× as fast | [0.99, 1.03] | 1.02× as fast | [0.99, 1.05] |
| silesia/mr:deflate | 1.01× as fast | [0.97, 1.06] | 1.14× as fast | [1.08, 1.21] |
| silesia/osdb:deflate | 1.01× as fast | [0.95, 1.08] | 1.13× as fast | [1.09, 1.19] |
| silesia/nci:gzip | 1.02× as fast | [1.01, 1.03] | 1.11× as fast | [1.09, 1.14] |
| canterbury/alice29.txt:zlib | 1.02× as fast | [0.98, 1.06] | 1.06× as fast | [1.02, 1.11] |
| silesia/x-ray:deflate | 1.02× as fast | [0.99, 1.06] | 1.03× as fast | [0.99, 1.07] |
| silesia/osdb:gzip | 1.03× as fast | [0.97, 1.10] | 1.05× as fast | [0.99, 1.10] |
| silesia/x-ray:zlib | 1.03× as fast | [1.01, 1.06] | 1.04× as fast | [1.03, 1.04] |
| canterbury/asyoulik.txt:deflate | 1.03× as fast | [1.01, 1.05] | 1.08× as fast | [1.07, 1.09] |
| silesia/xml:deflate | 1.03× as fast | [0.99, 1.07] | 1.20× as fast | [1.15, 1.25] |
| canterbury/alice29.txt:gzip | 1.03× as fast | [1.02, 1.05] | 1.10× as fast | [1.09, 1.11] |
| silesia/xml:zlib | 1.03× as fast | [1.00, 1.07] | 1.16× as fast | [1.10, 1.26] |
| silesia/mozilla:zlib | 1.03× as fast | [1.01, 1.05] | 1.08× as fast | [1.07, 1.09] |
| silesia/osdb:zlib | 1.04× as fast | [1.00, 1.08] | 1.07× as fast | [1.02, 1.13] |
| silesia/sao:gzip | 1.04× as fast | [1.01, 1.06] | 1.07× as fast | [1.06, 1.07] |
| silesia/ooffice:deflate | 1.04× as fast | [1.03, 1.05] | 1.08× as fast | [1.06, 1.10] |
| canterbury/alice29.txt:deflate | 1.04× as fast | [1.03, 1.05] | 1.11× as fast | [1.09, 1.13] |
| silesia/dickens:zlib | 1.04× as fast | [1.01, 1.08] | 1.10× as fast | [1.05, 1.16] |
| silesia/samba:zlib | 1.04× as fast | [1.01, 1.09] | 1.12× as fast | [1.08, 1.17] |
| silesia/mr:gzip | 1.05× as fast | [1.04, 1.05] | 1.08× as fast | [1.05, 1.10] |
| silesia/sao:zlib | 1.05× as fast | [1.00, 1.10] | 1.07× as fast | [1.02, 1.12] |
| silesia/webster:zlib | 1.05× as fast | [1.01, 1.08] | 1.10× as fast | [1.05, 1.13] |
| silesia/nci:deflate | 1.05× as fast | [1.04, 1.07] | 1.13× as fast | [1.12, 1.14] |
| silesia/ooffice:zlib | 1.05× as fast | [1.02, 1.10] | 1.06× as fast | [1.05, 1.08] |
| canterbury/asyoulik.txt:gzip | 1.05× as fast | [1.02, 1.10] | 1.06× as fast | [1.05, 1.08] |
| silesia/mr:zlib | 1.06× as fast | [1.03, 1.09] | 1.06× as fast | [1.04, 1.07] |
| silesia/dickens:gzip | 1.06× as fast | [1.05, 1.07] | 1.09× as fast | [1.04, 1.12] |
| silesia/samba:deflate | 1.06× as fast | [1.03, 1.09] | 1.13× as fast | [1.12, 1.14] |
| silesia/mozilla:gzip | 1.06× as fast | [1.05, 1.08] | 1.07× as fast | [1.04, 1.10] |
| silesia/ooffice:gzip | 1.06× as fast | [1.03, 1.12] | 1.08× as fast | [1.06, 1.09] |
| canterbury/fields.c:zlib | 1.07× as fast | [1.06, 1.07] | 1.09× as fast | [1.08, 1.10] |
| canterbury/fields.c:gzip | 1.07× as fast | [1.06, 1.08] | 1.08× as fast | [1.03, 1.11] |
| canterbury/lcet10.txt:zlib | 1.07× as fast | [1.03, 1.10] | 1.09× as fast | [1.09, 1.10] |
| canterbury/plrabn12.txt:zlib | 1.07× as fast | [1.06, 1.08] | 1.11× as fast | [1.10, 1.12] |
| silesia/webster:deflate | 1.07× as fast | [1.02, 1.11] | 1.20× as fast | [1.16, 1.27] |
| silesia/reymont:gzip | 1.08× as fast | [0.99, 1.18] | 1.22× as fast | [1.15, 1.30] |
| canterbury/plrabn12.txt:gzip | 1.08× as fast | [1.06, 1.10] | 1.12× as fast | [1.11, 1.12] |
| silesia/mozilla:deflate | 1.08× as fast | [1.06, 1.12] | 1.10× as fast | [1.09, 1.11] |
| silesia/dickens:deflate | 1.09× as fast | [1.04, 1.15] | 1.09× as fast | [1.03, 1.13] |
| canterbury/lcet10.txt:gzip | 1.09× as fast | [1.07, 1.12] | 1.12× as fast | [1.11, 1.13] |
| silesia/reymont:zlib | 1.09× as fast | [1.05, 1.18] | 1.12× as fast | [1.11, 1.13] |
| canterbury/fields.c:deflate | 1.09× as fast | [1.08, 1.11] | 1.16× as fast | [1.15, 1.17] |
| silesia/samba:gzip | 1.11× as fast | [1.03, 1.27] | 1.10× as fast | [1.09, 1.11] |
| canterbury/lcet10.txt:deflate | 1.12× as fast | [1.08, 1.15] | 1.13× as fast | [1.12, 1.13] |
| canterbury/xargs.1:zlib | 1.12× as fast | [1.10, 1.13] | 1.13× as fast | [1.12, 1.15] |
| canterbury/grammar.lsp:zlib | 1.12× as fast | [1.10, 1.14] | 1.17× as fast | [1.17, 1.18] |
| silesia/reymont:deflate | 1.12× as fast | [1.07, 1.21] | 1.16× as fast | [1.15, 1.16] |
| silesia/webster:gzip | 1.12× as fast | [1.08, 1.21] | 1.12× as fast | [1.08, 1.15] |
| canterbury/grammar.lsp:deflate | 1.14× as fast | [1.12, 1.15] | 1.23× as fast | [1.22, 1.24] |
| canterbury/grammar.lsp:gzip | 1.14× as fast | [1.12, 1.17] | 1.17× as fast | [1.16, 1.18] |
| canterbury/xargs.1:gzip | 1.14× as fast | [1.13, 1.16] | 1.13× as fast | [1.12, 1.14] |
| canterbury/sum:zlib | 1.15× as fast | [1.13, 1.17] | 1.15× as fast | [1.12, 1.18] |
| canterbury/xargs.1:deflate | 1.16× as fast | [1.13, 1.20] | 1.19× as fast | [1.17, 1.21] |
| canterbury/sum:deflate | 1.16× as fast | [1.14, 1.18] | 1.22× as fast | [1.21, 1.24] |
| canterbury/sum:gzip | 1.17× as fast | [1.15, 1.18] | 1.12× as fast | [1.05, 1.17] |
| http/html_16k.html:zlib | 1.17× as fast | [1.04, 1.26] | 1.09× as fast | [1.08, 1.09] |
| http/json_16k.json:zlib | 1.21× as fast | [1.19, 1.23] | 1.10× as fast | [1.08, 1.14] |
| http/html_16k.html:gzip | 1.26× as fast | [1.22, 1.29] | 1.09× as fast | [1.08, 1.10] |
| http/json_1k.json:zlib | 1.27× as fast | [1.17, 1.33] | 1.32× as fast | [1.30, 1.35] |
| http/html_64k.html:zlib | 1.27× as fast | [1.15, 1.35] | 1.12× as fast | [1.10, 1.15] |
| http/json_16k.json:gzip | 1.28× as fast | [1.23, 1.33] | 1.09× as fast | [1.08, 1.10] |
| http/html_16k.html:deflate | 1.29× as fast | [1.27, 1.32] | 1.15× as fast | [1.11, 1.21] |
| http/json_16k.json:deflate | 1.30× as fast | [1.27, 1.34] | 1.17× as fast | [1.16, 1.18] |
| http/json_1k.json:gzip | 1.32× as fast | [1.30, 1.36] | 1.27× as fast | [1.24, 1.29] |
| http/html_64k.html:gzip | 1.35× as fast | [1.22, 1.48] | 1.08× as fast | [0.97, 1.18] |
| http/json_1k.json:deflate | 1.38× as fast | [1.33, 1.44] | 1.42× as fast | [1.41, 1.44] |
| http/json_64k.json:zlib | 1.39× as fast | [1.30, 1.45] | 1.01× slower | [0.99, 1.00] |
| http/html_64k.html:deflate | 1.39× as fast | [1.34, 1.45] | 1.13× as fast | [1.04, 1.20] |
| http/json_64k.json:gzip | 1.44× as fast | [1.37, 1.50] | 1.05× as fast | [0.97, 1.14] |
| http/json_64k.json:deflate | 1.47× as fast | [1.31, 1.59] | 1.12× as fast | [1.07, 1.21] |
| http/html_1k.html:zlib | 1.51× as fast | [1.34, 1.65] | 1.26× as fast | [1.25, 1.27] |
| http/html_1k.html:gzip | 1.60× as fast | [1.43, 1.75] | 1.21× as fast | [1.20, 1.22] |
| http/html_1k.html:deflate | 1.62× as fast | [1.56, 1.66] | 1.29× as fast | [1.25, 1.31] |

## Deflate encoders (`bench/deflate_encode/`)

Mica's encoders against the system zlib's `deflate` at levels 1, 6 and 9.
The bars for Z2, per level: the corpus total of Mica's compressed bytes is
at most 1.0% above zlib's, and Mica is at least as fast as zlib (MB of
input per second). The report states both per file, with every case that
is slower or larger.

```sh
bench/deflate_encode/run.sh            # every corpus, levels 1, 6 and 9, 5 rounds
bench/deflate_encode/run.sh --quick    # Canterbury and the HTTP bodies, 3 rounds, for iteration
bench/deflate_encode/run.sh --out DIR --corpora silesia --levels 9 --rounds 2   # one piece of a long run
```

One command fetches and verifies the corpus, builds the two runners with `--release`,
runs the rounds and prints the path of the report
(`bench/data/deflate/encode-runs/<UTC time>/REPORT.md`, with
`results.json`, `run.json`, `samples.jsonl`, `memory.jsonl`,
`checks.jsonl` and `run.log` beside it). A run directory is resumable:
samples it already holds are kept, so a long run is done in pieces with
`--out DIR` and `--corpora`, `--levels` or a growing `--rounds`. Anything
after `--` goes to the driver (`--only silesia/mozilla` filters case ids,
`--max-rounds`, `--samples`, `--budget`, `--skip-memory`, `--skip-checks`,
`--timeout`).

**Cases.** The corpus is the Inflate benchmark's (11 Canterbury files, 12
Silesia files, the 7 committed HTTP bodies), plus the 1 MiB JSON body
`bench/deflate/corpus/http/json_1m.json` when that local file is present
(it is not committed; the driver pins its size and sha256). Each file is a
case at levels 1, 6 and 9: 93 cases with the local file, 90 without. Both
engines write one gzip member, the container Amber sends as
`Content-Encoding: gzip`.

**Engines**, each measured in its own release-built process, one process
at a time:

| Engine | Program | What it is |
|---|---|---|
| `zlib-oneshot` | `bench/deflate_encode/zlib_runner.cr` | System zlib through the harness's own `lib` binding: `deflateInit2` (windowBits 31, memory level 8, default strategy), one `deflate(Z_FINISH)` into a buffer of `deflateBound` bytes allocated untouched from the collector for that encode, and `deflateEnd`. |
| `mica-oneshot` | `bench/deflate_encode/mica_runner.cr` | `Mica::Gzip.encode`. The program links no libz. |
| `zlib-stream` | `bench/deflate_encode/zlib_runner.cr` | A new stream per encode: `deflate(Z_NO_FLUSH)` on 64 KiB pieces of input with a 64 KiB output buffer, then `deflate(Z_FINISH)`. |
| `mica-stream` | `bench/deflate_encode/mica_runner.cr` | A new `Mica::Gzip::Writer` per encode, written to in 64 KiB pieces. |

Both streaming engines copy their output into one buffer allocated when
the process starts, so the stream can be checked after the clock stops.

**Method.** A process does one warm-up encode and up to 11 timed samples,
and reports the median and the minimum as seconds and as MB (1,000,000
bytes) of input per second. An encode under 10 ms is timed in batches. An
encode of 0.5 s or more is not repeated for a warm-up (its first run is
its first sample), and sampling stops once the timed encodes add up to
1.5 s, so the largest files at level 9 are sampled once per process and
their statistics come from the rounds. The first stream of a process is
decoded by the engine's own library and compared with the input; every
later stream must equal the first byte for byte. Before the rounds, the
driver has the Mica runner write its one-shot and streaming streams to a
file and the zlib runner inflate each to the original (`checks.jsonl`), so
every Mica stream of the benchmark is also decoded by system zlib. Rounds
interleave the engines (Mica before its zlib pair in even rounds, the
reverse order in odd ones) and record the load average. A case's speed
ratio is the geometric mean of its per-round ratios with a 95%
paired-bootstrap interval over the rounds (10,000 resamples, fixed seed);
a level's headline is the geometric mean over its files. Sizes are the
whole gzip member from both engines.

**Memory.** `mica_runner memory LEVEL FILE` reports what a streaming
encoder holds: its tables (the window, the hash and chain tables and the
symbol buffer), its output buffer and its code builders' arrays, all from
libc, and the collector's allocation count across the whole encode into a
sink that discards. The driver also records the peak
resident set size of a separate process per engine doing one encode
(`/usr/bin/time -l`).

**The report** gives, per level, the corpus totals of both sizes with
their ratio and the size gate, the geometric-mean speed one-shot and
streaming written as "N× as fast as zlib" with its interval, and the count
of files at or above zlib; then every case where Mica is slower, every
case where Mica's output is larger, each file's sizes and speeds per
level, memory, the load averages, and the method and machine.

**Measured** (2026-11-22, Apple M1 Max, zlib 1.2.12, 5 rounds, 93 cases;
the machine was shared, with a 1-minute load average between 17 and 205,
which is why the engines are interleaved and compared inside each round):

| Level | zlib bytes, corpus total | Mica bytes | Mica / zlib size | One-shot speed, geometric mean | One-shot files at or above zlib | Streaming speed, geometric mean | Streaming files at or above zlib |
|---|---|---|---|---|---|---|---|
| 1 | 78,575,628 | 78,563,668 | 0.9998 | 1.46× as fast as zlib [1.43, 1.49] | 28 of 31 | 1.27× as fast as zlib [1.21, 1.31] | 24 of 31 |
| 6 | 69,330,546 | 69,300,087 | 0.9996 | 1.30× as fast as zlib [1.26, 1.35] | 29 of 31 | 1.21× as fast as zlib [1.17, 1.26] | 26 of 31 |
| 9 | 68,746,715 | 68,711,369 | 0.9995 | 1.21× as fast as zlib [1.20, 1.23] | 27 of 31 | 1.13× as fast as zlib [1.10, 1.16] | 26 of 31 |

The size bar holds at every level, and no file is more than 0.20% larger
than zlib's (`canterbury/kennedy.xls` at levels 1 and 9; 10 of the 93
cases are larger at all, 6 of them by 24 bytes or fewer). System zlib
inflated all 186 Mica streams to the original files.

The speed bar holds for each level's geometric mean and, one-shot, for
every file larger than 4 KiB except two whose intervals reach 1.0
(`canterbury/sum` and `canterbury/kennedy.xls` at level 9, 0.96× and
0.98×). It does not hold for the smallest inputs:

- The two 1 KiB HTTP bodies are slower than zlib at every level: 0.66× to
  0.81× as fast one-shot and 0.58× to 0.84× streaming. An encode of that
  size takes about 10 microseconds, most of it setup. The part of the gap
  that has been traced is the collector: a larger initial collector heap
  takes 10 to 25 percent off the one-shot time, which does not close the
  gap.
- Streaming at level 1 is also behind, with the whole interval below 1.0,
  on three files of 4 to 15 KiB (`canterbury/xargs.1` 0.64×,
  `canterbury/fields.c` 0.71×, `http/json_16k.json` 0.75×).
  `canterbury/grammar.lsp` (3.7 KiB) is at 0.93× one-shot at level 1.
- Eight more streaming cases are below 1.0 with intervals that reach it:
  `canterbury/xargs.1` at levels 6 and 9 (0.90×, 0.85×),
  `canterbury/grammar.lsp` at levels 1 and 9 (0.85×, 0.97×),
  `http/html_16k.html` at levels 1 and 6 (0.93×, 0.99×),
  `canterbury/kennedy.xls` at level 9 (0.94×) and `canterbury/lcet10.txt`
  at level 6 (0.97×).
- In all, 9 of 93 cases are slower one-shot (6 with the whole interval
  below 1.0) and 17 of 93 streaming (9 with the whole interval below 1.0).

A streaming encoder holds 294,992 bytes at each level. The first
measurement of the branch, before tuning, had the same sizes and
geometric means of 0.79× to 1.00× one-shot and 0.74× to 0.83× streaming.

## YAML (`bench/yaml/`)

Mica's YAML parser against libyaml 0.2.5 (through the standard library's
`YAML::PullParser` and `YAML.parse_all`) on real configuration files. The
bar for M4 is a speed of at least 1.0x libyaml's on every corpus.

```sh
bench/yaml/run.sh                 # 7 interleaved rounds
bench/yaml/run.sh --rounds 3      # options after the script name go to scripts/run_ab.rb
```

One command fetches and verifies the corpus, builds the runner with
`--release`, runs the rounds and prints the path of the report
(`bench/data/yaml/runs/<UTC time>/REPORT.md`, with `results.json`,
`samples.tsv` and `run.json` beside it). With `CRYSTAL_MICA_STDLIB` set to
the `src/` directory of a crystal-alpha fork checkout that has the
`-Duse_mica` YAML engine and `CRYSTAL_BIN` to its compiler binary, a second
runner is built from that standard library with `-Duse_mica` (the script
checks that it links no libyaml), and the report also measures the
standard library's own calls on Mica.

**Corpus** (`bench/yaml/corpus.tsv`, every row pinned by sha256; `url`
rows also by the commit in their URL): Kubernetes manifests (ingress-nginx
`deploy.yaml`, Argo CD `install.yaml` at 2.1 MB, two kube-prometheus
manifests), GitHub Actions workflows (Crystal's Linux, Windows and macOS
workflows and two starter workflows), `shard.yml` and `shard.lock` files
(Crystal, Shards, Amber), and the configuration of a generated Amber V2
application (`config/environments/*.yml`, `shard.yml`, `shard.lock`, with
the secret key replaced by zeros): 19 files, 2,260,224 bytes.

**Engines.** `mica-events` reads every event and takes every scalar's
value with `Mica::YAML::PullParser` in the YAML 1.2 dialect;
`mica-events-libyaml-dialect` does the same in the libyaml dialect;
`stdlib-events` does the same with `YAML::PullParser` on libyaml.
`mica-parse` is `Mica::YAML.parse_all` and `stdlib-parse` is
`YAML.parse_all` (both build values under the core schema). `flag-events`
and `flag-parse` are the stdlib calls in the `-Duse_mica` build.
`stdlib-emit` and `flag-emit` write every document of the file back with
`to_yaml` (parsed once before the clock starts), which measures
`YAML::Builder` on libyaml's emitter and on Mica's; their MB/s counts the
bytes of the source file. The event
engines print a checksum (events plus scalar bytes); the driver stops when
the libyaml-dialect engines and libyaml disagree on it.

**Method.** Every round measures every engine on every file once, one
process at a time, with the engine order reversed on alternate rounds.
Each Mica engine is compared with the libyaml engine doing the same work
round by round; a file's ratio is the median of its paired ratios, and a
corpus or the whole set combines file ratios with the geometric mean.
MB/s is total bytes over total time (MB is 10^6 bytes).

**Result** (Apple M4 Mac mini, macOS 26.5, nothing else running, 7 rounds, 2026-11-26T15:58:42Z; libyaml 0.2.5 sha256 8d6a60c8d8b91810f60e3fa1094d8c01fe79dad0f787fce8c1dbd59cccee99bb; load average { 5.25 5.07 4.14 }; the `to_yaml` row is from its own 7-round run right after):

| Comparison | Whole corpus | Mica MB/s | libyaml MB/s | kubernetes | github-actions | shards | amber | Slowest file |
|---|---|---|---|---|---|---|---|---|
| Events, YAML 1.2 dialect | **1.89x** | 312.4 | 153.4 | 2.10x | 1.86x | 1.74x | 1.92x | 1.37x (shards-shard.lock) |
| Events, libyaml dialect | **1.89x** | 313.9 | 153.4 | 2.10x | 1.85x | 1.72x | 1.94x | 1.33x (shards-shard.lock) |
| Values (`parse_all`) | **1.41x** | 196.5 | 123.2 | 1.58x | 1.29x | 1.34x | 1.47x | 1.05x (shards-shard.lock) |
| `YAML::PullParser` with `-Duse_mica` | **1.89x** | 306.9 | 153.4 | 2.07x | 1.84x | 1.74x | 1.96x | 1.37x (shards-shard.lock) |
| `YAML.parse_all` with `-Duse_mica` | **1.61x** | 212.9 | 123.2 | 1.70x | 1.58x | 1.50x | 1.67x | 1.28x (shards-shard.lock) |
| `to_yaml` (`YAML::Builder`) with `-Duse_mica` | **1.62x** | 269.1 | 166.9 | 1.69x | 1.47x | 1.68x | 1.65x | 1.39x (starter-crystal.yml) |

Read as "N times as fast as libyaml"; the paired medians are what the
table reports (`results.json` has every file's range and `samples.tsv`
every measurement). Every file's median ratio is above 1.0 in every
comparison, writing included (the lowest writing ratio is 1.39x).

The same harness on Linux (Ubuntu 24.04, stock Crystal 1.21.0, libyaml
0.2.5 from apt), whole corpus, median of 3 runs each: aarch64 in a 2-CPU
Colima VM on an Apple M4, x86-64 on GitHub `ubuntu-24.04` runners
(Intel Xeon 6975P-C twice, AMD EPYC 7763 once):

| Comparison | Linux aarch64 | Linux x86-64 |
|---|---|---|
| Events, YAML 1.2 dialect | **1.58x** | **1.68x** |
| Events, libyaml dialect | **1.58x** | **1.70x** |
| Values (`parse_all`) | **1.24x** | **1.39x** |
| `YAML::PullParser` with `-Duse_mica` | **1.67x** | **1.68x** |
| `YAML.parse_all` with `-Duse_mica` | **1.51x** | **1.48x** |
| `to_yaml` (`YAML::Builder`) with `-Duse_mica` | **1.29x** | **1.29x** |

On Linux the values comparison is the closest: `Mica::YAML.parse_all` on
the github-actions files is 1.14x on aarch64 and 1.32x on x86-64.
