# QUIC interop server

A one-port QUIC v1 server for interop runs against outside clients. It runs
`Mica::QUIC::ServerConnection` over a UDP socket with Beryl's QUIC-TLS
(RFC 9001) as the crypto, and writes one JSON line per datagram and per
connection event. It is a test harness, not a library: it is its own shard
project, so Mica's own manifest keeps no dependency on Beryl.

```sh
cd interop/quic
shards-alpha install --frozen
crystal-alpha build src/quic_interop_server.cr -o quic_interop_server
./quic_interop_server 4433 server_certificate.pem server_private.pem events.jsonl 15
# in another shell, with curl built with ngtcp2:
QLOGDIR=qlog curl -v --http3-only --cacert server_certificate.pem https://localhost:4433/
```

`run_with_curl.sh` does the whole run on a Mac with Homebrew's curl (ngtcp2),
from a folder that holds this tree as `mica/` and the certificate pair as
`cert/`, and leaves the server events, curl's verbose log and its qlog in
`results/`.

This stage (card H3-1) completes the handshake to a 1-RTT connection and
acknowledges 1-RTT packets; HTTP/3 requests are not answered yet, so curl
reports a timeout after the handshake.
