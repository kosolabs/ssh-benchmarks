#!/bin/zsh
# Freezes the server side of a connection with SIGSTOP (TCP stays open, nothing
# answers) and reports how long each client takes to notice. Runs against
# swift-libssh's local test server by default, or SERVER/PORT/LOGIN/KEY.
set -e

BENCH_DIR="${0:a:h}"
LIBSSH_DIR="$BENCH_DIR/../swift-libssh"
SERVER=${SERVER:-localhost}
PORT=${PORT:-2248}
LOGIN=${LOGIN:-$(id -un)}
KEY=${KEY:-$LIBSSH_DIR/Tests/Data/id_ed25519}
TARGET=(--host $SERVER -l $LOGIN -i "$KEY" -p $PORT)
CONTROL=$(mktemp -u -t stall-control)

if [[ $SERVER == localhost ]]; then
  LISTENER_PID=$(cat /tmp/ssh-test-server-$(id -un)/sshd.pid)
  on_server() { zsh -c "$1" }
else
  ssh -fNM -S "$CONTROL" -o BatchMode=yes -o ClearAllForwardings=yes -i "$KEY" -p $PORT $LOGIN@$SERVER
  trap 'ssh -S "$CONTROL" -O exit $SERVER 2>/dev/null || true' EXIT
  on_server() { ssh -S "$CONTROL" -p $PORT $LOGIN@$SERVER "$1" }
fi

session_pids() {
  if [[ $SERVER == localhost ]]; then
    descendants() { for child in $(pgrep -P $1 || true); do echo $child; descendants $child; done }
    descendants $LISTENER_PID
  else
    on_server "pgrep -u $LOGIN -f '^sshd-session: $LOGIN@notty'"
  fi
}

run_case() {
  local label=$1; shift
  local work=$(mktemp -d -t stall)
  local before=($(session_pids))
  "$@" "$work/ready" "$work/go" > "$work/out" 2>&1 &
  local client=$!
  while [[ ! -f "$work/ready" ]]; do
    kill -0 $client 2>/dev/null || { cat "$work/out"; exit 1 }
    sleep 0.05
  done
  local after=($(session_pids))
  local frozen=(${after:|before})
  [[ $SERVER == localhost ]] || frozen+=($(on_server "for p in $frozen; do pgrep -P \$p; done; true"))
  on_server "kill -STOP $frozen"
  touch "$work/go"
  wait $client || true
  on_server "kill -CONT $frozen 2>/dev/null; kill $frozen 2>/dev/null; true"
  sed "s/^/$label  /" "$work/out"
  rm -rf "$work"
}

CASES=($@)
(( $#CASES )) || CASES=(libssh russh-timeout russh-keepalive)

for case in $CASES; do
  case $case in
    libssh)
      run_case "libssh (timeout 60, SSHadow default)" \
        "$BENCH_DIR/swift-bench/.build/release/LibSSHBench" $TARGET stall ;;
    russh-timeout)
      run_case "russh (sftp request timeout 10s, no keepalive)" \
        "$BENCH_DIR/target/release/russh-bench" $TARGET stall ;;
    russh-keepalive)
      run_case "russh (keepalive 2s x 2, request timeout 120s)" \
        "$BENCH_DIR/target/release/russh-bench" $TARGET stall --keepalive-secs 2 --request-timeout-secs 120 ;;
  esac
done
