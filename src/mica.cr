# Mica is a family of pure-Crystal parsers. Each format lives in its own
# namespace (`Mica::XML` today) and shares the machinery in `Mica::Core`:
# positioned errors, encodings, buffered input, safety limits, and a work
# budget with an optional deadline that keeps every parse linear in its
# input. No format needs a C library, and none reads the network or file
# system while parsing.
module Mica
  VERSION = "0.10.3"
end

require "./mica/core"
require "./mica/xml"
require "./mica/regex"
require "./mica/deflate"
require "./mica/brotli"
require "./mica/yaml"
require "./mica/hpack"
require "./mica/http2"
require "./mica/encoding"
require "./mica/decimal"
