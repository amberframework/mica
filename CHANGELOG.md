# Changelog

## Unreleased

`Mica::YAML.parse` and `parse_all` reject a mapping that names the same
key twice, as YAML 1.2.2 section 3.2.1.1 requires: "found duplicate key"
at the second key. Before, the last value silently won.

**Upgrade note.** Remove the repeated key from the file. When a file must
stay as it is, pass `duplicate_keys: Mica::YAML::DuplicateKeys::LastWins`.
Two `<<` entries in one mapping become one: `<<: [*a, *b]`. The libyaml
dialect still keeps the last value.

The XPath axis `preceding` is empty from the document node. Before,
`/preceding::node()` selected the same nodes as `//node()`. From a node
inside an unlinked element, the axis now stays inside that element.

An unlinked element and the nodes under it are a tree of their own in
XPath, in document order after edits too. When a step starts from nodes in
several trees, `preceding` and `following` answer for each tree. Before,
they answered for one of them. From an unlinked attribute both axes are
empty; before, they raised `IndexError`. A text stands for the whole run of
texts and CDATA sections beside it in a saved node set too, as it does in
the document. For the CDATA section of `a<![CDATA[b]]>`, saved as `$n`,
`string($n)` is `ab`; before, it was `b`.

After an edit, XPath can cost more of the work budget. Reading the document
order is charged at 4 operations per node, it was 3. A step along
`preceding` or `following` can also be charged for finding the tree of each
node it starts from: one operation per node, and one per parent link on the
way to the top, each link once. That charge comes back at every evaluation.
In any document, a saved node set is charged one operation for each step back
from a saved text to the first text beside it. The default budget is the
same.

**Upgrade note.** If you pass a budget of your own to an XPath expression
that runs on edited documents or on saved node sets, leave room for these
charges.

XPath has the last two functions of the XPath 1.0 core library. `id()`
selects elements by the attribute that the document's own DTD declares
with type `ID`, and `lang()` tests the nearest `xml:lang`. Before, both
raised `Mica::XML::XPathError`.

XPath has its thirteenth axis, `namespace`: one node per namespace in scope
on an element, the prefix `xml` included. The nodes work in every
expression, as context nodes and as variables, and refuse edits with
`Mica::Error`. Before, `namespace::` raised `Mica::XML::XPathError`.

XPath positions on the axes `ancestor`, `ancestor-or-self`, `preceding`
and `preceding-sibling` count from the nearest node, as XPath 1.0 section
2.4 requires. When a step started from one node, as in
`/r/f/preceding-sibling::e[1]`, they counted from the farthest one until
now: `[1]` returned the farthest node and `[last()]` the nearest.

**Upgrade note.** Look at each step on these axes that starts from one node
and has a position in its predicate, such as `[1]`, `[2]`, `[last()]` or
`[position() < 3]`. To count in document order as before, put the path up
to it in parentheses: `(/r/f/preceding-sibling::e)[1]`. Steps from several
nodes already counted from the nearest one and need no change.

The work budget: after an edit, the first step that needs the order of the
nodes pays for finding it. A step such as `preceding-sibling::*[2]` no longer
needs it, so a later step can pay instead and need a larger budget than
before.

## 0.10.6 (2026-12-19)

