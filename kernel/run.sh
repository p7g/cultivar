#!/usr/bin/env bash
# Starts the whole system. Kernel file: the promoter refuses changes to it.
#
#   1. the gateway, outside the sandbox, holding the API key;
#   2. the watchdog, outside the sandbox, which runs the node inside it.
#
# Usage: kernel/run.sh               (Ctrl-C stops everything)
#
# Put the API key in $MOLT_STATE/anthropic_key (readable only by you), or set
# ANTHROPIC_API_KEY for this command. It is given to the gateway and to nothing
# else. Talk to the node with:  nc -U data/console.sock
#
# Environment (see also gateway.exs, sandbox.sh and watchdog.sh):
#   MOLT_STATE     the gateway's directory, outside the checkout   (default ~/.molt)
#   MOLT_SANDBOX   "on" (default) or "off"
#   MOLT_BACKEND   "anthropic" (default) or "fake"; with "fake" no gateway is started
#   MOLT_CLUSTER_NAME, MOLT_CLUSTER_LISTEN, MOLT_CLUSTER_PEERS
#                  set these to join this node to others (see kernel/link.exs).
#                  The shared secret is in $MOLT_STATE/cookie.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export MOLT_STATE="${MOLT_STATE:-$HOME/.molt}"
export MOLT_DATA="${MOLT_DATA:-$ROOT/data}"
export MOLT_CONSOLE_SOCKET="${MOLT_CONSOLE_SOCKET:-$MOLT_DATA/console.sock}"
export MOLT_CONSOLE_PORT="${MOLT_CONSOLE_PORT:-0}"
GATEWAY=""
LINK=""
WATCHDOG=""

case "$MOLT_STATE/" in
  "$ROOT"/*) echo "run: MOLT_STATE ($MOLT_STATE) must be outside the checkout, where the node cannot reach it." >&2; exit 1 ;;
esac

mkdir -p "$MOLT_STATE/run" "$MOLT_DATA"
chmod 700 "$MOLT_STATE"

stop() {
  [ -n "$WATCHDOG" ] && kill "$WATCHDOG" 2>/dev/null && wait "$WATCHDOG" 2>/dev/null
  for helper in "$GATEWAY" "$LINK"; do
    if [ -n "$helper" ]; then
      pkill -P "$helper" 2>/dev/null
      kill "$helper" 2>/dev/null
    fi
  done
  exit 0
}
trap stop INT TERM

if [ "${MOLT_BACKEND:-anthropic}" != "fake" ]; then
  socket="$MOLT_STATE/run/gateway.sock"
  rm -f "$socket"
  # Restarted if it ever exits. Its budget counters are on disk, so nothing is lost.
  (
    while true; do
      MOLT_GATEWAY_LISTEN="unix:$socket" elixir "$ROOT/kernel/gateway.exs" >>"$MOLT_STATE/gateway.log" 2>&1
      [ $? -eq 1 ] && [ ! -S "$socket" ] && exit 1
      sleep 2
    done
  ) &
  GATEWAY=$!

  for _ in $(seq 1 100); do
    [ -S "$socket" ] && break
    kill -0 "$GATEWAY" 2>/dev/null || { echo "run: the gateway did not start. See $MOLT_STATE/gateway.log:" >&2; tail -3 "$MOLT_STATE/gateway.log" >&2; exit 1; }
    sleep 0.1
  done
  [ -S "$socket" ] || { echo "run: the gateway did not open its socket. See $MOLT_STATE/gateway.log." >&2; stop; }
  export MOLT_API_SOCKET="$socket"
fi

# A cluster: the outside half of the link, which joins this node to the other
# machines named in MOLT_CLUSTER_PEERS. The node is told its own name and the
# peers' names, and is shown the file with the shared secret. It is told nothing
# about addresses.
if [ -n "${MOLT_CLUSTER_NAME:-}" ]; then
  if [ ! -s "$MOLT_STATE/cookie" ]; then
    echo "run: a cluster needs a shared secret, the same on every machine. Put one in $MOLT_STATE/cookie (readable only by you)." >&2
    stop
  fi
  case "$(tr -d '\n' <"$MOLT_STATE/cookie")" in *[!A-Za-z0-9_-]*) echo "run: the shared secret in $MOLT_STATE/cookie may hold only letters, digits, - and _" >&2; stop ;; esac
  rm -f "$MOLT_STATE"/run/peer-*.sock
  started="run $$ $(date +%s)"
  echo "$started" >>"$MOLT_STATE/link.log"
  (
    while true; do
      elixir "$ROOT/kernel/link.exs" outside >>"$MOLT_STATE/link.log" 2>&1 && true
      [ $? -eq 2 ] && exit 2
      sleep 2
    done
  ) &
  LINK=$!
  for _ in $(seq 1 100); do
    sed -n "/^$started\$/,\$p" "$MOLT_STATE/link.log" 2>/dev/null | grep -q "listening on" && break
    kill -0 "$LINK" 2>/dev/null || { echo "run: the link did not start. See $MOLT_STATE/link.log:" >&2; tail -3 "$MOLT_STATE/link.log" >&2; stop; }
    sleep 0.1
  done
  export MOLT_NODE_NAME="$MOLT_CLUSTER_NAME"
  MOLT_NODE_PEERS="$(echo "${MOLT_CLUSTER_PEERS:-}" | tr ',' '\n' | sed 's/=.*//; s/^ *//; /^$/d' | paste -sd, -)"
  export MOLT_NODE_PEERS MOLT_NODE_COOKIE_FILE="$MOLT_STATE/cookie" MOLT_NODE_LINK_DIR="$MOLT_STATE/run"
fi

# The keys go to the gateway only. The watchdog and the node are started without them.
env -u ANTHROPIC_API_KEY -u MOLT_GATEWAY_OPENAI_KEY "$ROOT/kernel/watchdog.sh" &
WATCHDOG=$!
wait "$WATCHDOG"
stop
