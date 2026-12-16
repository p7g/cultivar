#!/usr/bin/env bash
# Snapshots. Kernel file: the promoter refuses changes to it.
#
# Keeps copies of everything the node can change, outside the sandbox, so any
# change made inside it can be undone (floor item 3 in docs/judged-authority.md).
# Nothing here depends on history the node could rewrite.
#
#   - Code: a bare git mirror at $CULTIVAR_STATE/mirror.git. Each run records
#     every ref of the checkout under refs/node/, and its HEAD as refs/node-HEAD. The mirror never
#     expires its reflogs or prunes objects, so a commit the node later resets
#     away or deletes is still there.
#   - Everything else: a copy-on-write copy of the checkout's working tree and
#     of the data directory, at $CULTIVAR_STATE/snapshots/<UTC time>/.
#
# Usage:
#   kernel/snapshot.sh take [REASON]     take one, then prune old ones
#   kernel/snapshot.sh list              one line per snapshot: id, reason
#   kernel/snapshot.sh restore ID [PATH] put a snapshot back; the node must be stopped
#
# PATH is relative to the snapshot: data/logs/X.jsonl, checkout/lib/foo.ex, or
# data (the whole data directory). Without it, the data directory is restored.
# A restore takes a snapshot first, so it can be undone too. Code is restored
# from the mirror with git, by hand.
#
# Environment:
#   CULTIVAR_STATE                kernel state, outside the checkout (default ~/.cultivar)
#   CULTIVAR_DATA                 data directory                     (default <root>/data)
#   CULTIVAR_SNAPSHOT_KEEP_DAYS   how long a daily snapshot is kept  (default 30)

set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
# The checkout, found as kernel/sandbox.sh finds it.
if [ -f "$HERE/SOURCE" ]; then
  ROOT="$(cd "${CULTIVAR_ROOT:?snapshot: the installed kernel needs CULTIVAR_ROOT}" && pwd)"
else
  ROOT="$(cd "$HERE/.." && pwd)"
fi
STATE="${CULTIVAR_STATE:-$HOME/.cultivar}"
DATA="${CULTIVAR_DATA:-$ROOT/data}"
KEEP_DAYS="${CULTIVAR_SNAPSHOT_KEEP_DAYS:-30}"
SNAPS="$STATE/snapshots"
MIRROR="$STATE/mirror.git"
IN="$HERE/sandbox.sh"

# Left out of the copy of the working tree: the git directory (the mirror keeps it), what is rebuilt from source, the
# kernel files the node cannot change, and the data directory, which is copied on its own.
CHECKOUT_SKIP=".git _build deps kernel mix.exs mix.lock .github $(basename "$DATA")"
# Left out of the copy of the data directory: the node's scratch space (a tmpfs on Linux, gone at every restart anyway).
DATA_SKIP="tmp"

say() { echo "snapshot: $*" >&2; }

LOCK=""
trap '[ -n "$LOCK" ] && rm -rf "$LOCK"' EXIT

