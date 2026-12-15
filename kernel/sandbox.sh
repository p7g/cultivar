#!/usr/bin/env bash
# The sandbox. Kernel file: the promoter refuses changes to it.
#
# Runs a command the way the node is allowed to run: inside a container made
# with bubblewrap. Everything the node starts (evals, shell commands, the fresh
# VMs the promoter uses) inherits it. Inside:
#
#   - no network at all. The only ways across the boundary are two socket
#     files: the gateway's (for model calls) and the console's.
#   - no view of other processes, so nothing outside can be signalled or read.
#   - the checkout is writable, except kernel/, mix.exs, mix.lock, deps/ and
#     .github/, which are read-only. That makes the kernel boundary real, not a convention.
#   - no home directory and no gateway state, so no keys or other secrets.
#     Only system directories and the toolchain are visible, read-only.
#   - a clean environment: only PATH, the locale and the CULTIVAR_* settings the
#     node reads (node_settings below) get in. Any other CULTIVAR_* name stays out.
#
# Usage: kernel/sandbox.sh COMMAND [ARGS...]
#
# Environment:
#   CULTIVAR_SANDBOX      "on" (default) or "off". There is no silent fallback: if
#                     bubblewrap is missing and this is not "off", nothing runs.
#   CULTIVAR_SANDBOX_RO   extra directories to show read-only, separated by ":".
#                     Needed when the toolchain lives under your home directory
#                     through shims (asdf, mise): for example "$HOME/.asdf".
#   CULTIVAR_API_SOCKET   the gateway's socket file on the host, if there is one.
#   CULTIVAR_NODE_LINK_DIR  the directory of the link's socket files on the host, in a
#                     cluster (see kernel/link.exs). Set by kernel/run.sh.

set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export CULTIVAR_ROOT="$ROOT"
export CULTIVAR_DATA="${CULTIVAR_DATA:-$ROOT/data}"
mkdir -p "$CULTIVAR_DATA"

if [ "${CULTIVAR_SANDBOX:-on}" = "off" ]; then
  exec "$@"
fi

if ! command -v bwrap >/dev/null 2>&1; then
  echo "sandbox: bubblewrap (bwrap) is not installed, so the node will not be started." >&2
  echo "sandbox: install it, or set CULTIVAR_SANDBOX=off to run with no sandbox at all." >&2
  exit 1
fi

# Every capability is dropped. This matters most when the sandbox is started by
# root, which would otherwise keep them all and could simply remount the
# read-only parts writable.
args=(--die-with-parent --new-session --unshare-user --disable-userns --unshare-net --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup-try --cap-drop ALL --hostname cultivar)

# System directories, read-only. Nothing else from the host is visible unless listed below.
for dir in /usr /bin /sbin /lib /lib32 /lib64 /libx32 /etc /opt /nix; do
  if [ -L "$dir" ]; then
    args+=(--symlink "$(readlink "$dir")" "$dir")
  elif [ -d "$dir" ]; then
    args+=(--ro-bind "$dir" "$dir")
  fi
done

# Secrets that live in /etc.
for file in /etc/shadow /etc/gshadow /etc/sudoers; do
  [ -f "$file" ] && args+=(--ro-bind /dev/null "$file")
done
for dir in /etc/ssl/private /etc/sudoers.d /etc/ssh; do
  [ -d "$dir" ] && args+=(--tmpfs "$dir")
done

args+=(--dev /dev --proc /proc --tmpfs /tmp --tmpfs /run --tmpfs /var)

# The toolchain, wherever it is installed.
shown() { case "$1" in /usr | /usr/* | /bin | /bin/* | /sbin | /sbin/* | /lib* | /etc | /etc/* | /opt | /opt/* | /nix | /nix/* | / | "") return 0 ;; esac; return 1; }
for tool in erl elixir mix git; do
  path="$(command -v "$tool")" || { echo "sandbox: $tool is not on PATH" >&2; exit 1; }
  real="$(readlink -f "$path")"
  # The directory it is on PATH in, the installation that holds that (an Erlang
  # installation's bin/ is a script that needs the lib/ and erts-*/ next to it),
  # and the same for wherever a symlink leads.
  for dir in "$(dirname "$path")" "$(dirname "$(dirname "$path")")" "$(dirname "$(dirname "$real")")"; do
    # A running Erlang VM puts its own erts-*/bin first on the PATH it hands to
    # child processes, so erl can be found there. That erl still needs the
    # installation the erts-* directory sits in.
    case "$(basename "$dir")" in erts-*) dir="$(dirname "$dir")" ;; esac
    shown "$dir" || args+=(--ro-bind "$dir" "$dir")
  done
done

IFS=':' read -r -a extra <<<"${CULTIVAR_SANDBOX_RO:-}"
for dir in "${extra[@]}"; do
  [ -n "$dir" ] && [ -e "$dir" ] && args+=(--ro-bind "$dir" "$dir")
done

