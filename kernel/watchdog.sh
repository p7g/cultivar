#!/usr/bin/env bash
# The watchdog. Kernel file: the promoter refuses changes to it.
#
# Runs outside the node, as its own OS process. It starts the node and watches
# the heartbeat file the node writes while it is healthy. If the node exits or
# the heartbeat goes stale, it restarts the node. If the checked-out source is
# not the commit tagged `last-good`, it first puts the source back to that
# commit, keeping the rejected commit under a tag so nothing is lost.
#
# It also takes the snapshots that let any change inside the sandbox be undone
# (kernel/snapshot.sh): before the node first starts, every
# CULTIVAR_SNAPSHOT_EVERY_S seconds, and before it puts the source back after a
# failure.
#
# The node, and every git command run here on its checkout, goes through
# kernel/sandbox.sh. The watchdog itself stays outside, where the node cannot
# see or signal it.
#
# Usage: kernel/watchdog.sh          (from anywhere; Ctrl-C stops the node too)
#        kernel/run.sh starts this together with the gateway.
#
# Environment:
#   CULTIVAR_DATA               data directory            (default: <root>/data)
#   CULTIVAR_WATCHDOG_STALE_S   heartbeat age that counts as dead   (default 30)
#   CULTIVAR_WATCHDOG_GRACE_S   time allowed to boot and compile    (default 180)
#   CULTIVAR_WATCHDOG_POLL_S    how often to look                   (default 2)
#   CULTIVAR_STATE              kernel state, where snapshots go    (default ~/.cultivar)
#   CULTIVAR_SNAPSHOT_EVERY_S   time between snapshots              (default 900)

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export CULTIVAR_ROOT="$ROOT"
export CULTIVAR_DATA="${CULTIVAR_DATA:-$ROOT/data}"
export CULTIVAR_STATE="${CULTIVAR_STATE:-$HOME/.cultivar}"
SNAPSHOT_EVERY="${CULTIVAR_SNAPSHOT_EVERY_S:-900}"
SNAPPED=0
STALE="${CULTIVAR_WATCHDOG_STALE_S:-30}"
GRACE="${CULTIVAR_WATCHDOG_GRACE_S:-180}"
POLL="${CULTIVAR_WATCHDOG_POLL_S:-2}"
HEARTBEAT="$CULTIVAR_DATA/heartbeat"
IN="$ROOT/kernel/sandbox.sh"
NODE=""
TAGGED=""
STARTED=0
FAILS=0

cd "$ROOT" || exit 1
mkdir -p "$CULTIVAR_DATA"

say() { echo "[watchdog $(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$CULTIVAR_DATA/watchdog.log"; }

mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }

# The checkout is the node's to write, so git only ever touches it from inside the sandbox.
git() { "$IN" git "$@"; }

# Takes a snapshot. A failed one is logged and the watchdog carries on: a missing snapshot must not stop the node.
snapshot() {
  if id="$("$ROOT/kernel/snapshot.sh" take "$1" 2>>"$CULTIVAR_DATA/watchdog.log")"; then
    say "snapshot $id ($1)"
  else
    say "could not take a snapshot ($1)"
  fi
  SNAPPED=$(date +%s)
}

# A sleep that a signal can interrupt, so stopping the watchdog never has to wait one out.
nap() { sleep "$1" & wait $!; }

start() {
  rm -f "$HEARTBEAT"
  "$IN" "$ROOT/kernel/node.sh" >>"$CULTIVAR_DATA/node.log" 2>&1 &
  NODE=$!
  echo "$NODE" >"$CULTIVAR_DATA/node.pid"
  STARTED=$(date +%s)
  say "started node (pid $NODE) at $(git rev-parse --short HEAD)"
}

stop() {
  [ -n "$NODE" ] || return 0
  kill "$NODE" 2>/dev/null
  for _ in 1 2 3 4 5; do kill -0 "$NODE" 2>/dev/null || break; sleep 1; done
  kill -9 "$NODE" 2>/dev/null
  wait "$NODE" 2>/dev/null
  NODE=""
}

# Put the source back to the last commit known to run, if it has moved off it.
revert() {
  git rev-parse -q --verify refs/tags/last-good >/dev/null || return 0
  stamp="$(date +%Y%m%d-%H%M%S)"
  if [ -n "$(git status --porcelain)" ]; then
    git stash push -u -q -m "watchdog $stamp" && say "stashed uncommitted changes as 'watchdog $stamp'"
  fi
  if [ "$(git rev-parse HEAD)" != "$(git rev-parse 'last-good^{commit}')" ]; then
    git tag "rejected-$stamp" HEAD
    git reset -q --hard last-good
    say "reset the source to last-good ($(git rev-parse --short HEAD)); the previous commit is tagged rejected-$stamp"
  fi
}

fail() {
  say "$1"
  stop
  # Before the source is put back, so the state the node failed in can be looked at, or restored.
  snapshot "before recovering: $1"
  revert
  FAILS=$((FAILS + 1))
  if [ "$FAILS" -gt 1 ]; then
    pause=$((FAILS * 5)); [ "$pause" -gt 60 ] && pause=60
    say "failure $FAILS in a row; waiting ${pause}s before restarting"
    nap "$pause"
  fi
  start
}

healthy() {
  FAILS=0
  [ -n "$TAGGED" ] && return 0
  # The first healthy run of a fresh checkout defines last-good.
  git rev-parse -q --verify refs/tags/last-good >/dev/null || { git tag last-good HEAD && say "tagged $(git rev-parse --short HEAD) as last-good"; }
  TAGGED=1
}

trap 'say "stopping"; stop; exit 0' INT TERM

snapshot "the watchdog started"
start
while nap "$POLL"; do
  now=$(date +%s)
  [ $((now - SNAPPED)) -ge "$SNAPSHOT_EVERY" ] && snapshot "every ${SNAPSHOT_EVERY}s"
  if ! kill -0 "$NODE" 2>/dev/null; then
    fail "the node exited"
  elif [ -f "$HEARTBEAT" ]; then
    if [ $((now - $(mtime "$HEARTBEAT"))) -gt "$STALE" ]; then
      fail "the heartbeat is more than ${STALE}s old"
    else
      healthy
    fi
  elif [ $((now - STARTED)) -gt "$GRACE" ]; then
    fail "no heartbeat ${GRACE}s after starting"
  fi
done
