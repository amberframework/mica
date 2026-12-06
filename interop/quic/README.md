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

Since card H3-3 the server echoes every client bidirectional stream: each
byte received goes back on the same stream, and the client's FIN ends the
echo (`stream_opened`, `stream_finished` and `stream_reset` lines in the
event log). Its limits (`ECHO_LIMITS`) give a 32 MiB connection window and
2 MiB per stream for 128 client streams, so 64 parallel streams carrying
100 MB in total never wait for credit.

## Handshake under packet loss (card H3-2)

`run_under_netem.sh` runs the server against two outside clients, curl
(ngtcp2 + nghttp3) and the quic-go client in `interop/quic_go_client/`, inside
one Linux container whose loopback carries
`tc qdisc ... dev lo root netem delay 10ms loss <P>%`. Each packet crosses lo
once, so a round trip is about 20 ms and P% is the loss per direction. For each
loss cell (0%, 5%, 20%) and each client it runs 10 handshakes, one fresh server
per handshake, and keeps for every run the server's per-datagram event log,
the client's qlog (`QLOGDIR`) and the client's own log. `netem/netem_run_summary.rb`
then writes `runs.tsv`, `summary.json` and `summary.md` (cell, client,
completed of 10, median and max time).

A handshake counts as completed for curl when its verbose log shows the TLS
1.3 connection and the HTTP/3 stream opened (time: curl's `time_appconnect`),
and for quic-go when `DialAddr` returns a connection whose
`ConnectionState().TLS.HandshakeComplete` is true (time: the `DialAddr` call).
The quic-go client then keeps the connection open for 3 s before closing it
(`QUIC_GO_LINGER_SECONDS`): a client completes its handshake before the server
has the client Finished, and in the first baseline run an immediate close beat
the retransmission of a lost Finished twice at 20% loss, so the server never
logged `handshake_completed` for those runs.
The server's `handshake_completed` event is recorded beside both. The server
answers no HTTP/3 requests yet, so every curl run ends in a timeout after the
handshake; that is expected.

Pins (`netem/Dockerfile`): Debian trixie by image digest, Debian packages at
exact versions from a fixed snapshot.debian.org date, Crystal 1.21.0
linux-aarch64 and Go 1.27.4 by release tarball sha256, nghttp3 1.19.0, ngtcp2
1.26.0 and curl 8.23.0 built from release tarballs checked by sha256, quic-go
v0.66.0 through the committed `go.sum` (built with `GOFLAGS=-mod=readonly`),
Beryl through `shards install --frozen`. The image is arm64 only.

### Rerunning against another Mica commit

From a clone of this repository that has this harness (branch
`h3/quic-netem-interop` or later), on the laptop:

```sh
cluster-pool dispatch --on m4-mini-01 --label "h3-2 netem interop" --cores 2 --ram 2 --storage 6 \
  --time 45m --wait 30m --exclude lib --keep netem-results \
  -- sh interop/quic/run_under_netem.sh --commit <MICA_COMMIT_SHA> --out netem-results
```

`--commit` takes any commit of this repository (fetched from origin if it is
not local) and tests that commit's `src/` and `interop/quic/` with this
checkout's harness; `--mica <PATH>` tests a tree on disk instead, and with
neither the script tests the tree it sits in. The results stay on the mini in
`~/.local/state/cluster-pool/results/<job id>/netem-results/` for 7 days.
`LOSS_CELLS="0 5 20"`, `RUNS=10`, `NETEM_DELAY=10ms` and
`CLIENT_TIMEOUT_SECONDS=10` can be set in front of `sh` to change the matrix.
The script talks to the Colima VM through `$HOME/.colima/default/docker.sock`
(override with `DOCKER_HOST`), creates one container with `NET_ADMIN`, sets
netem only on that container's loopback and removes the container at the end.
The image is kept as `mica-h3-netem:<first 12 hex of the Dockerfile's sha256>`
so a rerun skips the toolchain build; `docker rmi` it to reclaim about 1.5 GB.
