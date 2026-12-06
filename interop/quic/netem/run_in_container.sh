#!/bin/sh
# Runs inside the netem image (see Dockerfile beside this file), started by
# ../run_under_netem.sh. Expects:
#   /work/mica            the Mica tree under test (src/ and interop/quic/)
#   /work/quic_go_client  the quic-go client module (go.mod, go.sum, main.go)
# Builds the server and the quic-go client, makes a fixture P-256
# certificate, then for each loss cell sets netem on this container's own
# loopback and runs RUNS handshakes per client, one fresh server per
# handshake. Everything lands in /work/results.
#
# Environment (all optional): LOSS_CELLS ("0 5 20"), RUNS (10),
# NETEM_DELAY ("10ms"), CLIENT_TIMEOUT_SECONDS (10).
set -u
LOSS_CELLS=${LOSS_CELLS:-"0 5 20"}
RUNS=${RUNS:-10}
NETEM_DELAY=${NETEM_DELAY:-10ms}
CLIENT_TIMEOUT_SECONDS=${CLIENT_TIMEOUT_SECONDS:-10}
QUIC_GO_LINGER_SECONDS=${QUIC_GO_LINGER_SECONDS:-3}
SERVER_SECONDS=$((CLIENT_TIMEOUT_SECONDS + QUIC_GO_LINGER_SECONDS + 4))
PORT=4433
RESULTS=/work/results
BUILD=/work/build
mkdir -p "$RESULTS" "$BUILD"

fail() { echo "run_in_container: $*" >&2; echo "$*" > "$RESULTS/FAILED"; tc qdisc del dev lo root 2>/dev/null; exit 1; }

# --- environment -------------------------------------------------------------
{
  echo "date_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "kernel: $(uname -srm)"
  echo "os: $(. /etc/os-release && echo "$PRETTY_NAME")"
  echo "crystal: $(crystal --version | tr '\n' ' ')"
  echo "shards: $(shards --version 2>&1 | head -1)"
  echo "go: $(go version)"
  echo "curl -V:"; curl -V | sed 's/^/  /'
  echo "tc: $(tc -V)"
  echo "openssl: $(openssl version)"
  echo "mica tree: $(cat /work/mica/MICA_SOURCE 2>/dev/null || echo unknown)"
  echo "netem: delay $NETEM_DELAY on lo (each packet crosses lo once), loss cells: $LOSS_CELLS"
  echo "runs per client per cell: $RUNS; client timeout: ${CLIENT_TIMEOUT_SECONDS}s; quic-go linger after the handshake: ${QUIC_GO_LINGER_SECONDS}s"
} > "$RESULTS/environment.txt" 2>&1

# --- fixture certificate (P-256, self-signed, localhost) ---------------------
mkdir -p "$RESULTS/cert"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 \
  -subj /CN=localhost -addext subjectAltName=DNS:localhost \
  -keyout "$RESULTS/cert/server_private.pem" -out "$RESULTS/cert/server_certificate.pem" \
  > "$RESULTS/cert/openssl.txt" 2>&1 || fail "certificate generation failed"
CERT=$RESULTS/cert/server_certificate.pem
KEY=$RESULTS/cert/server_private.pem

# --- server build ------------------------------------------------------------
cp -R /work/mica "$BUILD/mica"
cd "$BUILD/mica/interop/quic" || fail "the tree has no interop/quic"
rm -rf lib
shards install --frozen > "$RESULTS/shards_install.txt" 2>&1 || fail "shards install --frozen failed (see shards_install.txt)"
{ echo "beryl lock entry:"; grep -A3 '^  beryl:' shard.lock; } >> "$RESULTS/environment.txt"
crystal build src/quic_interop_server.cr -o "$BUILD/quic_interop_server" > "$RESULTS/server_build.txt" 2>&1 \
  || fail "server build failed (see server_build.txt)"
echo "server built by: $(crystal --version | head -1)" >> "$RESULTS/environment.txt"

# --- quic-go client build (go.sum enforced: GOFLAGS=-mod=readonly) -----------
cd /work/quic_go_client || fail "no quic_go_client module"
{ echo "GOFLAGS=$GOFLAGS GOTOOLCHAIN=$GOTOOLCHAIN"; go build -o "$BUILD/quic_go_client" . && echo "gofmt -l (empty means formatted): $(gofmt -l .)"; } > "$RESULTS/go_build.txt" 2>&1 \
  || fail "quic-go client build failed (see go_build.txt)"
{ echo "quic-go module:"; go list -m github.com/quic-go/quic-go; grep 'github.com/quic-go/quic-go ' go.sum; } >> "$RESULTS/environment.txt" 2>&1

# --- one handshake -----------------------------------------------------------
wait_for_server_port() {
  tries=0
  while [ $tries -lt 50 ]; do
    ss -Huln "sport = :$PORT" | grep -q . && return 0
    sleep 0.1; tries=$((tries + 1))
  done
  return 1
}

run_one() { # $1 client, $2 run folder
  client=$1; folder=$2
  mkdir -p "$folder/qlog"
  "$BUILD/quic_interop_server" $PORT "$CERT" "$KEY" "$folder/server_events.jsonl" $SERVER_SECONDS \
    > "$folder/server_output.txt" 2>&1 &
  server_pid=$!
  wait_for_server_port || echo "server port did not open within 5 s" >> "$folder/server_output.txt"
  if [ "$client" = curl ]; then
    QLOGDIR="$folder/qlog" curl -v --trace-time --http3-only --cacert "$CERT" --max-time $CLIENT_TIMEOUT_SECONDS \
      --connect-to localhost:$PORT:127.0.0.1:$PORT -o /dev/null -w '%{json}' "https://localhost:$PORT/" \
      > "$folder/curl_writeout.json" 2> "$folder/curl_verbose.txt"
    echo $? > "$folder/client_exit_code"
  else
    QLOGDIR="$folder/qlog" "$BUILD/quic_go_client" -addr 127.0.0.1:$PORT -server-name localhost -ca "$CERT" \
      -timeout ${CLIENT_TIMEOUT_SECONDS}s -linger ${QUIC_GO_LINGER_SECONDS}s > "$folder/quic_go_result.json" 2> "$folder/quic_go_stderr.txt"
    echo $? > "$folder/client_exit_code"
  fi
  sleep 1
  kill "$server_pid" 2>/dev/null
  wait "$server_pid" 2>/dev/null
}

# --- the matrix --------------------------------------------------------------
for loss in $LOSS_CELLS; do
  for client in curl quic_go; do
    run=1
    while [ $run -le $RUNS ]; do
      folder=$RESULTS/cells/loss_${loss}/${client}/run_$(printf %02d $run)
      mkdir -p "$folder"
      seed=$((loss * 1000 + run))
      [ $client = quic_go ] && seed=$((seed + 500))
      tc qdisc replace dev lo root netem delay "$NETEM_DELAY" loss "${loss}%" seed $seed || fail "tc netem failed"
      tc qdisc show dev lo > "$folder/netem.txt"
      run_one $client "$folder"
      echo "loss ${loss}% $client run $run: client exit $(cat "$folder/client_exit_code")"
      run=$((run + 1))
    done
  done
done
tc qdisc del dev lo root 2>/dev/null
echo done > "$RESULTS/COMPLETED"
