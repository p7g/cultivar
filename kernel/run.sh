#!/usr/bin/env bash
# Starts the whole system. Kernel file: the promoter refuses changes to it.
#
#   1. the gateway, outside the sandbox, holding the API key;
#   2. the watchdog, outside the sandbox, which runs the node inside it.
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

# The project was called molt. Settings and state under the old name would be
# ignored without a word, so stop and say what to rename instead.
old_settings="$(compgen -e MOLT_ | paste -sd' ' -)"
if [ -n "$old_settings" ]; then
  echo "run: these settings use the old name and would be ignored: $old_settings. Rename MOLT_ to CULTIVAR_." >&2
  exit 1
fi
if [ -z "${CULTIVAR_STATE:-}" ] && [ -d "$HOME/.molt" ] && [ ! -e "$HOME/.cultivar" ]; then
  echo "run: $HOME/.molt is the state directory under the old name. Move it: mv ~/.molt ~/.cultivar" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export CULTIVAR_STATE="${CULTIVAR_STATE:-$HOME/.cultivar}"
# Made absolute: the check below must see where it really is (a relative path inside the checkout would pass it),
# and the gateway and the link run from it.
case "$CULTIVAR_STATE" in /*) ;; *) CULTIVAR_STATE="$PWD/$CULTIVAR_STATE" ;; esac
export CULTIVAR_DATA="${CULTIVAR_DATA:-$ROOT/data}"
export CULTIVAR_CONSOLE_SOCKET="${CULTIVAR_CONSOLE_SOCKET:-$CULTIVAR_DATA/console.sock}"
export CULTIVAR_CONSOLE_PORT="${CULTIVAR_CONSOLE_PORT:-0}"
GATEWAY=""
LINK=""
WATCHDOG=""

case "$CULTIVAR_STATE/" in
  "$ROOT"/*) echo "run: CULTIVAR_STATE ($CULTIVAR_STATE) must be outside the checkout, where the node cannot reach it." >&2; exit 1 ;;
esac

mkdir -p "$CULTIVAR_STATE/run" "$CULTIVAR_DATA"
chmod 700 "$CULTIVAR_STATE"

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

if [ "${CULTIVAR_BACKEND:-anthropic}" != "fake" ]; then
  socket="$CULTIVAR_STATE/run/gateway.sock"
  rm -f "$socket"
  # Restarted if it ever exits. Its budget counters are on disk, so nothing is lost.
  # It runs from the state directory, and a crash dump goes there: the VM holds the keys, so a dump (written to the
  # working directory by default, which may be the checkout) would hand them to the node.
  (
    cd "$CULTIVAR_STATE" || exit 1
    while true; do
      ERL_CRASH_DUMP="$CULTIVAR_STATE/gateway_crash.dump" CULTIVAR_GATEWAY_LISTEN="unix:$socket" elixir "$ROOT/kernel/gateway.exs" >>"$CULTIVAR_STATE/gateway.log" 2>&1
      [ $? -eq 1 ] && [ ! -S "$socket" ] && exit 1
      sleep 2
    done
  ) &
  GATEWAY=$!

  for _ in $(seq 1 100); do
    [ -S "$socket" ] && break
    kill -0 "$GATEWAY" 2>/dev/null || { echo "run: the gateway did not start. See $CULTIVAR_STATE/gateway.log:" >&2; tail -3 "$CULTIVAR_STATE/gateway.log" >&2; exit 1; }
    sleep 0.1
  done
  [ -S "$socket" ] || { echo "run: the gateway did not open its socket. See $CULTIVAR_STATE/gateway.log." >&2; stop; }
  export CULTIVAR_API_SOCKET="$socket"
fi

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
  # From the state directory, with its crash dump there, like the gateway.
  (
    cd "$CULTIVAR_STATE" || exit 1
    while true; do
      ERL_CRASH_DUMP="$CULTIVAR_STATE/link_crash.dump" elixir "$ROOT/kernel/link.exs" outside >>"$CULTIVAR_STATE/link.log" 2>&1 && true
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

# The keys go to the gateway only. The watchdog and the node are started without them.
env -u ANTHROPIC_API_KEY -u CULTIVAR_GATEWAY_OPENAI_KEY "$ROOT/kernel/watchdog.sh" &
WATCHDOG=$!
wait "$WATCHDOG"
stop
