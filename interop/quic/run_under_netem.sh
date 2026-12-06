#!/bin/sh
# H3-2 interop run under packet loss. Run on the Mac that hosts the Linux VM
# (m4-mini-01's Colima VM), normally through cluster-pool dispatch; see
# README.md in this folder for the exact command.
#
#   sh interop/quic/run_under_netem.sh [--mica PATH | --commit REF] [--out DIR]
#
#   --mica PATH   Mica tree to test (default: the tree this script is in)
#   --commit REF  test this commit of the repository this script is in
#                 (fetched from origin if it is not local)
#   --out DIR     results folder (default: ./netem-results); must not exist
#
# Optional environment: LOSS_CELLS ("0 5 20"), RUNS (10), NETEM_DELAY (10ms),
# CLIENT_TIMEOUT_SECONDS (10), QUIC_GO_LINGER_SECONDS (3), DOCKER_HOST (default: the Colima socket under
# $HOME/.colima/default/docker.sock).
#
# The harness (Dockerfile, in-container script, quic-go client, summary) always
# comes from the tree this script is in; only src/ and interop/quic/ come from
# the tree under test, which must already have interop/quic (H3-1 or later).
# One container is created and removed again; netem is set only on its own
# loopback. The image is kept for reruns (tag mica-h3-netem:<Dockerfile hash>).
set -eu
SCRIPT_FOLDER=$(cd "$(dirname "$0")" && pwd)
HARNESS_ROOT=$(cd "$SCRIPT_FOLDER/../.." && pwd)
MICA_PATH=""
MICA_COMMIT=""
OUT=./netem-results
while [ $# -gt 0 ]; do
  case $1 in
    --mica) MICA_PATH=$2; shift 2 ;;
    --commit) MICA_COMMIT=$2; shift 2 ;;
    --out) OUT=$2; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$MICA_PATH" ] && [ -n "$MICA_COMMIT" ] && { echo "give --mica or --commit, not both" >&2; exit 2; }
[ -e "$OUT" ] && { echo "results folder $OUT already exists" >&2; exit 2; }
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)

