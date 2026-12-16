#!/usr/bin/env bash
# The sandbox on macOS. Kernel file: the promoter refuses changes to it.
#
# kernel/sandbox.sh runs this on macOS instead of bubblewrap. It runs a command
# under a Seatbelt profile (sandbox-exec), which denies everything that is not
# allowed below. The aim is the bubblewrap container's, and the differences
# come from what Seatbelt can and cannot do:
#
#   - no network, except the gateway's socket file, the link's socket files,
#     and socket files in the checkout (the console's, and those the tests
#     make). Unlike Linux there is no private loopback: the TCP ports Erlang
#     distribution needs on it (see "Loopback" below) are the host's.
#   - other processes cannot be signalled or inspected. They can still be
#     listed by process id (sysctl), which is how macOS works.
#   - the checkout is writable, except kernel/, mix.exs, mix.lock, deps/ and
#     .github/, and any part of it that is on PATH. They are refused by path,
#     so no rename, link or mode change gets around it either.
#   - no home directory and no gateway state. Only system directories and the
#     toolchain can be read, and not the data package managers keep under
#     /opt/homebrew/var and /usr/local/var. Paths are not hidden, as they are under bubblewrap:
#     the directories above the checkout can be looked up (not listed), and
#     paths outside keep their names (the gateway's socket is not at /run/cultivar).
#   - no terminal: the sandbox cannot open one, read from one or use ioctl on
#     one, which closes TIOCSTI (typing into the owner's shell). A terminal on
#     stdin is replaced with /dev/null, and stdout and stderr are reached
#     through pipes.
#   - no Mach services, so nothing can ask launchd, LaunchServices or any other
#     system daemon to act for it outside the sandbox. Setuid programs do not run.
#     The one exception is securityd (com.apple.SecurityServer), through which
#     Erlang reads the system's root certificates, and without which every
#     :httpc request fails, even to the gateway. It opens a keychain only for a
#     process that can read its file, and the owner's keychains are under ~/Library.
#   - a clean environment: only PATH, the locale and CULTIVAR_* settings get in.
#     The temporary directory is $CULTIVAR_DATA/tmp, which is not emptied.
#
# Loopback. Unlike Linux, there is no private loopback: 127.0.0.1 inside is the
# host's. Mix (1.18 and later) listens on a random loopback port in every run,
# and the tests a promotion runs start Erlang nodes (which need epmd, port 4369,
# and a distribution port) and stand-ins for the model API that they connect
# to. Seatbelt can limit ports but not who listens on them, and its "localhost"
# means every address of this machine when listening, so:
#   - listening is allowed, on any port and any address. Anything that can reach
#     this machine can connect to what the node listens on, as without a
#     sandbox. Only a firewall closes that.
#   - connecting is allowed only to loopback ports 4369 and 47100-47199, and in
#     a cluster 9100 (kernel/node.sh). Whatever else on this machine listens on
#     those ports can be reached from inside. The range is uncommon on purpose,
#     and is given to the node as CULTIVAR_LOOPBACK_PORTS, for tests to listen
#     on, and to every VM as its range of distribution ports (ERL_AFLAGS).
#   - Mix's lock between OS processes is turned off (MIX_OS_CONCURRENCY_LOCK=0):
#     it works by connecting to random ports, which is refused.

# Usage: called by kernel/sandbox.sh, with the same arguments and environment.

set -eu

# The checkout, found as kernel/sandbox.sh finds it.
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -f "$HERE/SOURCE" ]; then GIVEN="${CULTIVAR_ROOT:?sandbox: the installed kernel needs CULTIVAR_ROOT}"; else GIVEN="$HERE/.."; fi
ROOT="$(cd -P "$GIVEN" && pwd -P)"
ROOT_AS_GIVEN="$(cd "$GIVEN" && pwd -L)"
mkdir -p "$CULTIVAR_DATA"
DATA="$(cd -P "$CULTIVAR_DATA" && pwd -P)"

if [ ! -x /usr/bin/sandbox-exec ]; then
  echo "sandbox: /usr/bin/sandbox-exec is missing, so the node will not be started." >&2
  echo "sandbox: set CULTIVAR_SANDBOX=off to run with no sandbox at all." >&2
  exit 1
fi

