#!/bin/sh
# H3-1 interop run, executed on a mini inside a folder that holds:
#   mica/  (the h3/quic-transport-codec tree, with interop/quic)
#   cert/  (server_certificate.pem, server_private.pem)
# Builds the interop server, starts it on UDP 127.0.0.1:4433, runs curl
# (ngtcp2) against it with qlog capture, and leaves everything in results/.
set -u
export PATH=/opt/homebrew/bin:$PATH
RUN_FOLDER=$(pwd)
mkdir -p results/qlog
{
  echo "host: $(hostname)"; echo "date_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"; sw_vers -productVersion; uname -m
  crystal-alpha --version | head -1
  /opt/homebrew/opt/curl/bin/curl --version | head -1
  brew info --json=v2 --installed curl | /usr/bin/ruby -rjson -e 'f=JSON.parse(STDIN.read)["formulae"][0]; i=f["installed"][0]; puts "curl bottle installed #{i["version"]}; formula bottle sha256 #{f["bottle"]["stable"]["files"].values.first["sha256"]}"'
  git -C mica rev-parse HEAD 2>/dev/null || echo "mica tree copied without .git"
} > results/environment.txt 2>&1
cd mica/interop/quic
rm -rf lib
shards-alpha install --frozen > "$RUN_FOLDER/results/shards_install.txt" 2>&1 || { echo "shards install failed"; cat "$RUN_FOLDER/results/shards_install.txt"; exit 1; }
BERYL_LOCK_BEFORE=$(grep -A3 "^  beryl:" shard.lock)
echo "beryl lock entry:" >> "$RUN_FOLDER/results/environment.txt"; echo "$BERYL_LOCK_BEFORE" >> "$RUN_FOLDER/results/environment.txt"
crystal-alpha build src/quic_interop_server.cr -o "$RUN_FOLDER/quic_interop_server" > "$RUN_FOLDER/results/build.txt" 2>&1 || { echo "build failed"; cat "$RUN_FOLDER/results/build.txt"; exit 1; }
cd "$RUN_FOLDER"
./quic_interop_server 4433 cert/server_certificate.pem cert/server_private.pem results/server_events.jsonl 15 &
SERVER_PID=$!
sleep 1
QLOGDIR=results/qlog /opt/homebrew/opt/curl/bin/curl -v --http3-only --cacert cert/server_certificate.pem \
  --max-time 6 --connect-to localhost:4433:127.0.0.1:4433 https://localhost:4433/ > results/curl_stdout.txt 2> results/curl_verbose.txt
echo "curl exit code: $?" >> results/curl_verbose.txt
wait $SERVER_PID
echo "server exit code: $?" >> results/server_exit.txt
echo "--- server events ---"; cat results/server_events.jsonl
echo "--- curl ---"; cat results/curl_verbose.txt
echo "--- qlog frame types ---"; cat results/qlog/*.sqlog | grep -o '"frame_type":"[a-z_]*"' | sort | uniq -c
