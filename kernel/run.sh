#!/usr/bin/env bash
# Starts the whole system in the foreground. Kernel file: the promoter refuses changes to it.
#
# It runs the kernel (kernel/kernel.exs): the gateway, which holds the API key,
# the outside half of the link when there is a cluster, the snapshots, and the
# watchdog, which runs the node inside the sandbox. All of them outside it.
# kernel/install runs it as a service instead (see README.md).
#
# Usage: kernel/run.sh               (Ctrl-C stops everything)
#
# Put the API key in $CULTIVAR_STATE/anthropic_key (readable only by you), or set
# ANTHROPIC_API_KEY for this command. It is given to the gateway and to nothing
# else. Talk to the node with:  nc -U data/console.sock
#
# Environment (see also gateway.ex, watchdog.ex and sandbox.sh):
#   CULTIVAR_STATE     the gateway's directory, outside the checkout   (default ~/.cultivar)
#   CULTIVAR_SANDBOX   "on" (default) or "off"
#   CULTIVAR_BACKEND   "anthropic" (default) or "fake"; with "fake" no gateway is started
#   CULTIVAR_CLUSTER_NAME, CULTIVAR_CLUSTER_LISTEN, CULTIVAR_CLUSTER_PEERS
#                  set these to join this node to others (see kernel/link.ex).
#                  The shared secret is in $CULTIVAR_STATE/cookie.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export CULTIVAR_ROOT="$ROOT"
export CULTIVAR_STATE="${CULTIVAR_STATE:-$HOME/.cultivar}"
export CULTIVAR_DATA="${CULTIVAR_DATA:-$ROOT/data}"
export CULTIVAR_CONSOLE_SOCKET="${CULTIVAR_CONSOLE_SOCKET:-$CULTIVAR_DATA/console.sock}"
export CULTIVAR_CONSOLE_PORT="${CULTIVAR_CONSOLE_PORT:-0}"
KERNEL=""

case "$CULTIVAR_STATE/" in
  "$ROOT"/*) echo "run: CULTIVAR_STATE ($CULTIVAR_STATE) must be outside the checkout, where the node cannot reach it." >&2; exit 1 ;;
esac

mkdir -p "$CULTIVAR_STATE/run" "$CULTIVAR_DATA"
chmod 700 "$CULTIVAR_STATE"

# The kernel stops the node before it exits. Wait for it, so nothing is left running.
stop() {
  [ -n "$KERNEL" ] && kill "$KERNEL" 2>/dev/null && wait "$KERNEL" 2>/dev/null
  exit 0
}
trap stop INT TERM

# +Bi: Ctrl-C reaches the kernel as the TERM sent by stop(), so it stops the node before it exits.
elixir --erl "+Bi" "$ROOT/kernel/kernel.exs" &
KERNEL=$!
wait "$KERNEL"
status=$?
KERNEL=""
exit "$status"