# The profile is built as text, so every path that goes in it is quoted here.
# (A path with a line break is refused before that, below.)
quote() {
  local s="${1//\\/\\\\}"
  printf '"%s"' "${s//\"/\\\"}"
}
regex_quote() {
  local s
  s="$(printf '%s' "$1" | sed 's/[][\\.^$*+?(){}|/"]/\\&/g')"
  printf '#"%s"' "$s"
}

# Seatbelt checks the path a file really has, after symbolic links
# (/tmp is /private/tmp, /var is /private/var), so every path is resolved first.
real() {
  if [ -d "$1" ]; then (cd -P "$1" && pwd -P); else echo "$(cd -P "$(dirname "$1")" && pwd -P)/$(basename "$1")"; fi
}

readable=()  # read-only
writable=()  # read and write
frozen=()    # read-only, inside something writable
lookup=()    # may be looked up and its attributes read, but not listed

# Every directory above a path, so that the path can be reached and the
# current directory found (getcwd looks at each of them).
above() {
  local dir="$1"
  while [ "$dir" != "/" ] && [ -n "$dir" ]; do
    dir="$(dirname "$dir")"
    lookup+=("$dir")
  done
}

# System directories, read-only. /private/etc holds master.passwd and the SSH host
# keys, but they are readable only by root. /opt is left out: Homebrew's prefix
# there holds databases and other data (var/) as well as programs.
for dir in /usr /bin /sbin /System /private/etc /private/var/select /private/var/db/timezone /private/var/db/dyld /nix /Library/Apple/usr; do
  [ -d "$dir" ] && readable+=("$dir")
done
# /tmp, /var and /etc are symbolic links into /private, read when a path goes through them.
lookup+=(/tmp /var /etc /private /private/var /private/var/db)

# The toolchain, wherever it is installed: the same directories as under bubblewrap.
# git in /usr/bin is a stub that asks xcrun for the real one, and xcrun needs
# Mach services and a cache in /tmp. So the real one is found here, outside, and
# its directory goes first on PATH inside.
path_inside="$PATH"
tools=()
for tool in erl elixir mix git; do
  path="$(command -v "$tool")" || { echo "sandbox: $tool is not on PATH" >&2; exit 1; }
  if [ "$tool" = git ] && [ "$path" = /usr/bin/git ] && [ -x /usr/bin/xcrun ]; then
    if found="$(/usr/bin/xcrun -f git 2>/dev/null)" && [ -x "$found" ]; then
      path="$found"
      path_inside="$(dirname "$found"):$PATH"
    fi
  fi
  tools+=("$path")
done
# The directory a tool is in, and the installation behind it (an Erlang
# installation's bin/ is a script that needs the lib/ and erts-*/ next to it).
# Unlike bubblewrap, not the directory above the one on PATH: for Homebrew that
# is the whole prefix, data included, and the installation is reached anyway.
for path in "${tools[@]}"; do
  # The way to it as written on PATH, which may go through symbolic links
  # (a flox environment is one) that are looked up but need not be listed.
  above "$path"
  for dir in "$(dirname "$path")" "$(dirname "$(dirname "$(real "$path")")")"; do
    case "$(basename "$dir")" in erts-*) dir="$(dirname "$dir")" ;; esac
    [ -d "$dir" ] && readable+=("$(real "$dir")")
  done
done

