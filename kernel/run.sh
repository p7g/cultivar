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

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export MOLT_STATE="${MOLT_STATE:-$HOME/.molt}"
export MOLT_DATA="${MOLT_DATA:-$ROOT/data}"
export MOLT_CONSOLE_SOCKET="${MOLT_CONSOLE_SOCKET:-$MOLT_DATA/console.sock}"
export MOLT_CONSOLE_PORT="${MOLT_CONSOLE_PORT:-0}"
GATEWAY=""
WATCHDOG=""

case "$MOLT_STATE/" in
  "$ROOT"/*) echo "run: MOLT_STATE ($MOLT_STATE) must be outside the checkout, where the node cannot reach it." >&2; exit 1 ;;
esac

mkdir -p "$MOLT_STATE/run" "$MOLT_DATA"
chmod 700 "$MOLT_STATE"

stop() {
  [ -n "$WATCHDOG" ] && kill "$WATCHDOG" 2>/dev/null && wait "$WATCHDOG" 2>/dev/null
  if [ -n "$GATEWAY" ]; then
    pkill -P "$GATEWAY" 2>/dev/null
    kill "$GATEWAY" 2>/dev/null
  fi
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

# The key goes to the gateway only. The watchdog and the node are started without it.
env -u ANTHROPIC_API_KEY "$ROOT/kernel/watchdog.sh" &
WATCHDOG=$!
wait "$WATCHDOG"
stop
