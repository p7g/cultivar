#!/usr/bin/env bash
# Starts the whole system in the foreground. Kernel file: the promoter refuses changes to it.
#
#   1. with a cluster, the outside half of the link (kernel/link.exs);
#   2. the kernel (kernel/kernel.exs): the gateway, holding the API key, and the
#      watchdog, which runs the node inside the sandbox. Both outside it.
#
# Usage: kernel/run.sh               (Ctrl-C stops everything)
#
# Put the API key in $CULTIVAR_STATE/anthropic_key (readable only by you), or set
# ANTHROPIC_API_KEY for this command. It is given to the gateway and to nothing
# else. Talk to the node with:  nc -U data/console.sock
#
# Environment (see also gateway.exs, sandbox.sh and watchdog.sh):
#   CULTIVAR_STATE     the gateway's directory, outside the checkout   (default ~/.cultivar)
#   CULTIVAR_SANDBOX   "on" (default) or "off"
#   CULTIVAR_BACKEND   "anthropic" (default) or "fake"; with "fake" no gateway is started
#   CULTIVAR_CLUSTER_NAME, CULTIVAR_CLUSTER_LISTEN, CULTIVAR_CLUSTER_PEERS
#                  set these to join this node to others (see kernel/link.exs).
#                  The shared secret is in $CULTIVAR_STATE/cookie.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export CULTIVAR_STATE="${CULTIVAR_STATE:-$HOME/.cultivar}"
export CULTIVAR_DATA="${CULTIVAR_DATA:-$ROOT/data}"
export CULTIVAR_CONSOLE_SOCKET="${CULTIVAR_CONSOLE_SOCKET:-$CULTIVAR_DATA/console.sock}"
export CULTIVAR_CONSOLE_PORT="${CULTIVAR_CONSOLE_PORT:-0}"
LINK=""
KERNEL=""

case "$CULTIVAR_STATE/" in
  "$ROOT"/*) echo "run: CULTIVAR_STATE ($CULTIVAR_STATE) must be outside the checkout, where the node cannot reach it." >&2; exit 1 ;;
esac

mkdir -p "$CULTIVAR_STATE/run" "$CULTIVAR_DATA"
chmod 700 "$CULTIVAR_STATE"

# The kernel stops the node before it exits. Wait for it, so nothing is left running.
stop() {
  [ -n "$KERNEL" ] && kill "$KERNEL" 2>/dev/null && wait "$KERNEL" 2>/dev/null
  if [ -n "$LINK" ]; then
    pkill -P "$LINK" 2>/dev/null
    kill "$LINK" 2>/dev/null
  fi
  exit 0
}
trap stop INT TERM

# A cluster: the outside half of the link, which joins this node to the other
# machines named in CULTIVAR_CLUSTER_PEERS. The node is told its own name and the
# peers' names, and is shown the file with the shared secret. It is told nothing
# about addresses.
if [ -n "${CULTIVAR_CLUSTER_NAME:-}" ]; then
  if [ ! -s "$CULTIVAR_STATE/cookie" ]; then
    echo "run: a cluster needs a shared secret, the same on every machine. Put one in $CULTIVAR_STATE/cookie (readable only by you)." >&2
    stop
  fi
  case "$(tr -d '\n' <"$CULTIVAR_STATE/cookie")" in *[!A-Za-z0-9_-]*) echo "run: the shared secret in $CULTIVAR_STATE/cookie may hold only letters, digits, - and _" >&2; stop ;; esac
  rm -f "$CULTIVAR_STATE"/run/peer-*.sock
  started="run $$ $(date +%s)"
  echo "$started" >>"$CULTIVAR_STATE/link.log"
  (
    while true; do
      elixir "$ROOT/kernel/link.exs" outside >>"$CULTIVAR_STATE/link.log" 2>&1 && true
      [ $? -eq 2 ] && exit 2
      sleep 2
    done
  ) &
  LINK=$!
  for _ in $(seq 1 100); do
    sed -n "/^$started\$/,\$p" "$CULTIVAR_STATE/link.log" 2>/dev/null | grep -q "listening on" && break
    kill -0 "$LINK" 2>/dev/null || { echo "run: the link did not start. See $CULTIVAR_STATE/link.log:" >&2; tail -3 "$CULTIVAR_STATE/link.log" >&2; stop; }
    sleep 0.1
  done
  export CULTIVAR_NODE_NAME="$CULTIVAR_CLUSTER_NAME"
  CULTIVAR_NODE_PEERS="$(echo "${CULTIVAR_CLUSTER_PEERS:-}" | tr ',' '\n' | sed 's/=.*//; s/^ *//; /^$/d' | paste -sd, -)"
  export CULTIVAR_NODE_PEERS CULTIVAR_NODE_COOKIE_FILE="$CULTIVAR_STATE/cookie" CULTIVAR_NODE_LINK_DIR="$CULTIVAR_STATE/run"
fi

# +Bi: Ctrl-C reaches the kernel as the TERM sent by stop(), so it stops the node before it exits.
elixir --erl "+Bi" "$ROOT/kernel/kernel.exs" &
KERNEL=$!
wait "$KERNEL"
KERNEL=""
stop
