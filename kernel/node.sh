#!/usr/bin/env bash
# Starts the node. Kernel file: the promoter refuses changes to it.
#
# Run by the watchdog, through kernel/sandbox.sh, so this is the first thing
# that runs inside the sandbox. Without a cluster it only starts the node.
#
# With a cluster (kernel/run.sh sets MOLT_NODE_NAME) the node is started as
# molt@NAME.molt, and the inside half of kernel/link.exs is started next to it.
# The node has no network: every peer is an address on its own loopback
# (127.0.0.2, 127.0.0.3, ... in the order of MOLT_NODE_PEERS), which the link
# carries out of the sandbox. There is no port mapper: every node listens on
# port 9100 of its own loopback.
set -eu

if [ -z "${MOLT_NODE_NAME:-}" ]; then
  exec mix run --no-halt
fi

L="$MOLT_DATA/link"
mkdir -p "$L"

# Names are resolved from this file and nowhere else.
{
  echo "{host, {127,0,0,1}, [\"$MOLT_NODE_NAME.molt\"]}."
  i=2
  for peer in $(echo "${MOLT_NODE_PEERS:-}" | tr ',' ' '); do
    echo "{host, {127,0,0,$i}, [\"$peer.molt\"]}."
    i=$((i + 1))
  done
  echo "{lookup, [file]}."
} >"$L/inetrc"

# net_ticktime: how long a silent peer goes unnoticed, roughly. Erlang's default is 60.
echo "[{kernel, [{inetrc, \"$L/inetrc\"}, {inet_dist_use_interface, {127,0,0,1}}, {net_ticktime, ${MOLT_NODE_TICK:-20}}]}]." >"$L/sys.config"

# The inside half of the link, started again if it ever exits, for as long as
# the node runs. The node replaces this shell below, so it has this process id.
node=$$
(
  while kill -0 "$node" 2>/dev/null; do
    MOLT_NODE_PID="$node" elixir "$MOLT_ROOT/kernel/link.exs" inside >>"$L/link.log" 2>&1 && true
    [ $? -eq 2 ] && exit 2
    sleep 1
  done
) &

# The shared secret is read from its file here and handed to the node in its
# environment, which the node reads as it starts. It is never put on a command
# line, where every user of the machine could read it.
MOLT_NODE_COOKIE="$(tr -d '\n' <"${MOLT_NODE_COOKIE_FILE:?node: MOLT_NODE_COOKIE_FILE is not set}")"
[ -n "$MOLT_NODE_COOKIE" ] || { echo "node: the shared secret is empty" >&2; exit 1; }
export MOLT_NODE_COOKIE
exec elixir --name "molt@$MOLT_NODE_NAME.molt" --erl "-start_epmd false -erl_epmd_port 9100 -config $L/sys.config" \
  -e 'Node.set_cookie(String.to_atom(System.fetch_env!("MOLT_NODE_COOKIE")))' -S mix run --no-halt
