# Mica::Encoding

`Mica::Encoding` converts between UTF-8 and every encoding of the
[WHATWG Encoding Standard](https://encoding.spec.whatwg.org/), in Crystal,
with no iconv. It is the engine behind `String#encode`,
`String.new(bytes, encoding)` and `IO#set_encoding` in crystal-alpha
(vendored as `Crystal::Mica`), and it works the same from the `mica` shard on
stock Crystal.

```crystal
require "mica/encoding"

codec = Mica::Encoding.lookup!("shift_jis")
Mica::Encoding.decode(Bytes[0x82, 0xA0], codec) # => "あ"
Mica::Encoding.encode("あ", codec)               # => Bytes[0x82, 0xA0]

decoder = codec.decoder(Mica::Encoding::ErrorMode::Fatal)
output = Bytes.new(4096)
result = decoder.convert(chunk, output, last: false) # streaming: any chunk sizes
```

## Encodings

| Family | Encodings | Decoder | Encoder |
|---|---|---|---|
| Unicode | UTF-8, UTF-16BE, UTF-16LE | yes | yes (UTF-16 has none in the standard; Mica has one for iconv names) |
| Single-byte | IBM866, ISO-8859-2 to -8, -8-I, -10, -13 to -16, KOI8-R, KOI8-U, macintosh, windows-874, windows-1250 to -1258, x-mac-cyrillic, x-user-defined | yes | yes |
| Chinese | gb18030, GBK, Big5 | yes | yes |
| Japanese | EUC-JP, ISO-2022-JP, Shift_JIS | yes | yes (EUC-JP writes no JIS X 0212, as the standard says) |
| Korean | EUC-KR | yes | yes |
| Other | replacement | yes (one U+FFFD for any input) | none |
| iconv names only | exact ISO-8859-1, US-ASCII, UTF-16 and UTF-32 with byte order marks, UTF-32BE/LE, UCS-2, UCS-2BE/LE, BIG5-HKSCS | yes | yes |
| iconv names only, from glibc's tables | CP874, MACCYRILLIC, CP932 | yes | yes |

Tables are generated from the standard's index files (and, for CP874,
MACCYRILLIC and CP932, from glibc 2.43's IBM874 and MAC-UK charmaps and
`iconvdata/CP932.irreversible`, pinned by commit and sha256 in
`conformance/encoding/MANIFEST`) by
`scripts/generate_encoding_tables.rb` and compile to read-only data
(`Slice.literal`). Each encoder builds its reverse lookup (a page table,
plus a hash for code points above U+FFFF) from the forward index the first
time it runs, once per process, so a program carries one copy of each
index. Labels are generated `case` methods: the core declares no `Hash`
constant, because the standard library initializes its constants before
it seeds `Crystal::Hasher`.

## Two label rules

`Mica::Encoding.lookup(label, rule)` trims ASCII whitespace, folds ASCII
case and refuses labels over 64 bytes before looking anything up.

| Label | `LabelRule::Web` (HTTP, HTML forms) | `LabelRule::IconvCompatible` (`String#encode`, `IO#set_encoding`) |
|---|---|---|
| `iso-8859-1`, `latin1`, `l1`, `cp819` | windows-1252 (what browsers send) | exact ISO-8859-1 (byte n is U+00nn) |
| `ascii`, `us-ascii` | windows-1252 | US-ASCII (bytes over 0x7F are errors) |
| `utf-16` | UTF-16LE | UTF-16 with a byte order mark (little-endian without one, as glibc) |
| `unicode`, `ucs-2`, `csunicode`, `iso-10646-ucs-2` | UTF-16LE | UTF-16 (`unicode`) or UCS-2 (little-endian, no surrogates) |
| `utf-32`, `ucs-4`, `utf-32le`, `utf-32be` | unknown | UTF-32 forms |
| `big5-hkscs` | Big5 | BIG5-HKSCS: Big5's decoder, plus an encoder that writes HKSCS and the composed pairs |
| `iso-2022-cn`, `iso-2022-cn-ext`, `iso-2022-kr`, `hz-gb-2312`, `csiso2022kr`, `replacement` | replacement (decodes to one U+FFFD) | unknown |
| `cp936`, `euc-cn`, `cp949`, `uhc`, `cp950`, `eucjp`, `euckr`, `macroman` | unknown | GBK, GBK, EUC-KR, EUC-KR, Big5, EUC-JP, EUC-KR, macintosh |
| `cp874`, `874`, `ibm874` | unknown | CP874: glibc's table (windows-874 without the C1 controls) |
| `maccyrillic`, `mac-cyrillic`, `mac-uk`, `macuk`, `macukrainian`, `macukraine` | unknown | MACCYRILLIC: glibc's table (x-mac-cyrillic with 0xFF as ¤) |
| `cp932`, `932`, `cswindows31j`, `sjis-open`, `sjis-win`, `mscp932`, `windows-932`, `sjis-ms`, `shift_jis-ms` | unknown | CP932: Shift_JIS with 0x80 an error, plus glibc's user-defined area and encode-only mappings |
| glibc's other names for an encoding Mica converts exactly as glibc does (`latin9`, `l7`, `iso-celtic`, `cp912`, `ibm915`, `8859_5`, `osf00010002`, `koi8r`, `ms-arab`, `ansi_x3.4`, `iso-10646`, `osf05010001`, ...) | unknown | that encoding |
| every other label of the standard | its encoding | the same encoding |