HTTP/2 can send a `content-length` through 18446744073709551615
(`UInt64::MAX`). `Connection#send_headers` used to reject more than 18
digits, even on a response to HEAD. It now preserves leading zeros and
checks the numeric value before queueing HEADERS. HEAD and 304 responses
can end there. Other messages still have to send the declared bytes (#287).

**Upgrade note.** Send one decimal value per field. A comma-separated
value such as `5,5`, previously accepted, now raises `ArgumentError`.
Separate fields must still agree. Incoming lengths keep their 18-digit
limit per list member. `FieldRules.check_outbound_request` and
`FieldRules.check_outbound_response` return an `OutboundResult` with a
`UInt64?` length. Existing receive checks keep their `Int64?` result.

## 0.10.5 (2026-12-18)

Regex reads PCRE2's extended classes `(?[...])` and `\p{Assigned}`,
HTTP/2 checks what it sends with the rules it already applies to what it
receives, `XML::Document` counts large values toward its heap ceiling,
one-shot DEFLATE encoding works past 1 GiB of output, and the encoding
size bounds take and return unsigned sizes. Read the upgrade notes for
`Codec#max_decoded_size` and `#max_encoded_size` and for the HTTP/2
send checks.

- `Mica::Regex` reads PCRE2 10.49's extended character classes
  `(?[...])`: intersection, union, difference, symmetric difference and
  complement (UTS #18 RL1.3). Before, `(?[` raised
  `UnsupportedConstructError`; now it compiles, a malformed one raises
  `SyntaxError` with PCRE2's message and offset, and one whose sets pass
  `max_class_ranges` raises `CompileLimitError`. `max_class_ranges` also
  bounds each operand and intermediate set. New public names:
  `Regex::Parser::MAX_EXTENDED_CLASS_DEPTH` (`15_u8`),
  `Regex::Ast::ExtendedClass`, `Ast::SetOperand`, `Ast::SetOperator`,
  `Ast::SetStep`, `Ast::SetOperation` and
  `Regex::ClassLowering.lower_extended` (#264).

- `\p{Assigned}` and `\P{Assigned}` (any loose spelling) match every code
  point whose general category is not `Cn` (UTS #18 RL1.2). Before, they
  raised `SyntaxError`, as PCRE2 10.49 does; a pattern that must also
  compile on PCRE2 writes `\P{Cn}` (#263).

- Upgrade note: `Encoding::Codec#max_decoded_size` and
  `#max_encoded_size` take `input_size : UInt32` and return `UInt64`
  (were `Int` and `Int64`; a negative size returned a bound of 0 or
  less). Pass `bytes.size.to_u32` (an integer literal needs no change)
  and convert the result with `to_i64` or `to_i32` where an `Int64` was
  expected (#262).

- `Mica::Deflate.encode`, `Mica::Zlib.encode` and `Mica::Gzip.encode`
  return the stream for an input whose output passes 1 GiB (up to
  2,147,483,631 bytes); before, they raised `OverflowError` (#246).

- `Regex::StartFilter` and `Regex::ShortMatch` build their 128- and
  256-byte tables in place instead of copying `StaticArray` values, and
  `ShortMatch` stores its match lengths as `UInt16`, bounded by `BOUND`
  (512); its constructors raise `ArgumentError` for a length past it
  (#225). Matching is unchanged.

- Boundary specs cover the RFC 9113, RFC 7541, RFC 1951/1952, Brotli,
  XML reader, regex parser, compile and search, work budget, Decimal128,
  UTF-8 and encoding limits (#240, #241, #245, #247 to #251, #253 to
  #260); CI runs the 2 GiB specs one example per process (#269, #280),
  `docs/rfc-map.md` cites methods and CI checks every citation (#268,
  #281), heap checks in specs measure more steadily (#243, #266, #278),
  the static-array check reads more shapes (#242), the bug and feature
  forms ask for runnable checks (#239), and macOS CI runs at release time
  (#234, #236 to #238).

- `HTTP2::Connection` checks the DATA it sends against the `content-length`
  its final headers declared (RFC 9113 section 8.1.1), as it already did
  for DATA it receives. `send_data` with bytes past the declared length
  raises `ArgumentError` ("Cannot send DATA on stream 1: content-length 5
  declared, 5 bytes sent and 1 more asked (RFC 9113 section 8.1.1)"), and
  ending the stream short of it (`end_stream`, `send_data` with
  `end_stream`, trailers, or headers with `end_stream`) raises ("Cannot end
  stream 1: content-length 5 declared and 4 bytes sent ..."); nothing is
  queued either way. The count is of bytes queued, so a `send_data` cut
  short by flow control counts only what it sent. The direct-send header
  returns `false` and `reserve_send_credit` gives no credit past the
  declared length. Responses to HEAD and 304 responses are not checked.
  Upgrade: such a message was sent before and the peer reset the stream;
  an application that streams a body of unknown length leaves
  `content-length` out. Requirement `H2-9113-8.1.1-outbound-content-length`.

- `HTTP2::Connection#next_stream_id` raises `HTTP2::ConnectionStateError`
  ("No stream id is left after stream 2147483647; open a new connection")
  once a client has used stream 2^31-1, the largest id RFC 9113 section
  5.1.1 allows. It raised `OverflowError` before. Upgrade: a client that
  opens about a billion streams on one connection rescues
  `ConnectionStateError` (which it already does for
  SETTINGS_MAX_CONCURRENT_STREAMS) and opens a new connection.

- `XML::Document` counts values over 16 KiB, which take an allocation
  each, toward the value heap's ceiling of 2,147,221,504 bytes, beside the
  256 KiB chunks that hold smaller values. Before, only the chunks counted,
  so a document of many large values could hold more than the ceiling. The
  value that would cross it raises `Mica::Error` ("Document text exceeds 2
  GiB"), the same error the chunked path raises, and leaves the document
  unchanged. Upgrade: only a document whose node values add up to about
  2 GiB is affected; it now fails the same way one of small values does.

- `HTTP2::Connection#send_headers` and `#send_trailers` check the block
  they send with the same `HTTP2::FieldRules` check the peer applies (a
  client's request, a server's informational or final response, or
  trailers; RFC 9113 sections 8.2.1 and 8.3). A block that breaks a rule,
  such as a pseudo-header field in trailers, an undefined pseudo-header,
  a pseudo-header after a regular field, or CR, LF or NUL in a value, raises
  `ArgumentError` ("Cannot send trailers on stream 1: Pseudo-header field
  :status in trailers") and queues nothing. Upgrade: such a block was sent
  before and the peer reset the stream; an application that builds header
  lists from untrusted input checks them first or rescues `ArgumentError`.
  Requirement `H2-9113-8.3-outbound`.

- `HTTP2::Connection#send_headers` on a server refuses `:status 101`
  (Switching Protocols), which RFC 9113 section 8.6 forbids in HTTP/2: it
  raises `ArgumentError` ("Cannot send a response on stream 1: :status 101
  is not allowed in HTTP/2 (RFC 9113 section 8.6)") and queues nothing.
  Other 1xx codes (100, 102, 103) still send. Upgrade: a 101 was sent
  before and the peer reset the stream; an application that sends 101
  sends its final response instead. Requirement `H2-9113-8.6-outbound-101`.

## 0.10.4 (2026-12-13)

A WebSocket server over HTTP/2 can take a message in, and send one, with
fewer steps through the core, and `crystal docs` builds again for every
program that requires `mica/hpack`.

- `HTTP2::Connection#receive_lone_data_frame(bytes, stream_id)` takes a
  read that is exactly one plain DATA frame on the stream used last and
  returns its payload, already acknowledged, without an event. The
  windows, counters and WINDOW_UPDATE frames are those of `receive_data`
  and `acknowledge_received_data`; any other read returns nil and changes
  nothing. Requirement `H2-API-lone-data-frame`.
- `HTTP2::Connection#reserve_send_credit(stream_id, most_bytesize)` debits
  both send windows in advance, so a server writes the DATA frames of its
  next messages without calling the core (or taking the lock around it);
  `#return_send_credit` puts back what they did not use. Requirement
  `H2-API-send-credit`.
- `crystal docs` builds again for Mica and for every app that requires
  `mica/hpack`. The private members of `HPACK::Header` moved out of its
  `record` block into a reopening of the struct: a documented private
  constant or method inside a macro block stopped the docs generator at
  `src/mica/hpack/header.cr:19` ("unexpected token: NEWLINE"). CI now
  builds the API docs on every run.

## 0.10.3 (2026-12-08)

The CRC-32 fold tables are built without the CRC-32 instructions, so a
program that uses `Deflate::CRC32` starts on an ARMv8.0 processor that
lacks the optional CRC extension.

- On AArch64, the CRC-32 fold tables are computed without the CRC-32
  instructions. They are built when the program starts, so a program that
  uses `Deflate::CRC32` stopped with SIGILL on an ARMv8.0 processor without
  the optional CRC extension (#52). The tables and the speed of `update`
  are unchanged; the four table constants are now read-only.

## 0.10.2 (2026-12-07)

A small HTTP/2 response takes no lock in the core, and a received DATA
frame on the stream used last skips the stream table.

- `HTTP2::OutboundBin` takes no lock: each of its 64 idle buffers sits in
  an atomic slot of its own, emptied with one swap and filled with one
  compare-and-set. A small response takes 0 locks in the core instead of
  4, and a take and give-back 2.3 ns instead of 11.6 ns (medians of 3
  runs, `bench/http2/outbound_bin_and_data_bench.cr`, Apple M4, release
  build). A connection at rest still holds no outbound buffer, the bin
  still keeps at most 64 of at most 4 KiB, and a buffer comes out empty.
  Requirement `H2-API-outbound-bin-lock-free`.
- A received DATA frame finds the stream used last without a lookup in
  the stream table, as `take_data_frame_header_for_direct_send` does
  since 0.10.1; any other stream is looked up as before, and DATA on
  closed, unknown and reused streams is answered as before. Receiving a
  64-byte message on a lone stream takes 19.7 ns instead of 21.5 ns, and
  on one of 64 open streams 19.7 ns instead of 22.3 ns. Frames that
  alternate between two streams miss every time and cost one extra
  compare and store (23.3/23.8/22.9 ns before, 25.6/22.9/22.9 ns after).
  Received DATA now also sets the stream used last, so direct sends on one
  stream while the peer uploads on another look theirs up each time (about
  2 ns, same results).
  Requirement `H2-API-receive-data-lone-stream`.

## 0.10.1 (2026-12-07)

A server sending WebSocket messages on a lone HTTP/2 stream takes each
DATA frame header faster.

- `HTTP2::Connection#take_data_frame_header_for_direct_send` finds the
  stream it opened or used last without a lookup in the stream table when
  the id matches, and looks any other stream up as before. The connection
  forgets that stream the moment it closes (END_STREAM, RST_STREAM either
  way, a GOAWAY that refuses it), so results and window debits are those
  of the lookup. A server sending WebSocket messages on a lone stream
  takes each frame header in 4.5 ns instead of 6.7 ns
  (`bench/http2/direct_send_bench.cr`, Apple M1 Max, release build);
  on streams alternating ids each call does one extra compare and store
  (`many_alternating`: 7.81/8.86/9.16 ns before, 8.58/9.40/15.15 ns
  after); calls keep allocating nothing. Requirement
  `H2-API-direct-send-lone-stream`.

## 0.10.0 (2026-12-07)

A server can write a DATA frame's payload straight to its socket: the core
debits both send windows and writes the frame header, and the payload never
passes through the outbound buffer.

- New `HTTP2::Connection#take_data_frame_header_for_direct_send(stream_id,
  payload_bytesize, header, end_stream = false)`: for one DATA frame whose
  payload the caller writes to the socket itself, it checks that the
  stream is open for sending with its final headers sent, that the
  payload fits the peer's SETTINGS_MAX_FRAME_SIZE, the stream's send
  window and the connection's, and that no frame waits in the outbound
  queue; then it debits both windows, applies END_STREAM to the stream
  state as `send_data` does, writes the 9-byte frame header into *header*
  and returns `true`. Otherwise it changes nothing and returns `false`.
  The payload never enters the core, so a server (Amber's WebSocket over
  HTTP/2) writes each message from its own buffer with no copy.
  Without *end_stream* a `true` call queues nothing; with *end_stream*,
  closing the stream can queue a connection WINDOW_UPDATE (the credit of
  the oldest closed stream the core kept), which the caller writes after
  its frame. Requirement `H2-API-direct-send`.

## 0.9.0 (2026-12-07)

HTTP/2 requests cost less to decode and to hand to an application: a
server that answers one small request after another makes no new header
list, no new Strings for a literal field the client repeats, and checks
each field's bytes once.

- `HTTP2::Connection#give_back_header_list(list)` is new: the next header
  block is decoded into a `RequestReceived` list the application gave
  back once it is done with it, instead of a new list. The caller must
  keep no other reference it still reads: the list is cleared and
  refilled. A list with room for more than
  `Connection::RETAINED_HEADER_COUNT` (32) fields is let go, and the list
  counts in `retained_bytesize` and `MAX_RETAINED_BYTESIZE`, which grows
  from 22,537 to 23,305 bytes (32 fields of 24 bytes).
- `HPACK::Decoder` checks a literal field without indexing of at most
  `RECENT_LITERAL_MAX_BYTES` (256) bytes as it decodes it. A repeat of one of the `RECENT_LITERAL_COUNT` (8) newest such fields
  (well-formed, not never-indexed, name and value at most
  `RECENT_LITERAL_MAX_BYTES`, 256, as `Header#size`) returns the field
  made before, sharing its Strings. A well-formed literal without indexing of at most 256 bytes is now
  marked `Header#known_well_formed?`; a longer one is checked later, as
  before.
- `HPACK::Decoder` decodes a Huffman string into a kept scratch buffer (at
  most `HUFFMAN_SCRATCH_MAX_BYTES`, 4 KiB) and makes a String of its exact
  size, one allocation instead of two.
- `HPACK::Encoder` remembers the `RECENT_FIELD_COUNT` (8) fields it sent
  lately as an index, so a repeated response field (`:status` 200, a
  content type) is found by a byte compare instead of two hash lookups;
  a dynamic entry larger than `RECENT_FIELD_MAX_BYTES` (256) is not kept.
  The bytes on the wire are unchanged.
- `HPACK::Header#fits_http1_field_syntax?` is new. The scan that marks a
  field `known_well_formed?` also records whether every name byte after
  an optional leading colon is an RFC 9110 token character and every
  value byte is HTAB, SP, a visible ASCII character or 0x80 to 0xff: the
  rules `HTTP::Headers#add` checks. A server that copies request fields
  into `HTTP::Headers` can skip that second check for a field that fits.
  Static-table fields fit.
- The HPACK coder state (the decoder's Huffman scratch and recent
  literals, the encoder's recent fields) is outside
  `MAX_RETAINED_BYTESIZE`, as the dynamic tables are: at most
  4,096 + 8 * 256 + 8 * 256 bytes beyond the tables, plus the two
  rings' eight-entry arrays.
- `Mica::VERSION` reads 0.9.0.

## 0.8.0 (2026-12-06)

An HTTP/2 connection at rest holds no outbound buffer, and the block form
of `Mica::HTTP2::Connection#receive_data` lends DATA payloads instead of
copying each one, so a server holding many WebSockets over HTTP/2 keeps
and allocates about what an HTTP/1.1 server does per connection.

- **Contract change: `HTTP2::DataReceived#data` from the block form is
  lent.** A `DataReceived` yielded by `receive_data(bytes) { ... }` whose
  DATA frame lay whole in *bytes* has a `#data` that views *bytes*: it is
  valid only while the caller leaves *bytes* unchanged. **A receiver of
  the block form that keeps `data` past its next read into that buffer
  must copy it first.** A DATA frame that arrived in pieces still gets a
  copy of its own, and `receive_data(bytes)` without a block still gives
  every `DataReceived` its own copy. 0.6.0 and 0.7.0 documented `#data`
  as the event's own copy in both forms. See `docs/http2.md` and
  requirement `H2-API-lent-data`.
- `HTTP2::FrameParser.new` takes `lends_data_payloads:` (off by default),
  and `#lends_data_payloads?` / `#lends_data_payloads=` read and change it:
  with it on, the payload of a DATA frame parsed from a chunk
  `#feed_in_place` lends is a view of that chunk. Frames completed from the
  parser's own buffer, and every frame fed through `#feed`, still get
  copies.
- New `HTTP2::OutboundBin`: outbound and header-block buffers shared by
  every connection in the process (Mutex-guarded, at most
  `MAX_IDLE_BUFFERS` = 64 idle buffers of at most
  `Connection::RETAINED_BUFFER_BYTESIZE` = 4 KiB). A connection takes one
  when it queues its first frame after a write and gives it back once
  `data_to_send` with a block has yielded it; the header-block buffer is
  taken and given back inside each header block written. `data_to_send`
  without a block now returns a copy the caller owns and gives its buffer
  back too, so a client that flushes that way never drains the bin. The
  connection's spare outbound buffer is gone.
- The frame parser's carry-over is sized to the one incomplete frame and
  let go once that frame is parsed (it kept up to 4 KiB before).
- `Connection::MAX_RETAINED_BYTESIZE`, the most reused storage a connection
  keeps at rest, drops from 34,825 to 22,537 bytes: two event lists (2 x
  64 x 48) and one full-size frame still arriving (9 + 16,384).
- `HPACK::Encoder` makes its set of never-indexed names only for names
  other than the defaults (or when `#never_indexed_names` asks), and its
  insertion tables at its first dynamic-table insertion: 338 bytes less
  per connection that sends only static-table fields.
- `Mica::VERSION` reads 0.8.0.

## 0.7.0 (2026-12-05)

`Mica::HTTP2::Connection` parses each read where it lies instead of
copying it into the frame parser first, so a connection whose reads hold
whole frames keeps no parser buffer at all, and one receiving a frame in
pieces keeps that one frame.

- `HTTP2::FrameParser#feed_in_place(bytes, &)` is new: inside its block,
  `#next_frame` returns the frames *bytes* complete, viewing *bytes*
  themselves. Frames, and field blocks lent with `lends_field_blocks`, are
  valid only inside the block; when it returns (or raises) the bytes of a
  frame still incomplete are copied into the parser's own buffer, so the
  caller may reuse *bytes* afterward. When a frame already waits for more
  bytes, only the bytes that complete it are copied and the rest of the
  chunk is parsed in place. The parser's buffer is sized to the one frame
  it waits for (at most `FRAME_HEADER_SIZE` + `FrameLimits#max_frame_size`
  bytes, 16,393 with the default), not grown by doubling, and `#feed`
  is unchanged. `HTTP2::Connection#receive_data` uses it.
- `HTTP2::FrameParser::RETAINED_BUFFER_BYTESIZE` (4,096) is new: a drained
  parser buffer larger than it is let go. A parser no longer allocates a
  16,393-byte buffer when it is made.
- `HTTP2::Connection::MAX_RETAINED_BYTESIZE` changes from 18,432 to 34,825
  bytes (34 KiB): three outbound and header-block buffers of 4 KiB, two
  event lists, and now the frame parser's buffer, which holds at most one
  16,393-byte frame while that frame arrives in pieces (with the default
  SETTINGS_MAX_FRAME_SIZE every preset advertises). It is the bound between
  calls on an open connection, the parser's buffer included. With no frame
  in progress the parser keeps at most 4,096 bytes, so the connection
  keeps at most 22,528; 0.6.0 counted 18,432 but left out the parser's
  16,393-byte buffer, which it always kept.
- `HTTP2::GoawayFrame#debug_data`, like every DATA and PUSH_PROMISE
  payload, is the frame's own copy, so a `ConnectionTerminated` event's
  `additional_data` keeps the peer's debug data after the read it came in
  is reused.

- `Mica::VERSION` reads 0.7.0.

## 0.6.0 (2026-12-05)

`Mica::HTTP2::Connection` costs less per request. Block forms of
`receive_data` and `data_to_send` reuse the core's event lists and
outbound buffers, keeping at most 18 KiB on an idle connection. A
connection that serves one stream at a time reuses the closed stream's
object. Every connection decodes a header block straight from the
parser's buffer when it arrives in one frame, and checks the syntax of a
field taken from an HPACK table once per connection instead of once per
request; a literal field is still checked every time. The forms without
a block, and every existing behavior, are unchanged.

- `HTTP2::Connection#receive_data` and `#data_to_send` take a block that
  reuses the core's buffers: the block form of `receive_data` yields the
  events instead of returning a new `Array` per call, and the block form of
  `data_to_send` yields the queued bytes from one of two outbound buffers
  that it reuses in turn instead of making a new `IO::Memory` per write, so
  frames queued from inside the block come out of the next call. Header
  blocks are encoded into one reused buffer per connection instead of a
  new `IO::Memory` per block. A buffer grown past
  `Connection::RETAINED_BUFFER_BYTESIZE` (4 KiB), or an event list with room
  for more than `Connection::RETAINED_EVENT_COUNT` (64) events, is let go
  after use, so an idle connection keeps at most
  `Connection::MAX_RETAINED_BYTESIZE` (18 KiB: three buffers and two event
  lists) of them. The forms without a block are unchanged.

- A header field is scanned for the RFC 9113 section 8.2.1 syntax rules
  once per connection, not once per request: `HPACK::Header` carries
  `known_well_formed?`, which every `StaticTable` entry has and a
  `Decoder` sets on a well-formed field it adds to its dynamic table, and
  `HTTP2::FieldRules.field_violation` skips the scan for a marked field.
  A literal field is still scanned in full, and a malformed one is still
  refused, also when a later block names it by index. The scan itself
  moved to `HPACK::Header#syntax_violation`. The mark is internal and set
  only by `HPACK::Header#with_syntax_checked`: `.new` and `#copy_with`
  return an unmarked field, and `==` and `hash` ignore it.
  `HTTP2::DataReceived#data` is documented as the event's own copy, which
  a receiver may keep without copying.

- `HTTP2::Connection` costs less per stream on a connection that runs
  one stream at a time: a closed stream's object opens the next stream
  the peer starts, the last `CLOSED_STREAMS_KEPT` closed streams are
  remembered in a ring instead of a `Hash` (the same RFC 9113 section 5.1
  answers, the same limit), header blocks are decoded straight from the
  frame parser's buffer (`FrameParser.new` takes `lends_field_blocks:`;
  off unless asked), and `FieldRules.check_request` reads
  `content-length` in place, so a well-formed request is checked without
  allocating. A server that answers one request per read allocates about
  half as much in the core per request.

- `Mica::VERSION` reads 0.6.0.

## 0.5.0 (2026-12-04)

`Mica::HTTP2` speaks extended CONNECT (RFC 8441), so a server built on
the core can carry WebSockets over HTTP/2; it stays off until a
server's `ConnectionLimits` turn it on. The large startup tables are
now read-only, so a stray write raises instead of corrupting every
checksum in the process, and the static-array check finds more of the
forms that would copy a table at startup.

- `Mica::HTTP2` speaks extended CONNECT (RFC 8441), which carries
  WebSockets over HTTP/2. `ConnectionLimits#allows_extended_connect?`
  (off in every preset; set it with `ConnectionLimits.custom`) makes a
  server send SETTINGS_ENABLE_CONNECT_PROTOCOL 1 and accept a CONNECT
  request with `:protocol`, which must then carry `:scheme`, `:path` and
  `:authority` too. `:protocol` on any other method, twice, or to a
  server that did not send the setting is still a PROTOCOL_ERROR stream
  reset (`FieldRules.check_request` takes `allows_extended_connect:`).
  `Connection#allows_extended_connect?` is true on a server connection
  whose limits allow it. A client connection raises
  `ConnectionStateError` when asked to send `:protocol` before the
  server's setting arrived, and a peer that takes the setting back from 1
  to 0 ends the connection with PROTOCOL_ERROR.
- `Deflate::CRC32::TABLES`, `Core::UTF8`'s validation table,
  `Brotli::Encode::LOG2_TABLE` and `Deflate::BlockWriter::FIXED_TABLES`
  are read-only `Slice`s over their static storage, so a stray write in a
  program raises instead of corrupting every CRC-32, gzip trailer or
  fixed-code block in the process. `FIXED_TABLES` is a `Slice` of one
  `SymbolTables` instead of a writable pointer. The bytes are unchanged,
  and `spec/core/startup_tables_spec.cr` checks that each table is
  read-only and outside the collector's heap.
- `scripts/check_static_array_constants.cr` also finds a typed class
  variable with an initializer, a value chosen by `if`, `unless`, `case`
  or a ternary, a StaticArray in a nested struct field or in a `record`,
  and tables made by `class_getter`, `class_property` and `class_setter`.
  It resolves struct, constant and method names through the enclosing
  namespaces instead of by short name, passes over a line only for a
  marker on that line or on a comment-only line above it, and names in
  its header what it still does not see. Its header now recommends the
  static-storage form.
- The 0.4.2 entry gives `FIXED_TABLES` as 2,172 bytes (the whole
  `SymbolTables`), not 2,168.
- `Mica::VERSION` reads 0.5.0.

## 0.4.2 (2026-12-04)

Release builds of programs that use Mica compile in about half the time
and come out about 69 KiB smaller: no table is copied into place one
element at a time at program start any more.

- Every constant that held more than 1 KiB as a `StaticArray` or a
  `Bytes` literal is now built in place. LLVM copies a large
  `StaticArray` value one element at a time, and release builds inline
  those copies into `__crystal_main`, which cost seconds of instruction
  selection and tens of kilobytes of code. Computed tables are filled in
  place in static storage (an uninitialized class variable) and read
  through a `Slice` (`Deflate::CRC32::TABLES`, 8 KiB; `Core::UTF8`'s
  validation table and `Brotli::Encode::LOG2_TABLE`, 2 KiB each), so they
  stay outside the collector's heap as before; literal tables are
  `Slice.literal` read-only data
  (`Brotli::Encode::DictionarySearch::FROZEN`, `HPACK::Huffman::CODES`,
  `Brotli::Tables::CONTEXT_LOOKUP`, and
  `XML::ComposingCharacters::RANGES`, now a flat list of first and last
  code points). `Deflate::BlockWriter::FIXED_TABLES` (2,172 bytes) is
  filled in static storage the same way and is now a pointer to it, so a
  fixed-code block no longer copies it either. The two generators print
  the new forms and reproduce the committed files byte for byte.
- `scripts/check_static_array_constants.cr` reports any constant, class
  variable or return type that builds more than 1,024 bytes of
  `StaticArray` by value, and any `Bytes` or `Slice` literal over the
  same size; a line marked `# mica: static array by value` is exempt. Its
  spec runs it over fixtures and over `src`, so `crystal spec` fails on a
  new one. `spec/core/startup_tables_spec.cr` checks that the computed
  tables stay outside the collector's heap.
- On m4-mini-02 (Apple M4, crystal-alpha 1.22.3), a release build of a
  small program that uses Regex, YAML, an encoding, gzip, CRC-32 and
  Adler-32 went from 11.29-11.43 s (median 11.29 s) to 5.71-6.04 s
  (median 5.78 s) over three alternating builds each with an empty
  cache, and the binary from 2,813,912 to 2,743,416 bytes, with the same
  output (0.4.1 at ff1d1a55, 0.4.2 at 31bcc5b4). The bytes of every
  converted table, CRC-32 and Adler-32 at every length up to 4,096 at 16
  offsets, and gzip, zlib, Brotli and HPACK output are identical to
  0.4.1.
- `Brotli::Tables::TRANSFORMS` (121 `Transform` structs in an `Array`
  literal) is still built at startup; it is an `Array`, not a
  `StaticArray`, and is left for a later release.

## 0.4.1 (2026-12-04)

Release builds of programs that use CRC-32 on AArch64 (gzip, or
`Mica::Deflate::CRC32` directly) compile faster and come out smaller, and
the follow-ups to the 0.4.0 review.

- The CRC-32 fold tables on AArch64 are built as `Slice`s instead of
  4 KiB `StaticArray` return values. A `StaticArray` returned by value is
  moved one element at a time in the IR, which gave `shift_tables` and the
  four constants' initializers basic blocks of thousands of instructions
  and seconds of instruction selection in every release build. On
  m4-mini-02 (Apple M4, crystal-alpha 1.22.3), a release build of a small
  gzip program went from 11.35-13.42 s (median 12.56 s) to 9.43-10.26 s
  (median 9.98 s) over three alternating cold builds each, and the binary
  from 1,246,456 to 1,178,920-1,178,936 bytes, with the same output and
  CRC-32. The tables are still built once, at program start, as before;
  they are now 16 KiB of heap instead of static data. The compiler fork
  carried this change as crimson-knight/crystal 9bc18630d.
- `conformance/encoding/fetch_vectors.rb` checks each download's sha256 at
  the URL that served it and moves to the next URL (the bminor/glibc
  mirror for glibc files) when the bytes differ, so a 200 page that is not
  the file no longer ends the run; it also retries on DNS failures
  (`SocketError`) and malformed HTTP responses (`Net::HTTPBadResponse`).
- The Crystal 1.20.0 check is written once, as
  `Core::ProcessorKernels::TARGET_FEATURE_ANNOTATION_AVAILABLE`, which both
  the AVX2 build of Adler-32 and `HAS_AVX2` read, and CI runs the whole
  suite on Crystal 1.20.0 again beside the 1.19.0 floor and 1.21.0.
- The 0.4.0 entry below no longer says that every codec is faster than
  glibc iconv on Linux, and says what CI showed about the Crystal floor.

## 0.4.0 (2026-12-04)

Adds the HTTP/2 connection core, exact decimals and money, and three more
iconv encodings; makes the encodings, the YAML emitter and Brotli faster on
Linux; picks the CRC-32 and Adler-32 kernels per processor at startup; and
declares Crystal 1.19.0, the lowest version CI tests, so Amber and Grant
can depend on Mica as a shard.

- `crystal:` in shard.yml is now `">= 1.19.0, < 2.0.0"` (it was
  `">= 1.21.0, < 2.0.0"`). CI runs the whole spec suite on Crystal 1.19.0,
  installed from its release tarball and checked by sha256, beside the
  existing 1.21.0 job. Two changes make that build: `IO::Memory` takes
  read-only positionally (the keyword is `writeable` before 1.21), and the
  AVX2 build of Adler-32 needs Crystal 1.20 or later for its
  `TargetFeature` annotation, so older compilers run the generic body
  (`ProcessorKernels::HAS_AVX2` is false there).
- `Mica::HTTP2::Connection` is the sans-IO core of one HTTP/2 connection
  (milestone H2.3): bytes in, events out, with RFC 9113 stream states,
  SETTINGS, flow control, GOAWAY, one HPACK decoder and encoder, and
  required `ConnectionLimits` that stop rapid reset, made-you-reset,
  control-frame and CONTINUATION floods and HPACK bombs. h2spec v2.6.0
  passes 146 of 146 (147 of 147 with `--strict`), every h2spec case is
  replayed as a spec, and 2,000,000 fuzzed sequences end with 0 failures.
  `scripts/vendor_into.rb` gains the `http2` component and takes a
  comma-separated list of components (#48).
- `Mica::Decimal128`, `Mica::Currency` and `Mica::Money` (#46, below).
- CP874, MACCYRILLIC and CP932 for `LabelRule::IconvCompatible` (#47,
  below).
- `Mica::Encoding` closes the slower rows of the Linux comparison against
  glibc iconv (#40 has the measurements): ASCII runs by words, inline
  UTF-8 decoding, and table-driven encoders for the CJK encodings. Two
  chunking bugs fixed on the way: the UTF-16 decoder's offset after an
  unpaired lead surrogate split across calls (Fatal mode), and EUC-JP
  input ending inside `8F xx` leaving a reused decoder in JIS X 0212
  (#40).
- The YAML emitter that stdlib `to_yaml` uses under `-Duse_mica` writes in
  bulk and analyzes scalars from a table: 1.29× libyaml 0.2.5's speed on
  Linux aarch64 and x86-64 and 1.62× on macOS arm64 (it was 0.85× on
  Linux), with 0 disagreements against libyaml over 2,400,000 cases (#41,
  #42).
- The Brotli encoder is at least as fast as libbrotlienc 1.1.0 on Linux
  x86-64 and aarch64 at qualities 5, 9 and 11 (1.05× to 1.15×) and still
  writes the same bytes (#43). The decoder goes from 0.81× to 1.07×-1.10×
  libbrotlidec one-shot on Xeon 6975P-C and EPYC 7763 (#44).
- `Mica::Core::ProcessorKernels` picks each checksum kernel once at
  startup: CRC-32 on `pclmulqdq` on x86-64 and the ARMv8 CRC instructions
  on Linux AArch64 too, Adler-32 on AVX2 and on Advanced SIMD. Results are
  bit-identical to the generic bodies; `-Dmica_generic_kernels` builds the
  generic bodies alone (#45).
- `conformance/encoding/fetch_vectors.rb` tries each URL three times and
  fetches the glibc tables from the bminor/glibc mirror at the same commit
  when sourceware.org refuses; the sha256 check is unchanged.
- `Mica::VERSION` reads 0.4.0.

The entries below cover #47 and #46 in detail; the pull requests give the
others' measurements.

Adds CP874, MACCYRILLIC and CP932 for `LabelRule::IconvCompatible`, each
converting exactly as glibc's iconv does (tables generated from glibc
2.43's IBM874 and MAC-UK charmaps and `iconvdata/CP932.irreversible`,
pinned by commit and sha256), plus glibc's other names for the encodings
Mica already converts exactly as glibc does (`LATIN9`, `CP912`,
`OSF00010002` and so on). Amber V2 hands these three names to
`IO#set_encoding` for forms posted in windows-874, x-mac-cyrillic and
Shift_JIS (crimson-knight/crystal#112).

Adds exact decimals and money, `Mica::Decimal128`, `Mica::Currency` and
`Mica::Money` (`require "mica/decimal"`, docs/decimal.md), with no C
library: a program that uses them links no libgmp.

- `Decimal128`: an `Int128` coefficient and a scale of 0 to 38. `+ - *`
  are exact and raise `OverflowError` past 38 digits; `divide`, `round`
  and `rescale` take a scale and a `RoundingMode` (ties away, ties even,
  floor, ceiling, truncate, unnecessary). Equality and hashing go by
  value (`12.30 == 12.3`). Arithmetic, comparison and rounding allocate
  nothing. A differential of 1,000,000 seeded operations against
  `BigDecimal` shows 0 differences (`scripts/decimal_differential.cr`).
- `Currency`: the ISO 4217 list published 2026-09-17, 178 codes, generated
  by `scripts/generate_currency_table.rb` from a sha256-pinned snapshot.
- `Money`: arithmetic only between equal currencies, rounding to the minor
  unit, and `allocate`/`split` that never lose or invent a minor unit.
- Opt-in `mica/decimal/json`, `mica/decimal/yaml` and `mica/decimal/big`.
- `scripts/vendor_into.rb` gains the `decimal` component;
  `scripts/check_linkage.sh` proves a decimal program links no libgmp.

## 0.3.0 (2026-11-24)

Adds YAML, DEFLATE (Inflate and the encoders), Brotli, the WHATWG Encoding
Standard, and the HTTP/2 frame codec with HPACK, all in pure Crystal. A
program that uses them links no libyaml, libz, libbrotli or libiconv.
`Mica::Regex` and `Mica::XML` carry over from 0.2.0.

- `Mica::YAML` reads and writes YAML 1.2 and the libyaml dialect (#20).
- `Mica::Deflate`, `Mica::Zlib` and `Mica::Gzip` decode (#18, #23, #29) and
  encode (#22); the readers can stop at the end of the stream and the raw
  reader and writer take a preset dictionary (#38), which crystal-alpha's
  `Compress` needs to run on Mica.
- `Mica::Brotli` decodes (#31, #35) and encodes at qualities 0 to 11 (#32),
  writing the same bytes as libbrotlienc 1.2.1 at qualities 5 to 11 (#36,
  #37); a writer closed before its first metablock sizes its tables to the
  body (#34).
- `Mica::Encoding` implements the WHATWG Encoding Standard, CJK included,
  plus the iconv names `String#encode` and `IO#set_encoding` use (#33).
- `Mica::HTTP2` parses and writes the RFC 9113 frames and `Mica::HPACK`
  encodes and decodes header blocks, both without I/O (#30).
- `scripts/vendor_into.rb` places a pinned copy of one component in another
  project (#24); `scripts/check_regex_literals.cr` finds patterns a
  Mica-default compiler refuses (#25).
- Fixes: streaming encoders no longer leak through a finalization cycle
  (#26); CRC-32 builds on Apple silicon with the stock compiler (#27); an
  unclosed writer's tables are freed on x86_64 (#28).
- `Mica::VERSION` reads 0.3.0.

The entries below give each change with its measurements.


Speeds up Brotli decoding. Against libbrotlidec 1.2.1 over 36 cases on an
Apple M4 Mac mini (m4-mini-01, 10 interleaved rounds), one-shot decoding
goes from 1.04× slower to 1.06× as fast and streaming from 1.06× slower to
1.04× as fast (geometric means; tables in `docs/brotli.md`):

- The output ring is allocated without zeroing, sized exactly for the last
  metablock when streaming too, and kept (up to 4 MiB) by a released
  streaming decoder, so a large-enough ring grows in place.
- Prefix code tables fill only `1 << max_length` root entries and repeat
  them; complex codes count their symbols in locals.
- Dictionary words with a plain transform go straight into the ring.
- The fast command loop keeps block counts, the last four distances, the
  metablock length left, the command tree and the output stop in locals,
  and decodes runs of literals of a one-tree block without per-literal
  checks; which block types use one tree is worked out once per header.
- Still slower: 13 one-shot and 15 streaming cases, all at quality 11 but
  one (`html_1m` at quality 5), the slowest 1.08× slower one-shot and
  1.14× slower streaming (alice29); run-to-run spread is a few percent per
  case. Context-modeled literal decoding is where the time goes.

Adds the HTTP/2 frame codec, `Mica::HTTP2` (milestone H2.1), and HPACK,
`Mica::HPACK` (H2.2), without I/O (docs/http2.md):

- `FrameParser` checks the client preface and parses the 10 RFC 9113
  frame types from chunks of any size, with every frame-level rule raising
  a `FrameError` that carries its RFC 9113 error code and whether the
  connection or the stream must close; frames serialize back to the same
  bytes. Required `FrameLimits` cap the frame size and each header block
  (bytes and CONTINUATION frames).
- `HPACK::Decoder` takes required `DecodeLimits` (decoded list, encoded
  block, table size, work); an HPACK bomb stops at the list limit with the
  table intact. `HPACK::Encoder` is deterministic and sends cookies and
  credentials as never-indexed literals.
- All 16 RFC 7541 Appendix C examples in both directions and all 446
  hpack-test-case stories (47,142 blocks) pass. Against nghttp2 1.71.0:
  1,000,000 Mica-encoded lists decode in nghttp2, 1,000,000
  nghttp2-encoded lists decode in Mica, and 2,000,000 random and mutated
  blocks get the same verdict from both, with 0 disagreements; 2,000,000
  fuzzed frame streams and header blocks raised only Mica errors.
- HPACK decoding over the whole hpack-test-case corpus (548,382 fields,
  8,436,756 block bytes) is 1.37× as fast as nghttp2 1.71.0 on an Apple M4
  Mac mini (m4-mini-01; median of 10 interleaved rounds, bootstrap 95%
  interval 1.34× to 1.44×): 368.4 MB/s against 268.5 MB/s.

Speeds up Inflate (milestone Z3). Against system zlib 1.2.12 over 93
cases, one-shot decoding goes from 1.02× to 1.09× as fast and streaming
from 1.08× to 1.12× as fast (geometric means; per case in
docs/benchmarks.md, "Z3 run: every case"):

- The fast loop comes in two builds: one for runs with no history behind
  the output (one-shot decodes and the inflater's own buffer), which
  checks a back reference against the output alone, and one for reads
  straight into a caller's slice, which may reach into the history.
- A back reference the careful path finishes is copied in whole pieces
  instead of a byte at a time.
- 19 one-shot cases are still slower than zlib (the slowest 1.21×
  slower), and one streaming case 1.01× slower. The decoder passed a
  2,000,000-case differential campaign against zlib with 0
  disagreements, and the encoder a 1,000,000-case round trip with 0
  failures.

Fixes a crash on x86_64: the guard that frees an unclosed writer's tables
had a finalizer whose last expression returned its `StaticArray`, so the
compiler gave the finalizer a hidden result pointer in the first argument
register, where the collector passes the object. The finalizer then ran
with a null `self` ("Invalid memory access at address 0x8" inside
`ReleaseGuard#finalize`). It now returns nil. Apple silicon passes that
pointer in a register of its own, which is why only x86_64 crashed.

Builds the CRC-32 for Apple silicon with the stock Crystal compiler. The
CRC32X and CRC32B instructions are now inline assembly that enables the
CRC extension itself; the LLVM intrinsics they replace stopped the build
("Cannot select: intrinsic %llvm.aarch64.crc32x") wherever the target CPU
did not declare that extension, which a default macOS build does not. CI
now runs the Deflate specs on macOS with the stock compiler too.

Fixes a leak in the streaming encoders: a `Deflate::Writer`, `Zlib::Writer`
or `Gzip::Writer` that was dropped without `close` kept its 270 KB of
tables when its destination referred back to the writer (a response whose
output is the writer), because the collector does not finalize an object it
reaches from itself. The tables now belong to a guard that holds addresses
only, which the collector finalizes in every case.

Adds `scripts/vendor_into.rb`: it places a pinned copy of one Mica component
(today `deflate`: `Mica::Deflate`, `Mica::Zlib` and `Mica::Gzip` with
`Mica::Core`) inside a library that cannot name the Mica shard as a
dependency, under that library's namespace (`Amber::Mica::Gzip`), with a
manifest of the commit and each file's sha256. `--check` fails on a file
that is missing, extra or edited.

Adds YAML (milestone M4): `Mica::YAML` reads and writes YAML in pure
Crystal.

- `PullParser` (events), `compose` (the node graph), `parse` and
  `parse_all` (values under the core, JSON or failsafe schema, with `<<`
  merge keys) and `Emitter`. Sources are a `String`, `Bytes` or `IO` in
  UTF-8, UTF-16 or UTF-32.
- Two dialects: YAML 1.2.2, which passes all 402 cases of the official
  yaml-test-suite (`data-2022-01-17`), and libyaml 0.2.5, which gives
  libyaml's events, marks and error messages (0 disagreements with
  libyaml over the differential campaigns; see `docs/yaml.md`).
- Every parse takes required `limits:` (`ParseLimits`: `max_input_bytes`,
  `max_depth`, `max_nodes`, `max_alias_expansion` and the work budget;
  presets `CONFIG_FILE`, `UNTRUSTED`, `TRUSTED_FILE`, `LIBYAML`) and a
  required `timeout:`. Aliases are shared nodes, and alias and merge
  expansion is counted and capped, which covers the billion-laughs case
  of GHSA-gmv7-hhm8-cxj5.
- The emitter writes the bytes libyaml 0.2.5 writes for the same events.
- Benchmarks against libyaml on Kubernetes, GitHub Actions, shard and
  Amber configuration files (`bench/yaml/`), and a linkage check: a
  Mica YAML program links no libyaml (`scripts/check_linkage.sh`).

Adds Inflate (compression milestone Z1): `Mica::Deflate`, `Mica::Zlib` and
`Mica::Gzip` decode raw DEFLATE (RFC 1951), zlib (RFC 1950) and gzip
(RFC 1952) in pure Crystal.

- One-shot (`decode`) and streaming (`Reader`, an `IO`) APIs. Every decode
  takes required `limits:` (`DecodeLimits`: `max_output_bytes`,
  `max_ratio`, `max_window_bytes`, `max_members`, `max_metadata_bytes` and
  the work budget; presets `REQUEST_BODY`, `HTTP_CLIENT_RESPONSE`,
  `WEBSOCKET_MESSAGE`, `TRUSTED_ASSET`) and a required `timeout:`. Limits
  raise `DecodeLimitError` before the bytes they guard are written.
- Stored, fixed and dynamic blocks; zlib FCHECK, CINFO, preset
  dictionaries and Adler-32; gzip multi-member, FEXTRA, FNAME, FCOMMENT,
  FHCRC, CRC-32 and ISIZE. Malformed streams raise
  `MalformedStreamError`, `TruncatedStreamError` or `ChecksumError` with
  the byte offset.
- Differential fuzzing against system zlib, a zip-bomb and malformed
  corpus, a port of zlib's `test/infcover.c`, and benchmarks against zlib
  (`bench/deflate/`).
- A Mica Inflate program links no libz (`scripts/check_linkage.sh`).
- Decoder speed: a spare decoder (tables and buffers) is reused by the next
  decode; Huffman tables are two-level 32-bit entries built in canonical
  order; the fast loop keeps 64 bits of input and looks the next entry up
  before each refill and each copy; CRC-32 uses the ARMv8 CRC instructions
  in three streams; a `Reader` decodes straight into a slice of 32 KiB or
  more; a one-shot result over 160 KiB is sized from the ratio the stream
  has shown. Every limit is enforced where it was. Numbers against zlib:
  `docs/benchmarks.md`, "Inflate".

Adds the Deflate encoders (compression milestone Z2): `Mica::Deflate`,
`Mica::Zlib` and `Mica::Gzip` encode raw DEFLATE, zlib and gzip in pure
Crystal, so a program that compresses with Mica links no libz.

- One-shot (`encode(input, level: 6)`) and streaming (`Writer`, an `IO`
  with `write`, `flush` for a sync flush, `full_flush` and `close`) APIs at
  levels 0 to 9. `Zlib.encode` and `Zlib::Writer` take a preset
  `dictionary:`; `Gzip.encode` and `Gzip::Writer` take a `header:`
  (default: modification time 0 and operating system 255, so the output is
  reproducible).
- zlib's algorithm and level table: a 32 KiB history, hash chains, greedy
  matching at levels 1 to 3 and lazy matching at 4 to 9, blocks of 16,383
  symbols written as the smallest of stored, fixed and dynamic Huffman.
  Against system zlib 1.2.12 over 31 files (Canterbury, Silesia and HTTP
  bodies), the corpus total is 0.9998, 0.9996 and 0.9995 times zlib's size
  at levels 1, 6 and 9, and the geometric-mean speed is 1.46, 1.30 and
  1.21 times zlib's one-shot and 1.27, 1.21 and 1.13 times streaming.
  Bodies of about 1 KiB are slower than zlib (0.58 to 0.84 times its
  speed); `docs/benchmarks.md` lists every slower case.
- A streaming encoder holds 294,992 bytes (288 KiB) at any level from 1 to
  9, however long the stream is.
- Round-trip fuzzing through system zlib and Mica's decoder
  (`fuzz/deflate_encode_campaign.cr`), a block-level reader in the specs
  that checks what was written, and benchmarks against system zlib at
  levels 1, 6 and 9 (`bench/deflate_encode/`; results in
  `docs/benchmarks.md`).
- `scripts/check_linkage.sh` also checks a minimal encoder program.

Adds `scripts/check_regex_literals.cr`, which checks every regex in a tree
of Crystal source against the Crystal dialect and exits 1 when a pattern
uses a construct Mica leaves out (lookaround, backreferences, atomic
groups, possessive quantifiers, `\K` and the others in docs/regex.md,
"Excluded constructs"). It reads literals, interpolated literals,
`Regex.new` with a string literal, literals in macro expressions and the
text of macro bodies, including code no spec reaches. Libraries run it in
CI so a pattern that stops a build on a Mica-default compiler is caught
before release.

## 0.2.0 (2026-11-21)

Adds `Mica::Regex`, a regular expression engine in pure Crystal. XML parsing
is unchanged from 0.1.1.

- Every search runs in time linear in the haystack, under a work budget
  (`SearchLimits`) and an optional deadline. Backreferences, lookaround and
  the other backtracking-only constructs are refused by name at compile time.
- The Crystal dialect reads patterns as Crystal's stdlib `Regex` does
  (PCRE2 10.49 syntax with `UTF | UCP | DUPNAMES`), with Unicode 17 classes
  and case folding.
- Engines: Pike VM, bounded backtracker, forward and reverse lazy DFAs,
  one-pass DFA, and literal prefilters, chosen per pattern.
- `Mica::Regex::Expression` follows stdlib `Regex` method for method, with
  required compile and search limits; allocation-free `search_span`,
  `search_groups` and `each_span`.
- `Mica::Regex.static` compiles a pattern while the application builds; its
  tables are read-only data and its searches allocate nothing.
- `CachePool` caps lazy-DFA caches and Pike VM workspaces process-wide
  (64 MiB by default) and keeps its member list bounded.
- A Mica::Regex program links no PCRE2 (`scripts/check_linkage.sh`).
  Crystal's stdlib `Regex` still uses PCRE2; Mica is used through its own API.
- `Mica::VERSION` reads 0.2.0.

Merged in #5, which carries #2 to #4, #7 to #12 and #14 to #16.

## 0.1.1 (2026-11-06)

- First CI: formatting and the full spec suite.
- Assistant docs: `minecart install` copies the README and format guide into
  an application.
- `Mica::VERSION` is a literal, so Mica compiles on a machine that has only
  Minecart.

## 0.1.0 (2026-11-01)

- First release: XML 1.0 and 1.1 with Namespaces, a streaming reader, DOM,
  builder and XPath 1.0.