# PATH is also used outside: the gateway and the watchdog run commands from it
# (elixir, date, sleep, ...), and the watchdog runs in the checkout. If the node
# could put a program in a directory on PATH, it would run outside. So a
# relative entry, which would be looked up in the checkout, is refused, and any
# part of the checkout that is on PATH (a flox or devbox environment, say) is
# frozen, links included. That is checked on the path as written as well as the
# path behind it, since its links lead out of the checkout.
frozen_path=()
case "$PATH" in *::* | :* | *:) echo "sandbox: PATH has an empty entry, which outside the sandbox finds programs in the checkout. Remove it." >&2; exit 1 ;; esac
IFS=':' read -r -a entries <<<"$PATH"
for entry in ${entries[@]+"${entries[@]}"}; do
  case "$entry" in
    /*) ;;
    *) echo "sandbox: PATH has a relative entry (\"$entry\"), which outside the sandbox finds programs in the checkout. Remove it." >&2; exit 1 ;;
  esac
  for dir in "$entry" "$( [ -d "$entry" ] && real "$entry")"; do
    case "$dir" in
      "$ROOT" | "$ROOT_AS_GIVEN") echo "sandbox: the checkout itself is on PATH, so outside the sandbox programs are found in it. Remove it." >&2; exit 1 ;;
      "$ROOT"/?*) rest="${dir#"$ROOT"/}" ;;
      "$ROOT_AS_GIVEN"/?*) rest="${dir#"$ROOT_AS_GIVEN"/}" ;;
      *) continue ;;
    esac
    frozen_path+=("$ROOT/${rest%%/*}")
  done
done

IFS=':' read -r -a extra <<<"${CULTIVAR_SANDBOX_RO:-}"
for dir in ${extra[@]+"${extra[@]}"}; do
  [ -n "$dir" ] && [ -e "$dir" ] && readable+=("$(real "$dir")")
done

# The checkout: writable, with the kernel read-only on top.
writable+=("$ROOT")
case "$DATA/" in "$ROOT"/*) ;; *) writable+=("$DATA") ;; esac
for item in kernel mix.exs mix.lock deps .github; do
  frozen+=("$ROOT/$item")
done
frozen+=(${frozen_path[@]+"${frozen_path[@]}"})

mkdir -p "$DATA/home" "$DATA/tmp"
for dir in "${readable[@]}" "${writable[@]}"; do above "$dir"; done

# The gateway's socket, the link's socket files and the cluster's secret are
# reached where they are. Their directories can be neither listed nor looked up.
sockets=()
socket_dirs=()
env_inside=()
if [ -n "${CULTIVAR_API_SOCKET:-}" ]; then
  sockets+=("$(real "$CULTIVAR_API_SOCKET")")
  env_inside+=("CULTIVAR_API_SOCKET=$(real "$CULTIVAR_API_SOCKET")")
fi
if [ -n "${CULTIVAR_NODE_LINK_DIR:-}" ]; then
  socket_dirs+=("$(real "$CULTIVAR_NODE_LINK_DIR")")
  env_inside+=("CULTIVAR_NODE_LINK_DIR=$(real "$CULTIVAR_NODE_LINK_DIR")")
fi
secret=""
if [ -n "${CULTIVAR_NODE_COOKIE_FILE:-}" ]; then
  secret="$(real "$CULTIVAR_NODE_COOKIE_FILE")"
  env_inside+=("CULTIVAR_NODE_COOKIE_FILE=$secret")
fi

# -- the profile -------------------------------------------------------------

# Loopback ports the node may connect to: see the top of this file.
LOOPBACK_FIRST=47100
LOOPBACK_LAST=47199

for path in "${lookup[@]}" "${readable[@]}" "${writable[@]}" "${frozen[@]}" ${sockets[@]+"${sockets[@]}"} ${socket_dirs[@]+"${socket_dirs[@]}"} "$secret"; do
  case "$path" in *$'\n'*) echo "sandbox: a path has a line break in it, which the profile cannot hold: $path" >&2; exit 1 ;; esac
done

# Prints one rule, "(OPERATION (FILTER path) ...)", each path once.
rule() {
  local operation="$1" filter="$2" path
  shift 2
  printf '(%s' "$operation"
  for path in "$@"; do printf '%s\n' "$path"; done | awk '!seen[$0]++' | while IFS= read -r path; do
    printf ' (%s %s)' "$filter" "$(quote "$path")"
  done
  echo ')'
}

# The profile goes on sandbox-exec's command line, not in a file: a file the
# node could reach would be the node's to rewrite before the next command runs.
profile="$(
  echo '(version 1)'
  echo '(deny default)'

  echo '(allow process-fork)'
  echo '(allow process-exec)'
  echo '(allow signal (target same-sandbox))'
  echo '(allow process-info* (target same-sandbox))'
  echo '(allow sysctl-read)'
  # Root certificates for Erlang: see the top of this file.
  echo '(allow mach-lookup (global-name "com.apple.SecurityServer"))'
  # POSIX semaphores and shared memory, which have names but no files: libc and the VM use them.
  echo '(allow ipc-posix-sem)'
  echo '(allow ipc-posix-shm)'

  # The dynamic loader reads the root directory itself.
  echo '(allow file-read* (literal "/"))'
  rule 'allow file-read-metadata' literal "${lookup[@]}"
  rule 'allow file-read*' subpath "${readable[@]}" "${frozen[@]}"
  # The data package managers keep (the databases Homebrew installs, say), even where their programs are readable.
  rule 'deny file-read*' subpath /opt/homebrew/var /usr/local/var
  rule 'allow file-read* file-write*' subpath "${writable[@]}"
  # After the line above, so that it wins.
  rule 'deny file-write*' subpath "${frozen[@]}"

  # Devices: the harmless ones, and none of the terminals.
  echo '(allow file-read* file-write-data (literal "/dev/null") (literal "/dev/zero"))'
  echo '(allow file-read* (literal "/dev/random") (literal "/dev/urandom") (literal "/dev"))'
  echo '(allow file-read* file-write-data (subpath "/dev/fd"))'
  echo '(allow file-ioctl (literal "/dev/null") (literal "/dev/zero"))'

  # Socket files in the checkout: the console's, and the tests'.
  printf '(allow network-bind network-inbound network-outbound'
  for d in "${writable[@]}"; do printf ' (local unix-socket (subpath %s)) (remote unix-socket (subpath %s))' "$(quote "$d")" "$(quote "$d")"; done
  echo ')'
  for s in ${sockets[@]+"${sockets[@]}"}; do printf '(allow network-outbound (remote unix-socket (path-literal %s)))\n' "$(quote "$s")"; done
  for d in ${socket_dirs[@]+"${socket_dirs[@]}"}; do printf '(allow network-outbound (remote unix-socket (path-regex %s)))\n' "$(regex_quote "^$d/[^/]+$")"; done
  [ -n "$secret" ] && printf '(allow file-read* (literal %s))\n' "$(quote "$secret")"

  # Loopback: see the top of this file.
  echo '(allow network-bind network-inbound (local ip "localhost:*"))'
  echo '(allow network-outbound (remote ip "localhost:4369"))'
  for port in $(seq "$LOOPBACK_FIRST" "$LOOPBACK_LAST"); do
    echo "(allow network-outbound (remote ip \"localhost:$port\"))"
  done
  if [ -n "${CULTIVAR_NODE_LINK_DIR:-}" ]; then echo '(allow network-outbound (remote ip "localhost:9100"))'; fi
)"

# -- the environment ---------------------------------------------------------

env_inside+=(
  "PATH=$path_inside"
  "HOME=$DATA/home"
  "TMPDIR=$DATA/tmp/"
  "LANG=${LANG:-en_US.UTF-8}"
  "LC_ALL=${LC_ALL:-en_US.UTF-8}"
  "CULTIVAR_ROOT=$ROOT"
  "CULTIVAR_DATA=$DATA"
  # Loopback: see the top of this file.
  "CULTIVAR_LOOPBACK_PORTS=$LOOPBACK_FIRST-$LOOPBACK_LAST"
  "ERL_AFLAGS=-kernel inet_dist_listen_min $LOOPBACK_FIRST inet_dist_listen_max $LOOPBACK_LAST"
  "MIX_OS_CONCURRENCY_LOCK=0"
)
for name in TERM MIX_ENV ELIXIR_ERL_OPTIONS; do
  [ -n "${!name:-}" ] && env_inside+=("$name=${!name}")
done
for name in $(compgen -e CULTIVAR_); do
  case "$name" in CULTIVAR_ROOT | CULTIVAR_DATA | CULTIVAR_LOOPBACK_PORTS | CULTIVAR_STATE | CULTIVAR_GATEWAY_* | CULTIVAR_CLUSTER_* | CULTIVAR_SANDBOX* | CULTIVAR_API_SOCKET | CULTIVAR_NODE_LINK_DIR | CULTIVAR_NODE_COOKIE_FILE) ;; *) env_inside+=("$name=${!name}") ;; esac
done

# No terminal inside: see the top of this file. And a file inherited as stdout
# or stderr is checked like any other, so one outside the checkout (a log next
# to it, say) could not be written to. Each of those is replaced with a pipe,
# read by cat outside, which ends when the command does.
if [ -t 0 ]; then exec </dev/null; fi
if [ ! -p /dev/stdout ]; then exec > >(cat); fi
if [ ! -p /dev/stderr ]; then exec 2> >(cat >&2); fi

cd "$ROOT"
exec /usr/bin/env -i "${env_inside[@]}" /usr/bin/sandbox-exec -p "$profile" "$@"