case "$STATE/" in
  "$ROOT"/*) say "CULTIVAR_STATE ($STATE) must be outside the checkout"; exit 1 ;;
esac

# Copies a file or directory without following symbolic links, sharing blocks with the original where the file system
# can: clonefile on APFS, reflinks on Btrfs and XFS. Anywhere else it is a plain copy, and the first one says so.
clone() {
  case "$(uname)" in
    Darwin) cp -cRp "$1" "$2" 2>/dev/null || cp -Rp "$1" "$2" 2>/dev/null ;;
    *)
      cp -a --reflink=always "$1" "$2" 2>/dev/null && return 0
      [ -e "$SNAPS/.no-reflink" ] || { say "this file system cannot share blocks; snapshots are full copies"; touch "$SNAPS/.no-reflink"; }
      cp -a "$1" "$2" 2>/dev/null
      ;;
  esac
  # A socket or a file the node cannot read may fail to copy. The rest of the snapshot still counts.
  return 0
}

skipped() {
  for name in $2; do [ "$1" = "$name" ] && return 0; done
  return 1
}

# Copies the entries of directory $1 into $2, except the names listed in $3.
copy_tree() {
  mkdir -p "$2"
  for entry in "$1"/* "$1"/.[!.]* "$1"/..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    skipped "$(basename "$entry")" "$3" && continue
    clone "$entry" "$2/"
  done
}

# Removes from snapshot $2 what it must not hold, as found under the original $1, whose entries named in $3 were not
# copied.
tidy() {
  prune_expr=()
  for name in $3; do prune_expr+=(-path "./$name" -o); done
  # A file with more than one link may be a hard link the node made to a file it cannot read. Kept, a restore would
  # hand the node a readable copy of it.
  (cd "$1" && find . \( "${prune_expr[@]}" -false \) -prune -o -type f -links +1 -print 2>/dev/null) | while IFS= read -r path; do
    rm -f "$2/$path" && echo "$(basename "$2")/${path#./}" >>"$(dirname "$2")/skipped"
  done
  find "$2" \( -type s -o -type p \) -delete 2>/dev/null
}

# Copies the checkout's refs into the mirror. Git on the checkout reads the node's repository and its config, so it
# runs inside the sandbox, as every git command on the checkout does (see kernel/watchdog.ex), and skips the system-wide
# config, which the sandbox does not show. It lists every ref and HEAD, and writes a bundle of the commits the mirror
# lacks. The mirror's git reads only those two files. A ref the checkout deleted stays in the mirror.
mirror() {
  # Name the mirror with --git-dir: with safe.bareRepository=explicit, which some environments set, git refuses to
  # find a bare repository any other way.
  m() { git --git-dir="$MIRROR" "$@"; }
  in_checkout() { (cd "$ROOT" && "$IN" env GIT_CONFIG_NOSYSTEM=1 "$@"); }
  [ -d "$MIRROR" ] || git init -q --bare "$MIRROR" || return 1
  # Set these on every run, so a mirror whose first run failed partway still never forgets.
  m config core.logAllRefUpdates always &&
    m config gc.reflogExpire never &&
    m config gc.reflogExpireUnreachable never &&
    m config gc.pruneExpire never &&
    m config gc.auto 0 || return 1

  # The refs are listed apart from the bundle: a bundle leaves out every ref whose commit the mirror already has, such
  # as a branch reset to an older commit, or a HEAD that did not move.
  refs="$STATE/.mirror.refs"
  bundle="$STATE/.mirror.bundle"
  # shellcheck disable=SC2016
  if ! in_checkout sh -c 'git for-each-ref --format="%(objectname) %(refname)" && { head="$(git rev-parse -q --verify HEAD)" && echo "$head HEAD" || true; }' >"$refs" 2>/dev/null; then
    say "the checkout's git could not list its refs for the mirror"
    rm -f "$refs"
    return 1
  fi

  # Send the commits only when the mirror lacks one. An incremental bundle can still be refused (git finds nothing new
  # to send in some histories): then send them all.
  if cut -d' ' -f1 "$refs" | m cat-file --batch-check 2>/dev/null | grep -q ' missing$'; then
    have="$(m for-each-ref --format='^%(objectname)' | sort -u)"
    # shellcheck disable=SC2086
    if ! in_checkout git bundle create - --all HEAD $have >"$bundle" 2>/dev/null &&
      ! in_checkout git bundle create - --all HEAD >"$bundle" 2>/dev/null; then
      say "the checkout's git could not write a bundle for the mirror"
      rm -f "$bundle" "$refs"
      return 1
    fi
    # Unbundling stores the objects and changes no ref.
    if ! m bundle unbundle "$bundle" >/dev/null; then
      say "the mirror could not read the checkout's bundle"
      rm -f "$bundle" "$refs"
      return 1
    fi
    rm -f "$bundle"
  fi

  # Every ref in one transaction. A ref already where it was gets no reflog entry.
  # shellcheck disable=SC2034
  while read -r id name; do
    case "$name" in
      HEAD) echo "update refs/node-HEAD $id" ;;
      refs/*) echo "update refs/node/${name#refs/} $id" ;;
    esac
  done <"$refs" | m update-ref -m "snapshot" --stdin ||
    say "the mirror could not record the checkout's refs"
  rm -f "$refs"
}

take() {
  reason="${1:-}"
  mkdir -p "$SNAPS"
  # One at a time: the watchdog's timer and a failure can come together. A lock older than an hour is from a run that
  # was killed.
  lock="$SNAPS/.lock"
  if ! mkdir "$lock" 2>/dev/null; then
    if [ -n "$(find "$lock" -maxdepth 0 -mmin +60 2>/dev/null)" ]; then rm -rf "$lock" && mkdir "$lock" || return 1; else say "another snapshot is running"; return 1; fi
  fi
  LOCK="$lock"
  # A run killed part-way leaves a partial copy behind.
  rm -rf "$SNAPS"/.partial-*

  mirror

  id="$(date -u +%Y%m%dT%H%M%SZ)"
  [ -e "$SNAPS/$id" ] && { sleep 1; id="$(date -u +%Y%m%dT%H%M%SZ)"; }
  partial="$SNAPS/.partial-$id"
  rm -rf "$partial"
  mkdir -p "$partial"
  copy_tree "$ROOT" "$partial/checkout" "$CHECKOUT_SKIP"
  [ -d "$DATA" ] && copy_tree "$DATA" "$partial/data" "$DATA_SKIP"
  # A worktree's build output and dependencies are rebuilt from its source.
  for dir in "$partial"/data/worktrees/*/_build "$partial"/data/worktrees/*/deps; do [ -e "$dir" ] && rm -rf "$dir"; done
  tidy "$ROOT" "$partial/checkout" "$CHECKOUT_SKIP"
  [ -d "$DATA" ] && tidy "$DATA" "$partial/data" "$DATA_SKIP"
  date +%s >"$partial/taken"
  printf '%s\n' "$reason" >"$partial/reason"
  mv "$partial" "$SNAPS/$id"
  prune
  rm -rf "$lock"
  LOCK=""
  echo "$id"
}

# Keeps every snapshot from the last day, and the first of each earlier day for KEEP_DAYS days.
prune() {
  now=$(date +%s)
  last_day=""
  for dir in "$SNAPS"/2*; do
    [ -f "$dir/taken" ] || continue
    taken=$(cat "$dir/taken")
    age=$((now - taken))
    day="$(basename "$dir" | cut -c1-8)"
    if [ "$age" -gt $((KEEP_DAYS * 86400)) ]; then
      rm -rf "$dir"
    elif [ "$age" -gt 86400 ] && [ "$day" = "$last_day" ]; then
      rm -rf "$dir"
    fi
    last_day="$day"
  done
}

list() {
  for dir in "$SNAPS"/2*; do
    [ -d "$dir" ] && printf '%s  %s\n' "$(basename "$dir")" "$(cat "$dir/reason" 2>/dev/null)"
  done
}

restore() {
  id="${1:-}"
  path="${2:-data}"
  [ -n "$id" ] && [ -d "$SNAPS/$id" ] || { say "no snapshot '$id'; see kernel/snapshot.sh list"; return 1; }
  case "$path" in
    /* | *..*) say "PATH is relative to the snapshot and has no '..'"; return 1 ;;
    data | data/*) target="$DATA${path#data}" ;;
    checkout/*) target="$ROOT/${path#checkout/}" ;;
    *) say "PATH starts with data or checkout/"; return 1 ;;
  esac
  source="$SNAPS/$id/$path"
  [ -e "$source" ] || [ -L "$source" ] || { say "$path is not in snapshot $id"; return 1; }
  pid="$(cat "$DATA/node.pid" 2>/dev/null)"
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then say "the node is running (pid $pid); stop it first"; return 1; fi

  before="$(take "before restoring $path from $id")" || return 1
  if [ "$path" = data ]; then
    # The scratch space is not in snapshots, so it stays as it is.
    for entry in "$DATA"/* "$DATA"/.[!.]* "$DATA"/..?*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue
      skipped "$(basename "$entry")" "$DATA_SKIP" || rm -rf "$entry"
    done
    copy_tree "$source" "$DATA" ""
  else
    rm -rf "$target"
    mkdir -p "$(dirname "$target")"
    clone "$source" "$target"
  fi
  say "restored $path from $id; the state before is snapshot $before"
}

case "${1:-}" in
  take) shift; take "$@" ;;
  list) list ;;
  restore) shift; restore "$@" ;;
  *) echo "usage: kernel/snapshot.sh take [REASON] | list | restore ID [PATH]" >&2; exit 2 ;;
esac