# The checkout: writable, with the kernel read-only on top.
args+=(--bind "$ROOT" "$ROOT")
case "$CULTIVAR_DATA/" in "$ROOT"/*) ;; *) args+=(--bind "$CULTIVAR_DATA" "$CULTIVAR_DATA") ;; esac
for item in kernel mix.exs mix.lock deps .github; do
  [ -e "$ROOT/$item" ] && args+=(--ro-bind "$ROOT/$item" "$ROOT/$item")
done

# The environment: nothing is inherited except what is named here.
mkdir -p "$CULTIVAR_DATA/home"
args+=(--clearenv --setenv PATH "$PATH" --setenv HOME "$CULTIVAR_DATA/home" --setenv LANG "${LANG:-C.UTF-8}" --setenv LC_ALL "${LC_ALL:-C.UTF-8}")
for name in TERM MIX_ENV ELIXIR_ERL_OPTIONS; do
  [ -n "${!name:-}" ] && args+=(--setenv "$name" "${!name}")
done
# CULTIVAR_* settings get in only if they are listed here: the ones the node reads (lib/cultivar/config.ex, and
# kernel/node.sh for NODE_TICK). Anything else stays outside, so a key, a password or the addresses of the cluster's
# peers cannot get in by being given a CULTIVAR_ name. A setting the node starts to read has to be added here by the
# owner; test/sandbox_env_test.exs fails a promotion that reads one that is not listed, so it is never dropped unnoticed.
# CULTIVAR_API_SOCKET, CULTIVAR_NODE_LINK_DIR and CULTIVAR_NODE_COOKIE_FILE are set further down, as paths inside.
node_settings=(
  ROOT DATA BACKEND MODEL_ID API_BASE CACHE_TTL CONTEXT_WINDOW WINDOW_RETRY_MS
  COMPACT_AT COMPACT_KEEP_TOKENS COMPACT_SUMMARY_BUDGET_TOKENS IDLE_COMPACT IDLE_COMPACT_FLOOR_TOKENS IDLE_COMPACT_MARGIN_MS
  CONSOLE_PORT CONSOLE_SOCKET EVAL_MAX_HEAP_MB EVAL_TIMEOUT_MS HEARTBEAT_MS SUBPROCESS_TIMEOUT_MS RETRY_BASE_MS
  MAX_CALLS_PER_HOUR MAX_OUTPUT_TOKENS MAX_STEPS_PER_TURN
  NODE_NAME NODE_PEERS NODE_TICK CLUSTER_RETRY_MS CLUSTER_CALL_MS CLUSTER_LOCK_MS CLUSTER_ADOPT_MS CLUSTER_SYNC_MS
)
dropped=()
for name in $(compgen -e CULTIVAR_); do
  case " ${node_settings[*]} " in
    *" ${name#CULTIVAR_} "*) args+=(--setenv "$name" "${!name}") ;;
    *)
      case "$name" in
        # Settings of the parts outside (and the ones set further down): expected here, and not worth a word.
        CULTIVAR_STATE | CULTIVAR_GATEWAY_* | CULTIVAR_CLUSTER_NAME | CULTIVAR_CLUSTER_LISTEN | CULTIVAR_CLUSTER_PEERS | CULTIVAR_SANDBOX* | CULTIVAR_WATCHDOG_* | CULTIVAR_TEST_* | CULTIVAR_API_SOCKET | CULTIVAR_NODE_LINK_DIR | CULTIVAR_NODE_COOKIE_FILE) ;;
        *) dropped+=("$name") ;;
      esac
      ;;
  esac
done
if [ ${#dropped[@]} -gt 0 ]; then
  echo "sandbox: not passed inside, since the node does not read them (see node_settings in kernel/sandbox.sh): ${dropped[*]}" >&2
fi

# The gateway's socket, shown at a fixed place inside.
shared=""
if [ -n "${CULTIVAR_API_SOCKET:-}" ]; then
  shared="$(dirname "$CULTIVAR_API_SOCKET")"
  args+=(--ro-bind "$shared" /run/cultivar --setenv CULTIVAR_API_SOCKET "/run/cultivar/$(basename "$CULTIVAR_API_SOCKET")")
fi

# The link's sockets to the other nodes of a cluster, in the same place. They
# are the node's only way to its peers; where each one leads is decided outside.
if [ -n "${CULTIVAR_NODE_LINK_DIR:-}" ]; then
  if [ -z "$shared" ]; then
    args+=(--ro-bind "$CULTIVAR_NODE_LINK_DIR" /run/cultivar)
  elif [ "$shared" != "$CULTIVAR_NODE_LINK_DIR" ]; then
    echo "sandbox: the gateway's socket and the link's sockets must be in the same directory" >&2
    exit 1
  fi
  args+=(--setenv CULTIVAR_NODE_LINK_DIR /run/cultivar)
fi

# The cluster's shared secret, as a file. Never as an argument or a variable
# here: this command line can be read by every user of the machine.
if [ -n "${CULTIVAR_NODE_COOKIE_FILE:-}" ]; then
  args+=(--ro-bind "$CULTIVAR_NODE_COOKIE_FILE" /run/cultivar-cookie --setenv CULTIVAR_NODE_COOKIE_FILE /run/cultivar-cookie)
fi

# bwrap itself starts with an empty environment. The node's comes from --clearenv and --setenv above, but bwrap's own
# process stays alive as process 1 inside the sandbox, and its environment can be read there (/proc/1/environ): left
# as it is, everything given to this script (the parts outside's settings, the cluster's addresses, anything with a
# CULTIVAR_ name) would be readable by the node.
exec env -i "$(command -v bwrap)" "${args[@]}" --chdir "$ROOT" -- "$@"
