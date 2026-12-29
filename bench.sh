#!/bin/zsh
# Runs the same transfers through libssh, russh and Citadel against an SSH
# server: by default swift-libssh's local test server, or SERVER/PORT/LOGIN/KEY.
set -e

BENCH_DIR="${0:a:h}"
LIBSSH_DIR="$BENCH_DIR/../swift-libssh"
SERVER=${SERVER:-localhost}
PORT=${PORT:-2248}
LOGIN=${LOGIN:-$(id -un)}
KEY=${KEY:-$LIBSSH_DIR/Tests/Data/id_ed25519}
RUNS=${RUNS:-3}
SIZE_MB=${SIZE_MB:-1024}
COUNT=${COUNT:-1000}
CONCURRENCY=${CONCURRENCY:-16}
RUSSH_CIPHER=${RUSSH_CIPHER:-aes128-gcm}
WORK=$(mktemp -d -t ssh-benchmarks)
REMOTE=/tmp/ssh-benchmarks-$$.bin
CONTROL="$WORK/control"

TARGET=(--host $SERVER -l $LOGIN -i "$KEY" -p $PORT)
LIBSSH=("$BENCH_DIR/swift-bench/.build/release/LibSSHBench" $TARGET)
RUSSH=("$BENCH_DIR/target/release/russh-bench" $TARGET --cipher $RUSSH_CIPHER)
CITADEL=("$BENCH_DIR/citadel-bench/.build/release/CitadelBench" $TARGET)
SSH=(ssh -o BatchMode=yes -S "$CONTROL" -p $PORT $LOGIN@$SERVER)

cleanup() {
  $SSH rm -f $REMOTE 2>/dev/null || true
  ssh -S "$CONTROL" -O exit $SERVER 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

[[ $SERVER == localhost ]] && (cd "$LIBSSH_DIR" && ./scripts/start_test_server.sh)
(cd "$BENCH_DIR" && cargo build --release -q)
(cd "$BENCH_DIR/swift-bench" && swift build -c release -q)
(cd "$BENCH_DIR/citadel-bench" && swift build -c release -q)

# The local test server makes a new host key whenever /tmp is cleared.
HOST_KEY=()
[[ $SERVER == localhost ]] && HOST_KEY=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
ssh -fNM -S "$CONTROL" $HOST_KEY -o BatchMode=yes -o ClearAllForwardings=yes -i "$KEY" -p $PORT $LOGIN@$SERVER

dd if=/dev/urandom of="$WORK/src.bin" bs=1m count=$SIZE_MB 2>/dev/null
shasum -a 256 "$WORK/src.bin" | read EXPECTED _

verify_local() {
  shasum -a 256 "$WORK/dl.bin" | read actual _
  [[ "$actual" == "$EXPECTED" ]] || { echo "❌ checksum mismatch in a download"; exit 1 }
  rm "$WORK/dl.bin"
}

verify_remote() {
  $SSH "sha256sum $REMOTE" | read actual _
  [[ "$actual" == "$EXPECTED" ]] || { echo "❌ checksum mismatch in an upload"; exit 1 }
}

label() { sed "s/^/$(printf '%-9s' $1)/" }

echo "$SIZE_MB MiB transfers, $COUNT files of 4 KiB $CONCURRENCY at a time, $RUNS runs"
for run in $(seq $RUNS); do
  echo "── run $run ──"
  "${LIBSSH[@]}" upload "$WORK/src.bin" $REMOTE | label libssh; verify_remote
  "${RUSSH[@]}" upload "$WORK/src.bin" $REMOTE --api file | label russh; verify_remote
  "${CITADEL[@]}" upload "$WORK/src.bin" $REMOTE --api naive | label citadel; verify_remote
  "${LIBSSH[@]}" download $REMOTE "$WORK/dl.bin" | label libssh; verify_local
  "${RUSSH[@]}" download $REMOTE "$WORK/dl.bin" --api file | label russh; verify_local
  "${CITADEL[@]}" download $REMOTE "$WORK/dl.bin" --api naive | label citadel; verify_local
  "${LIBSSH[@]}" --count $COUNT --concurrency $CONCURRENCY small-files | label libssh
  "${RUSSH[@]}" small-files --count $COUNT --concurrency $CONCURRENCY | label russh
  "${CITADEL[@]}" --count $COUNT --concurrency $CONCURRENCY small-files | label citadel
done