CP874, MACCYRILLIC and CP932 give byte for byte what glibc's iconv gives
for the same names: every byte and, for CP932, every two-byte sequence
decodes the same, and every code point encodes the same (glibc drops the
tag characters U+E0000 to U+E007F in every conversion; Mica refuses them
here as for every encoding). The web names `windows-874`, `x-mac-cyrillic`,
`shift_jis` and `windows-31j` keep the standard's tables under both rules.

Names iconv knows outside this set (UTF-7, the EBCDIC code pages, ISO-2022-CN,
TSCII, ...) are unknown under both rules. That is deliberate: the
converters a client could name through an HTTP `charset` are exactly the
ones above, all in Crystal (the gconv converter family behind
CVE-2024-2961 is out of reach).

## Error modes

| Mode | Decoder | Encoder |
|---|---|---|
| `Fatal` | `convert` stops with `Status::Error`, the problem (`InvalidSequence` or `IncompleteSequence`) and the offset of the failing sequence's first byte, counted over the whole stream; `decode` raises `ConversionError` | the same, plus `Unmappable` with the code point; invalid UTF-8 input is `InvalidSequence` |
| `Replacement` | U+FFFD for each maximal subpart (Unicode chapter 3, Table 3-8) | the standard's "html" mode: `&#NNNN;` for a code point the encoding lacks; ill-formed UTF-8 input becomes U+FFFD first |
| `Skip` | drops what fails (the standard library's `invalid: :skip`) | drops what fails |

After a fatal error the converter returns to its initial state (whatwg/encoding
commit 7d2e3e08e1, 2026-11-20). A byte that ends an ill-formed sequence and
may begin the next one is not consumed (`Result#read` excludes it), exactly as
the standard's decoders restore it to the queue.

`Decoder#decode` and `Encoder#encode` strip nothing by default;
`codec.decoder(strip_bom: true)` drops a leading U+FEFF from UTF-8 and
UTF-16BE/LE output as `TextDecoder` does. `Mica::Encoding.sniff_byte_order_mark`
is the standard's "BOM sniff".

## Limits

| Limit | Value |
|---|---|
| Label length | 64 bytes, checked before lookup |
| Decoder output | `Codec#max_decoded_size(n)`: `3n + 3` bytes (every byte a U+FFFD at worst); `1.5n + 3` for UTF-16 and UCS-2; `n + 3` for UTF-32 |
| Encoder output | `Codec#max_encoded_size(n, mode)`: `3n` for UTF-8, `2n + 2` for UTF-16, `4n + 4` for UTF-32, `3n + 3` for the legacy encodings, `8n + 3` with `Replacement` (an `&#65533;` per ill-formed byte); both raise `ArgumentError` for a negative `n` |
| State | at most four restored bytes and one shift state per converter; nothing grows with the input |
| Output buffer | `MIN_OUTPUT_BYTES` (16): one step never writes more |
| Allocation | `convert` into the caller's buffers allocates nothing (spec `ENC-NO-ALLOCATION`) |

## Conformance

The vectors are pinned by commit and sha256 in `conformance/encoding/MANIFEST`
and fetched by `/usr/bin/ruby conformance/encoding/fetch_vectors.rb`:

- WHATWG Encoding Standard at [7d2e3e08e1](https://github.com/whatwg/encoding/commit/7d2e3e08e11f57ba1b080390b490d53648c6f69c): `encodings.json` and all 36 index files.
- web-platform-tests `encoding/` at [f0045110fe](https://github.com/web-platform-tests/wpt/commit/f0045110fe5cd9736dbd4dee58ede80b0a753ef3): 25 test files, the label list, the single-byte indexes and the reference codecs.

Every reader (specs, generator, harnesses) checks a file's sha256 before
using it and names the file on a mismatch.

| Check | How | Result |
|---|---|---|
| WPT `encoding/` tests | `node conformance/encoding/wpt_runner.js bin/encoding_oracle`: the WPT `.any.js` files run unmodified under Node, with `TextDecoder`, `TextEncoder` and a data-URL `XMLHttpRequest` backed by Mica (Node's own decoders are never called) | 11,881 of 11,881 subtests pass |
| Index round trips | `spec/encoding/conformance_spec.cr` | 3,434 single-byte entries, 7,724 jis0208, 6,067 jis0212, 17,048 EUC-KR, 23,940 gb18030, 207 gb18030 ranges, 18,590 Big5 |
| Labels | the same spec, from `encodings.json` | 228 labels, each plain, uppercased and whitespace-padded |
| WPT reference codecs | `conformance/encoding/differential.js`: random inputs through the WPT reference decoders and encoders (Shift_JIS, EUC-JP, ISO-2022-JP, EUC-KR, Big5) and the single-byte indexes | 0 disagreements |
| ICU | the same script, Node's ICU `TextDecoder` | 0 disagreements where ICU agrees with the WPT reference; ICU's own departures from the standard are counted separately |
| Chunking | `spec/encoding/streaming_spec.cr` and `fuzz/encoding_campaign.cr`: every encoding and error mode, random splits and output sizes | identical output and error offsets |

## Differences from iconv

`conformance/encoding/iconv_differential.cr` compares the
iconv-compatible names with the platform's iconv through the standard
library and groups each divergent input by its shortest divergent window.
The groups and their reasons:

Run on m4-mini-01 (macOS 26, the system libiconv), seed 20261122, 3,000
random byte strings and 750 random texts per name, 34 names: 34,403
divergent cases in 80 kinds. The CI job runs the same against glibc
(Ubuntu 24.04): 18,566 cases in 43 kinds. Every kind on either platform falls under one of seven reasons;
none is a Mica departure from the Encoding Standard (the WPT suite and the
reference-codec differential above check that independently). The full
report is `bin/iconv_differential 20261122 3000 report.tsv`; the glibc report
is in the `encoding-conformance` job log.

| Reason | Where | Example (input: iconv, Mica) |
|---|---|---|
| Byte order without a byte order mark | `UTF-16`, `UTF-32` and `UCS-2` follow glibc: little-endian when no mark says otherwise, and `UTF-16`/`UTF-32` write FF FE first. macOS libiconv uses big-endian, so on macOS these names now write and read the other byte order (the explicit `-BE`/`-LE` names are unchanged everywhere) | `A` to UTF-16: macOS `FEFF0041`, glibc and Mica `FFFE4100` |
| The standard maps bytes iconv leaves undefined, the way browsers read them | windows-1250/1251/1252/1253/1255 bytes 0x80 to 0x9F with no letter (C1 controls); Shift_JIS 0x80 and the NEC/IBM rows (cp932); EUC-KR's UHC syllables (cp949); GBK and GB18030 0x80 (euro); Big5 symbols; EUC-JP IBM rows | `81` in windows-1252: error, U+0081; `8E99` in EUC-KR: error, 럺; `80` in GBK: error, € |
| The standard writes characters iconv cannot | EUC-KR UHC syllables, GB18030 four-byte supplementary-plane sequences, Big5 and BIG5-HKSCS characters in the HKSCS rows, ISO-2022-JP and Shift_JIS IBM extensions, `~` in Shift_JIS | U+CA89 to EUC-KR: error, `A583`; U+10A29 to GB18030: error, `90328931` |
| The standard maps a byte to a different character | Shift_JIS 0x5C and 0x7E are ASCII (iconv: ¥ and ‾) and 0x8160 is U+FF5E; EUC-JP 0xA1F1 is U+FFE0; KOI8-U 0xAE/0xBE are ў/Ў (KOI8-RU); Big5, BIG5-HKSCS, GBK and GB18030 bytes iconv sends to the Private Use Area decode to the Unicode characters later assigned to them; macintosh 0xC6 is U+2206 (glibc: U+0394); GB18030 writes the 2005 private-use bytes where glibc follows GB18030-2022 | `5C` in Shift_JIS: ¥, `\`; `FE67` in GBK: U+E82C, 龷 |
| macOS iconv accepts or writes what is not valid | trail bytes below 0x80 read as if their high bit were set in EUC-JP and EUC-KR (`E43B` decodes as 篁); UTF-8 and UTF-32 above U+10FFFF; ISO-2022-JP drops 8-bit bytes; GB18030 private-use code points written with their two bytes swapped; BIG5-HKSCS state errors after a composing letter | `F493838E` in UTF-8: decoded, error; U+E383 to GB18030: `D6FB`, `FBD6` (the index's bytes) |
| macOS iconv substitutes on encode | a near letter or `?` for characters the encoding lacks (best fit, as `//TRANSLIT` would): Ā to `A`, ⑫ to `(12)`; UCS-2 written as UTF-16 surrogate pairs | U+0100 to ISO-8859-1: `41`, error; U+1F24F to UCS-2: `D83CDE4F`, error |
| `invalid: :skip` resynchronizes differently | Mica drops each maximal ill-formed subpart and keeps an ASCII byte that ended a broken two-byte sequence, as the standard says ("restore byte"); iconv implementations differ here among themselves | `FC62` in Shift_JIS, skipped: iconv "", Mica "b"; `8934` in GB18030: iconv "4", Mica "" |

Where these matter: a program that relied on macOS iconv's best-fit
substitutions now gets `ArgumentError` (or, with `invalid: :skip`, nothing)
for those characters, and one that read Shift_JIS 0x5C as a yen sign now
reads a backslash, which is what every browser shows for the same bytes.

## Speed

`bench/encoding/bench.cr` against macOS libiconv on m4-mini-01 (Apple M4,
the job holding all 10 cores), built with crystal-alpha `--release`. Each
case runs iconv then Mica, ten rounds, at least 40 ms per run; the table
gives the median MB/s of input and Mica's ratio. iconv reuses one
converter for the streaming rows, as `IO::Decoder` does; the per-call rows
go through the standard library, which opens a converter per call.

| Conversion | 64 B | 1 KiB | 1 MiB |
|---|---|---|---|
| decode UTF-16LE | 4.65× as fast | 3.93× as fast | 3.42× as fast |
| decode windows-1252 | 18.78× as fast | 22.17× as fast | 10.62× as fast |
| decode UTF-8 (validation) | 9.9× as fast | 9.67× as fast | 5.49× as fast |
| encode UTF-16LE | 3.48× as fast | 3.33× as fast | 2.92× as fast |
| encode windows-1252 | 10.3× as fast | 10.07× as fast | 6.8× as fast |
| decode / encode Shift_JIS | 5.59× / 7.01× | 6.6× / 7.01× | 4.76× / 6.36× |
| decode / encode EUC-JP | 5.66× / 6.1× | 7.15× / 6.05× | 4.73× / 5.66× |
| decode / encode gb18030 | 8.35× / 13.11× | 8.99× / 13.0× | 7.25× / 10.55× |
| decode / encode Big5 | 9.04× / 7.24× | 10.81× / 6.78× | 5.85× / 6.47× |
| decode / encode EUC-KR | 6.88× / 7.24× | 9.04× / 7.65× | 6.18× / 5.77× |
| decode / encode ISO-2022-JP | 9.0× / 6.18× | not timed / 5.63× | not timed / 5.61× |
| decode KOI8-R | 26.38× as fast | 31.23× as fast | 16.42× as fast |

| Per call, 100 bytes | Mica vs iconv |
|---|---|
| `String#encode("UTF-16LE")` / `String.new(bytes, "UTF-16LE")` | 4.16× / 5.47× as fast |
| `String#encode("WINDOWS-1252")` / `String.new(bytes, "WINDOWS-1252")` | 9.02× / 14.36× as fast |
| `String#encode("SHIFT_JIS")` / `String.new(bytes, "SHIFT_JIS")` | 7.51× / 6.47× as fast |

Mica is faster on every row (2.92× to 31.23×). The two ISO-2022-JP decode
rows are not timed because macOS libiconv decodes that text differently
(the bench times only conversions both sides agree on). Mica has no
SIMD fast paths yet.