export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH
export DOCKER_HOST=${DOCKER_HOST:-unix://$HOME/.colima/default/docker.sock}
# A clean client config: the Macs' ~/.docker/config.json names Docker
# Desktop's credential helper, which is not installed, and that breaks pulls.
DOCKER_CONFIG=$(mktemp -d "${TMPDIR:-/tmp}/h3-netem-docker.XXXXXX")
echo '{}' > "$DOCKER_CONFIG/config.json"
export DOCKER_CONFIG

STAGE=$OUT/.stage
CONTAINER=mica-h3-2-netem-$$
cleanup() {
  docker rm -f "$CONTAINER" > /dev/null 2>&1 || true
  rm -rf "$STAGE" "$DOCKER_CONFIG"
}
trap cleanup EXIT INT TERM

# --- stage the tree under test -----------------------------------------------
mkdir -p "$STAGE/mica" "$STAGE/harness"
if [ -n "$MICA_COMMIT" ]; then
  git -C "$HARNESS_ROOT" cat-file -e "$MICA_COMMIT^{commit}" 2>/dev/null || git -C "$HARNESS_ROOT" fetch -q origin "$MICA_COMMIT"
  RESOLVED=$(git -C "$HARNESS_ROOT" rev-parse "$MICA_COMMIT^{commit}")
  git -C "$HARNESS_ROOT" archive --format=tar "$RESOLVED" src interop/quic | tar -x -C "$STAGE/mica"
  echo "commit $RESOLVED (asked for $MICA_COMMIT)" > "$STAGE/mica/MICA_SOURCE"
else
  MICA_PATH=${MICA_PATH:-$HARNESS_ROOT}
  MICA_PATH=$(cd "$MICA_PATH" && pwd)
  mkdir -p "$STAGE/mica/interop"
  cp -R "$MICA_PATH/src" "$STAGE/mica/src"
  cp -R "$MICA_PATH/interop/quic" "$STAGE/mica/interop/quic"
  rm -rf "$STAGE/mica/interop/quic/lib" "$STAGE/mica/interop/quic/netem-results"
  if git -C "$MICA_PATH" rev-parse HEAD > /dev/null 2>&1; then
    DIRTY=$(git -C "$MICA_PATH" status --porcelain -- src interop/quic | wc -l | tr -d ' ')
    echo "path $MICA_PATH at commit $(git -C "$MICA_PATH" rev-parse HEAD) ($DIRTY changed files under src/ and interop/quic/)" > "$STAGE/mica/MICA_SOURCE"
  else
    echo "path $MICA_PATH (no git metadata)" > "$STAGE/mica/MICA_SOURCE"
  fi
fi
[ -f "$STAGE/mica/interop/quic/src/quic_interop_server.cr" ] || { echo "the tree under test has no interop/quic server" >&2; exit 1; }
cp -R "$HARNESS_ROOT/interop/quic_go_client" "$STAGE/quic_go_client"
cp "$SCRIPT_FOLDER/netem/run_in_container.sh" "$STAGE/harness/run_in_container.sh"

# --- image -------------------------------------------------------------------
if command -v sha256sum > /dev/null 2>&1; then DOCKERFILE_HASH=$(sha256sum "$SCRIPT_FOLDER/netem/Dockerfile" | cut -c1-12)
else DOCKERFILE_HASH=$(shasum -a 256 "$SCRIPT_FOLDER/netem/Dockerfile" | cut -c1-12); fi
IMAGE=mica-h3-netem:$DOCKERFILE_HASH
if ! docker image inspect "$IMAGE" > /dev/null 2>&1; then
  echo "building $IMAGE (log: $OUT/image_build.txt)"
  docker build -t "$IMAGE" "$SCRIPT_FOLDER/netem" > "$OUT/image_build.txt" 2>&1 \
    || { echo "image build failed; tail of the log:"; tail -40 "$OUT/image_build.txt"; exit 1; }
fi
IMAGE_ID=$(docker image inspect --format '{{.Id}}' "$IMAGE")
{
  echo "host: $(hostname) $(uname -sm)"
  echo "harness: $(git -C "$HARNESS_ROOT" rev-parse HEAD 2>/dev/null || echo 'no git metadata')"
  echo "image: $IMAGE (local build, never pulled) $IMAGE_ID"
  echo "docker server: $(docker version --format '{{.Server.Version}} {{.Server.Os}}/{{.Server.Arch}} kernel {{.Server.KernelVersion}}' 2>/dev/null)"
} > "$OUT/host.txt"

# --- one container: build, run the matrix, copy results out ------------------
docker create --name "$CONTAINER" --cap-add NET_ADMIN --memory 1536m --cpus 2 \
  -e LOSS_CELLS="${LOSS_CELLS:-0 5 20}" -e RUNS="${RUNS:-10}" -e NETEM_DELAY="${NETEM_DELAY:-10ms}" \
  -e CLIENT_TIMEOUT_SECONDS="${CLIENT_TIMEOUT_SECONDS:-10}" -e QUIC_GO_LINGER_SECONDS="${QUIC_GO_LINGER_SECONDS:-3}" \
  "$IMAGE_ID" sh /work/harness/run_in_container.sh > /dev/null
docker cp "$STAGE/." "$CONTAINER:/work/"
set +e
docker start -a "$CONTAINER" > "$OUT/container_output.txt" 2>&1
CONTAINER_EXIT=$?
set -e
docker cp "$CONTAINER:/work/results/." "$OUT/"
echo "container exit code: $CONTAINER_EXIT" >> "$OUT/host.txt"
docker rm -f "$CONTAINER" > /dev/null
echo "container $CONTAINER removed" >> "$OUT/host.txt"

/usr/bin/ruby "$SCRIPT_FOLDER/netem/netem_run_summary.rb" "$OUT"
[ -f "$OUT/COMPLETED" ] || { echo "the run did not complete; see $OUT/container_output.txt"; exit 1; }
