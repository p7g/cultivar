# cultivar: design

cultivar is a personal agent that runs as a long-lived service on its owner's
machine, built on Elixir and the BEAM. It is inspired by Pi (pi.dev): a small
core, one way to act, and an agent that grows its own tools.

This document records the decisions behind the design and the reasons for them.
It is the context for anyone, human or model, who picks the project up.

## The idea

cultivar is meant to be an agent you can leave running: one that holds many
conversations, reads things its owner did not write, and stays contained while
it does. What it is for, in order:

1. **Contained.** Everything the agent can reach is decided by a small kernel
   outside it: a sandbox with no network, a gateway that holds the keys and the
   budget, and a watchdog. Anything that has read untrusted content loses the
   ability to run code.
2. **Legible.** All state is plain data on disk: append-only logs, a git
   checkout. The owner can always see what happened and why.
3. **Able to improve itself, through one ordinary path.** The agent can fix its
   own bugs and add its own tools: it edits a branch, the change is tested in
   fresh VMs and checked against the real model, and only then loaded. Every
   change is a commit the owner can read and revert. The kernel is not part of
   this: the agent can draft a change to it, but only the owner can apply one.

The third point is a means, not the goal. It saves the owner from writing every
module by hand, and it is how most of cultivar's body has been built so far: the
owner describes a problem, cultivar builds, tests and promotes the fix. Open-ended
self-modification, where the agent reshapes itself with less supervision, is
explored in a separate project, kudzu. cultivar stays conservative about it.
The name says the same: a cultivar is a plant that keeps growing, in a form a
person selected and keeps tending.

The BEAM was chosen because it is good at surviving mistakes, its own and the
agent's:

- Isolated processes under supervisors. A bad module crashes one process, not
  the system.
- Hot code loading with two live versions of a module, so a change to the body
  does not interrupt the conversations running on it.
- Live introspection of every process.
- A maintained ecosystem.

What is given up: there is no image, so persistence is explicit, and there is no
fix-and-continue debugger. The philosophy is "restart clean from durable state",
not "repair in place".

## Principles

1. **Put the design effort where change is hard.** The body can be improved
   later, by the owner or by cultivar. The boundary, the log format and the
   recovery path cannot easily be fixed from inside, so they get the care.
2. **All state is plain data on disk.** Code can only be swapped safely if
   nothing important lives in the code's own memory. Any process can be killed
   and rebuilt from its log.
3. **One tool: eval.** Files, shell, compiling and reflection are all reachable
   through it. New capabilities are ordinary modules the agent finds by
   reflection, so growing the system is just writing code. There is no tool
   registry.
4. **The prompt explains; the code enforces.** Nothing that matters for safety
   may depend on the model obeying text.
5. **Enforcement that matters lives outside the node.** Eval can overwrite
   anything inside the node, so in-node boundaries are conventions. The real
   boundaries are the watchdog, the gateway and the sandbox.

## The parts

### The body (inside the node, all mutable)

| Module | Job |
| --- | --- |
| `Cultivar.Log` | Append-only event files. All state. |
| `Cultivar.Event` | The event envelope. |
| `Cultivar.Router` | Decides which log an event belongs to, and makes sure a loop is running for it. |
| `Cultivar.Loop` | One per log. Reads the log, calls the model, runs evals, appends results. |
| `Cultivar.Context` | Builds the prompt from a log. The log is never rewritten; context is a view. Starts from the latest `compacted` event. |
| `Cultivar.Compact` | Context compaction: where to cut, the mechanical facts, the summary request, and the triggers (request, size, too long, idle). |
| `Cultivar.Model` | One function that calls a model. `Anthropic` and `Fake` backends. |
| `Cultivar.Eval` | Runs code in a separate process with a timeout and a heap limit. |
| `Cultivar.Promoter` | The only path by which the source changes. Serialised. |
| `Cultivar.Canary` | Run in a fresh VM on new code: makes the promoting conversation's next model call. |
| `Cultivar.Reload` | Compiles out of process, then swaps the changed modules into the running node in one atomic step. |
| `Cultivar.Sh` | Runs external commands with a time limit. |
| `Cultivar.Trust` | Which sources are trusted; whether a log is tainted. |
| `Cultivar.Budget` | Caps model calls per hour. |
| `Cultivar.Health`, `Cultivar.Heartbeat` | Self-check, and the file the watchdog watches. |
| `Cultivar.Console` | Plain-text console (socket file or localhost TCP). The first interface. A connection starts a new conversation (id `YYYYMMDD-HHMMSS-xxxxxxxx`, UTC; the log is created at the first message). Lines: a message, `/continue`, `/resume NAME`, `/logs`, `/new`, `/notices`, `/context`, `/nodes`, and on the attached conversation `/later <text>` (follow-up), `/compact [focus]`, `/cancel`. |
| `Cultivar.Conversations` | Which logs are console conversations (`console` and ids of that form): new ids, listing, last activity, resolving a name or prefix. |
| `Cultivar.Window` | The context window of a model and the one compaction threshold (`CULTIVAR_COMPACT_AT`). Window from `CULTIVAR_CONTEXT_WINDOW`, else the gateway (`GET /v1/models/MODEL`, asked once per model), else a "N tokens > M maximum" error; remembered in `data/context_windows.json`. A token threshold is capped at 90% of a known window; unknown window: 100000. |
| `Cultivar.Notices` | The fixed `notices` log: notes for the owner that belong to no conversation, and which of them have been shown (derived from `notices_shown` events). |

### The kernel (outside the node, frozen)

Everything under `kernel/`, plus `mix.exs`, `mix.lock`, `deps/` and `.github/` (a workflow runs on GitHub with the repository's own token once the owner pushes). The promoter
refuses any change that touches these, and inside the sandbox they are mounted
read-only, so the node cannot change them directly either. Only a human changes
them, by hand.

- `kernel/run.sh` starts the kernel in the foreground. `kernel/install` copies
  `kernel/` to `$CULTIVAR_STATE/kernel`, where the node cannot reach, and can
  run that copy as a service of the user (launchd or systemd); `kernel/ctl`
  controls the service. An installed copy runs the checkout named by
  `CULTIVAR_ROOT`, from the environment or `$CULTIVAR_STATE/kernel.env`, and its
  scripts that run outside the sandbox (`sandbox.sh`, `snapshot.sh`) are its own;
  the scripts that run inside (`node.sh`, the inside half of the link) come from
  the checkout. A `kernel/` in a checkout runs that checkout and ignores
  `CULTIVAR_ROOT`, so a value inherited from elsewhere cannot point it at
  another. The kernel logs at start which files differ between the two.
- `kernel/kernel.exs` is the kernel: one Elixir VM outside the sandbox, with a
  supervisor over the gateway, the outside half of the link in a cluster, the
  snapshots and the watchdog. It stops them on SIGTERM, the node first.
- `kernel/gateway.ex` runs in the kernel (or alone, from `kernel/gateway.exs`).
  It holds the API keys, adds
  them to model calls, and enforces a budget kept on disk where the node cannot
  reach it. It forwards to one fixed address per provider (Anthropic's Messages
  API, and one OpenAI-style Chat Completions API) and serves nothing else.
  It also answers one question about a model, `GET /v1/models/MODEL`: the
  context window and output limit the Anthropic API reports for it, and
  nothing else. The node uses that to decide when a conversation is too long.

  It also decides what a model request may contain. A request can ask the
  provider to act for the node: search the web, fetch an address, connect to
  another server, run code, load an image from a URL. The sandbox cannot see
  any of that. So the gateway forwards a request only when every top-level
  field, tool, beta feature and content block is of a kind it lists, and
  refuses the rest, including kinds that do not exist yet. Only the owner can
  widen the lists (`CULTIVAR_GATEWAY_TOOLS`, `CULTIVAR_GATEWAY_BETAS`,
  `CULTIVAR_GATEWAY_FIELDS`). What it sends upstream is the request as it read and
  checked it, encoded again, never the node's own bytes. The lists say what is
  known to be safe, not what is proven safe: a provider could give an allowed
  field a new meaning that reaches outside, and the gateway would not notice.

  With `CULTIVAR_GATEWAY_JUDGE=watch` it also judges every tool call a reply
  asks for, after passing the reply on, and records the verdict in
  `judge.jsonl` without enforcing it. This is step 1 of
  [docs/judged-authority.md](docs/judged-authority.md). The judge is a model
  call with the instructions in `kernel/judge.md`. It is shown the owner's
  messages, the model text each one replies to and the tool calls, and nothing
  else. The node says which parts of a request are the owner's in the
  `x-cultivar-owner` header, which the gateway does not pass on. On
  Anthropic the answer is held to a JSON schema that lists only the proposed
  ids and the three verdicts. The provider's safety classifier declines some
  transcripts that quote an attack, so the judge's call asks for its fallback
  model where the judge's model accepts one, and the record names the model
  that answered.
- `kernel/sandbox.sh` runs a command inside a bubblewrap container, or on macOS
  under a Seatbelt profile (`kernel/sandbox_macos.sh`). The node, and everything
  it starts, runs through it.
- `kernel/link.ex` joins nodes on different machines into one cluster while
  each node still has no network (see "A cluster of nodes"). `kernel/node.sh`
  is what the watchdog starts inside the sandbox: the inside half of the link,
  in a cluster, and then the node.
- `kernel/watchdog.ex` runs in the kernel, outside the sandbox. It
  starts the node and watches its heartbeat. If the node dies or goes quiet
  while unverified code is checked out, it resets the source to the `last-good`
  tag and restarts. It guards against bugs, not against a hostile node: it
  trusts the `last-good` tag, which the node can move.
- `kernel/snapshot.sh` keeps what lets any change inside the sandbox be undone,
  in `$CULTIVAR_STATE`, where the node cannot reach. The kernel runs it when the watchdog
  it starts, every `CULTIVAR_SNAPSHOT_EVERY_S` seconds (900 by default) and
  before it resets the source after a failure.
  - Code goes to a bare git mirror, `mirror.git`. The checkout's git, run in
    the sandbox, lists every ref and `HEAD`, and writes a bundle of the commits
    the mirror lacks. The mirror stores the bundle's objects, then sets
    `refs/node/` and `refs/node-HEAD` from the list in one transaction. (The
    list is kept apart because a bundle leaves out every ref whose commit the
    mirror already has, such as a branch reset to an older one.) The mirror
    never expires a reflog or prunes an object, so a commit the node resets
    away, or a tag it moves, is still in the mirror's reflog.
  - Everything else goes to `snapshots/<UTC time>/`: the working tree
    (uncommitted changes included) and the data directory. They are copied
    copy-on-write (clonefile on APFS, reflinks on Btrfs and XFS), so a snapshot
    costs only what has changed since the last one; elsewhere they are plain
    copies, and the watchdog log says so. Left out: `.git`, build output and
    dependencies, the frozen kernel files, the node's scratch directory
    (`data/tmp`, a tmpfs on Linux) and sockets. A file with more than one hard
    link is left out too, because it may be a link the node made to a file it
    cannot read, and restoring it would hand the node a copy.
  - Every snapshot from the last day is kept, then the first of each day for
    `CULTIVAR_SNAPSHOT_KEEP_DAYS` (30). Measured on this project's own node,
    with 2.4 GB in its data directory (2.3 GB of it `data/tmp`), a snapshot
    took under two seconds and the first one used 8 MB, the mirror included.
  - `kernel/snapshot.sh list` shows them. `kernel/snapshot.sh restore ID
    [PATH]` puts the data directory, or one path such as `data/logs/X.jsonl`,
    back from a snapshot. It refuses while the node runs, and takes a snapshot
    first, so a restore can be undone too. Code is restored from the mirror
    with git.
- `kernel/smoke_test.exs` is the frozen test every change must pass in a fresh
  VM before it is promoted. It exists so the agent cannot make a change pass by
  weakening the tests.
- `kernel/INVARIANTS.md` is loaded into every prompt. It tells the agent why
  these boundaries exist, so a later version does not tidy them away.

### The boundary

```
  outside the sandbox                  inside the sandbox
  -------------------                  ------------------
  run.sh
   |- gateway  <---- gateway.sock ---- node (model calls)
   |    holds the key, the budget          evals, shell commands,
   |    and the only network access        fresh VMs for tests
   '- watchdog ---- starts, watches -->
  you          ---- console.sock ----> console
```

Inside, there is no network, no view of other processes, no home directory, no
capabilities, and a clean environment. The checkout is writable except for the
kernel. For scratch work the node has a private `/tmp` (memory only, emptied
whenever the node restarts) and `data/home` as its home directory. Two socket files are the only ways across: the gateway's, for model
calls, and the console's, for the owner. In a cluster there is also one socket
file per peer, and one the node listens on, which only the link uses. The gateway's state directory
(`~/.cultivar` by default) holds the key, the budget counters and the usage log,
and is not visible inside at all. Data can still leave through the sockets: to
the model provider in prompts, and to the owner through the console.

On Linux the sandbox is bubblewrap. On macOS it is Seatbelt, which refuses by
path and operation instead of building a separate view of the machine, and is
weaker in four ways: the node can listen on any address (Mix needs a TCP
listener, and Seatbelt cannot tell loopback from the other addresses), it can
connect to loopback ports 4369 and 47100-47199 (for the Erlang nodes and
model-API stand-ins the tests start) whoever listens there, it can see process ids and look up the
directories above the checkout, and its scratch space is `data/tmp`, which
persists. `kernel/sandbox_macos.sh` says why for each. With `CULTIVAR_SANDBOX=off`
the key is still kept out of the node's environment, but nothing stops the
node reading the key file or using the network.

Programs on `PATH` are run outside too: the gateway is `elixir` from it, and
the watchdog runs its commands from inside the checkout. So both sandboxes make
any part of the checkout that is on `PATH` read-only (a flox or devbox
environment lives there), and refuse to start when `PATH` has a relative or
empty entry, which would find programs in the checkout.

The checkout, git history included, belongs to the node. Running git or mix on
it from outside the sandbox would run whatever the node planted there (hooks,
git configuration, code) with the owner's privileges, so the owner uses
`kernel/sandbox.sh git ...` or fetches into a separate clone. A kernel change
the node commits is refused by the promoter but would take effect if a person
checked it out from outside, so it is read first.

A boundary is only as good as the test that tries to cross it. The sandbox was
first written without dropping capabilities, which passed every write test and
still let a node started by root remount the kernel writable.
`test/sandbox_test.exs` tries that and every other escape anyone has thought
of, and grows when someone thinks of another.

## The event envelope

```
{"v": 1, "id": "...", "ts": "...", "log": "...", "source": "...",
 "type": "...", "body": {...}, "extra": {...}}
```

- `v` is the format version. Readers ignore fields they do not know.
- `id` is unique within a log. A source may supply its own (for example a
  webhook delivery id); appending an id that is already present is a no-op, so
  retried deliveries are harmless.
- `log` is the conversation this event belongs to.
- `source` is the trust label. It must be assigned at the boundary by code the
  node cannot modify (today the console; later the gateway). Every console connection has the source
  `console` whichever conversation it is attached to, so trust does not depend on the log id.
- `extra` is an opaque slot. The model backend stores the provider's raw content
  blocks there so they can be sent back unchanged.

The log stores cultivar's own message shapes, never a provider's wire format.
Translation happens at the edge, in the model backend.

Event types in use:

| Type | Meaning | Wakes the loop |
| --- | --- | --- |
| `message` | Text from a person or another source. | yes |
| `event` | A structured outside event. | yes |
| `assistant` | A model reply: text plus zero or more eval requests. Records `seen`, the last event id it had read. `deferred` marks a reply the canary obtained, whose evals nobody has started. | no |
| `evals_started` | The loop has begun running a deferred reply's evals. Written first, so a crash never runs them twice. | no |
| `eval_result` | The result of one eval. | no |
| `code_changed` | The promoter changed the source. Appended to every log. | no |
| `queued` | A follow-up: text to deliver once the current turn has completely finished. Never shown to the model. | no |
| `compact_request` | A request to compact the context (body `focus`, optional). Outstanding until a later `compacted` or `compact_skipped`. Wakes an idle loop to perform it; never shown to the model. | handled as a safe-point task |
| `compacted` | The older part of the log is summarised. Body: `summary`, `covers` (id of the last covered event, in log order), `facts` (computed by code), `trigger`, `requests`; extra: `usage` of the summary call, `context_size_before`. | no |
| `compact_skipped` | A compaction was tried and did nothing: `reason`, `failed` (true if the summary call failed or was empty). Answers outstanding requests. | no |
| `cancel` | Stop the running turn, and discard every `queued` event before it. | handled directly |
| `cancelled`, `error` | A turn ended without a final reply. Records `seen`. | no |

Whether a loop has work to do is computed from the log alone, using `seen`. A
message that arrives mid-turn is after the reply's `seen` marker, so it triggers
another turn. This is also what lets a loop resume correctly after a crash.

### Steering and follow-ups

A message that arrives while a turn is running is *steering*: it is an ordinary
`message`, so the turn's next model call sees it. A *follow-up* is the other
kind: it waits until the turn has completely finished. It is a `queued` event
whose body holds the text, and the same source rules apply as for any event.

- A `queued` event is not shown to the model (`Cultivar.Context` skips it) and does
  not make a loop pending, so `seen` means what it always meant. The canary
  reads the log through the same `Cultivar.Context`, so it ignores queued events
  too.
- When the loop would otherwise go idle (nothing pending, so no deferred evals
  either), it appends one ordinary `message` for each undelivered queued event,
  oldest first and back to back, and carries on with a new turn. The model sees
  them as ordinary messages, so the system prompt is unchanged and no cache is
  lost.
- The delivered message has the id `delivered-<queued id>`, the queued event's
  source (so taint is unchanged), the same body, and `extra.delivered_from` set
  to the queued event's id. Because a duplicate id is ignored, delivering twice
  after a crash does nothing. A crash part-way through leaves the rest to be
  delivered next time.
- "Undelivered" is computed from the log alone (`Cultivar.Loop.undelivered/1`): a
  queued event after the last `cancel`, with no message that has its delivery
  id. A `cancel` discards the queued events before it just by being later in the
  log; nothing else is written.
- A loop with no turn running delivers a queued event at once, and a loop that
  starts (after a restart) with undelivered ones delivers them
  (`Cultivar.Router.resume_all/0` counts them as work).
- A queued event counts for taint as soon as it is in the log, like any event,
  even though the model has not read it yet. That is the safe side.

## Context compaction

A log only grows, so a long conversation would exceed the model's window.
Compaction is an event, never a rewrite: the log stays whole on disk, and
`Cultivar.Context` builds a shorter view from it. Everything below is derivable from
the log alone, so the canary (which reads the log from disk) builds the identical view.

- **The event.** `compacted` carries the summary, `covers` (the id of the last event
  it covers), and `facts` that code fills in from the covered events: counts of
  messages, replies and evals, the files named in `code_changed` events, and the
  commits promoted. In `extra` it carries the usage of the call that wrote the summary
  and `context_size_before`.
- **The view.** Starts from the latest `compacted` event. The summary is the first
  user message, followed by the facts and one line saying the full history is still in
  the log and how to read it with eval. Then every event after the covered one, exactly
  as before: the model-experience order (`seen`) is computed over the whole log first
  and only then is the covered part dropped. `queued` events are unaffected.
- **The cut.** `Cultivar.Compact.plan/2` walks back from the newest event until the keep
  budget (`CULTIVAR_COMPACT_KEEP_TOKENS`, estimated from characters) is used; the newest
  message is always kept. It then moves the cut back to a clean place: events before it
  are a prefix of the view order, and no reply is separated from its eval results (a reply
  with a missing result is never covered). A cut in the middle of a turn is allowed. If
  nothing new would be covered, nothing is done ("nothing to cut").
- **The summary.** One extra model call on the same view the next ordinary call would use
  plus one final user message asking for the summary, so the whole prefix comes from the
  prompt cache. The model must answer in text; any evals it asks for are ignored. The
  skeleton is fixed: Goal; Constraints and preferences; Progress; Decisions and why; Open
  items and next step. If the view already starts with a summary the model is asked to
  update it. A focus text is added to the instruction. A failed or empty summary call
  appends `compact_skipped` and the log carries on as it was.
- **Triggers.** (1) A request: `/compact [focus]` or `Cultivar.Compact.request/1` from eval.
  Both only append a `compact_request`, so a request from inside an eval cannot deadlock;
  the loop performs it between the steps of a turn, or at once when idle. (2) Size: before a
  model call, if the last reported context size is above the threshold of `Cultivar.Window`: `CULTIVAR_COMPACT_AT` (tokens, default 300000, or a share such as `70%`) against the model's context window.
  `Cultivar.Model.context_size/1` gives one number for every backend. Only a size reported
  after the latest `compacted` or `compact_skipped` counts, so stale sizes and failed
  attempts do not repeat. (3) A model call that fails with "prompt too long": compact and
  retry once.
- **Idle compaction.** The Anthropic cache keeps a prefix for a limited time (`CULTIVAR_CACHE_TTL`,
  `5m` or `1h`, the same lifetime on every breakpoint). A summary call made while the old
  prefix is still cached costs a fraction of one made after it expired, and a conversation that
  has gone quiet will expire. So, with `CULTIVAR_IDLE_COMPACT` on (default: only with `1h`, never
  for the openai backend), a loop that goes idle sets a timer for `cache lifetime - margin`
  (`CULTIVAR_IDLE_COMPACT_MARGIN_MS`, default 2 minutes), counted from the start of its last model
  call (recorded in `extra["call_started_ms"]` of the `assistant` event). When it fires, if the
  loop is still idle (no turn, request or follow-up) and the last reported size is above
  `CULTIVAR_IDLE_COMPACT_FLOOR_TOKENS` (default 30000), it compacts with trigger `idle`. The timer
  lives in the process only, which is fine: a restarted loop rebuilds it from the log, and
  never for a call whose cache has already run out. A turn starting cancels it. Because the size
  counts only after the latest compaction attempt, it does not repeat until a new call reports.
- **Taint.** The log is whole, so `Cultivar.Trust.tainted?/1` is unchanged by compaction.

## Loops and routing

- A loop takes a log id; it is not a singleton. An outside event gets its own
  conversation, not a place in the middle of yours.
- The log id is derived from a natural key of the source where there is one, for
  example `slack:workspace:channel:thread`. All derivation lives in
  `Cultivar.Router.route/1`, the single place to change when the mapping stops being
  one-to-one.
- A loop wakes on log appends, not on console input. The console is one event
  source among many.
- **Conversations and notices.** A console connection starts its own conversation
  (`YYYYMMDD-HHMMSS-xxxxxxxx`: sortable, readable, a random suffix and an existence check make it unique)
  and its log comes into being with its first message. `/continue` and `/resume`
  attach a connection to an earlier one (only `console` and ids of that form can be
  attached: not `notices`, not tainted logs, not a job's log). Two connections may share one;
  the message carries a connection token in `extra` so the other connection can show it.
  `Cultivar.Router.route/1` still maps the source `console` to the log `console` for events that name no
  log (the smoke test in the kernel relies on it); the console itself always names one.
  Notes for the owner that belong to no conversation (`cluster_diverged`, catch-up notes, a turn that failed
  after a promotion) go to the log `notices`, where `Cultivar.Event.wake?/1` is false and the router starts no loop,
  so they cost no model call. "Shown" is a `notices_shown` event carrying the id of the last notice shown:
  the unseen ones are those after the furthest marker. `peer_promotion` notes stay with the promoting conversation.
- A message that arrives mid-turn steers: the turn's next model call sees it, or
  a new turn follows if the turn had already read the log for its last call.
  A `queued` event is held until the turn has ended (see "Steering and
  follow-ups"). `cancel` is the exception: it kills the running turn.
- After a code change each loop rebuilds its state at the next turn boundary.
- An eval cut off by a crash or a cancel is not run again. The model is told it
  was interrupted and that its effects are unknown.
- The view puts events in the order the model experienced them (by `seen`),
  not in log order. Anything that shows a log to a person does the same.

## A cluster of nodes

One cultivar can run as several nodes on several machines: the same body, one line
of self-made commits, with each conversation's loop running on the machine
that suits it. The nodes are joined by Erlang's own distribution, so a process
on one node can call or message a process on another as if it were local.

The kernel's part is getting that traffic across the sandbox
boundary without giving the node a network.

```
  machine "mac"                                         machine "vps"
  inside the sandbox        outside                     outside         inside
  ------------------        -------                     -------         ------
  node  -> 127.0.0.2:9100
           link (inside) -> peer-vps.sock
                            link (outside) --- TCP ---> link (outside)
                                                        in.sock <- link (inside) -> 127.0.0.1:9100  node
```

- The node only ever talks to its own loopback. Each peer is a loopback
  address there, in the order of the peer list, and every node listens on port
  9100 of its own loopback. There is no port mapper.
- `kernel/link.ex` runs in two places. The inside half, a process next to the
  node (`kernel/link.exs inside`), joins the loopback addresses to socket files.
  The outside half, in the kernel, is the only part with a network:
  it connects out only to the addresses in the owner's peer list
  (`CULTIVAR_CLUSTER_PEERS`), and accepts connections only from those hosts.
- The outside half runs as the owner with no sandbox, so it never connects to a
  path the node can change: the node could put a symbolic link there, to any
  socket the owner can reach. Its socket files are in its own directory
  (`~/.cultivar/run`, read-only inside). Connections into the node are opened by the
  inside half, which keeps a few open to `in.sock`; the outside half pairs each
  connection from a peer with one of them.
- The link is a pipe, not a filter. It decides where connections may go and
  does not look at what is said over them. (The gateway is the other kind: it
  reads every request.)
- The node is told its own name and its peers' names, never their addresses.
  It cannot add a peer: the list is in the launcher's environment, outside.
- The inside half needs loopback addresses beyond 127.0.0.1, which Linux has.
  On macOS they must be added by hand (`sudo ifconfig lo0 alias 127.0.0.2`, and
  so on), and loopback is the host's, so only one node can run per machine.
  Without a sandbox the node has a network of its own, so the peer list is not
  enforced. A cluster is only as closed as its sandboxes.
- The cluster's shared secret (`~/.cultivar/cookie`) reaches the node as a file,
  never on a command line. It is not what keeps strangers out. The peer list,
  and the access rules of the network between the machines, are.

Decisions taken, and who builds them:

1. **One cultivar, not several.** One body and one line of commits for the whole
   cluster. Built (`Cultivar.Cluster.Sync`): a promotion is made on one node, under
   a cluster-wide lock (an Erlang `:global` lock, held by a small process with
   a lease). Afterwards the commit is offered to every peer as a git bundle;
   the peer checks it as a promotion is checked (descendant of its own commit,
   kernel untouched, the frozen smoke test and the unit tests in fresh VMs, no
   canary since that needs a conversation), fast-forwards, loads, runs its
   health check and tags `last-good`. A node that fails the new code stays on
   its old code and the promoting log gets a `peer_promotion` note saying why;
   nothing is forced back. When a peer connects (and every
   `CULTIVAR_CLUSTER_SYNC_MS`) the nodes compare commits: the one strictly ahead
   offers its commits. If each has commits the other lacks, nothing changes
   and both write one `cluster_diverged` event to the `notices` log (which starts no
   turn, and which the console shows), which the owner has to reconcile. `promote` does not wait for the peers.
2. **One trust domain.** Connected nodes can run code on each other, so every
   machine in the peer list is trusted as much as any other. What a peer can
   reach on this machine is whatever this node's sandbox allows. A machine that
   should be trusted less does not belong in the peer list.
3. **A log lives on one node.** A log's loop runs where the log is. Loops on
   different nodes work together by appending messages to each other's logs
   (`Cultivar.Cluster.tell/3`, `ask/4`, `logs/0`). The receiving node sets the
   source: `node:NAME:LOG` when the sending log is clean, `node-tainted:NAME:LOG`
   when it has read untrusted content, which taints the receiving log like any
   untrusted source. `ask` does not return the reply of a tainted log to an
   eval. (A log's home being fixed by the source that starts it is not built:
   a log is on the node that first wrote it.)
4. **Keys and budgets stay per machine.** Each machine runs its own gateway.
5. **Peers that go quiet.** A peer whose connection closes is noticed at once.
   One that goes silent (a sleeping laptop) is noticed after about
   `CULTIVAR_NODE_TICK` seconds (20 by default; Erlang's own default is 60). Nodes
   do not reconnect on their own; `Cultivar.Cluster` retries the peer list every
   `CULTIVAR_CLUSTER_RETRY_MS`.

Two things follow from how distribution works. A function that exists on only
one node cannot be run on another, so calls between nodes should name a
module and function both sides have, and a promotion has to reach a node
before others call its new functions. And until a silent peer is noticed,
calls to it wait for their timeout rather than failing at once.

## The change protocol

A model must never hold a lock while it thinks, so the lock covers only
promotion.

1. `Cultivar.Promoter.checkout/0` creates a git worktree on a new branch from HEAD.
2. The loop edits files in the worktree and can run `Cultivar.Promoter.test/1`,
   which runs the test suite in a fresh VM. Hot-loaded code is global to a node,
   so a change cannot be tried in the live one.
3. `Cultivar.Promoter.promote/2` is serialised through one process. Before anything
   in the live node changes, it:
   - commits the worktree;
   - refuses if the branch is not based on the current HEAD (the caller rebases
     and retries);
   - refuses if the diff touches the kernel;
   - runs the frozen smoke test and the test suite against the worktree, each in
     a fresh VM;
   - runs the canary, described below.
4. Only then does it fast-forward the main checkout, compile it in a separate
   process, swap the modules whose compiled code changed into the running node
   in one atomic step, and run a short health check there. If that fails it
   resets to the previous commit and reloads. Otherwise it moves the `last-good`
   tag and appends `code_changed` to every log.

### The canary

The tests use a scripted model. They cannot tell whether the real API will
still accept the real conversation, and that is the one thing the agent needs
in order to fix anything else. The first promotion that changed the system
prompt showed this: it passed every test and then every call in its own
conversation failed, so the agent could no longer think.

So the last check is a fresh VM on the new code that reads the promoting
conversation, shows the model "the promotion succeeded" as the result of the
eval that asked for it, and makes the model call the turn would make next
(`Cultivar.Canary`). The call is the real one. Its reply is not thrown away: on
success the promoter writes the result and the reply into the log.

### Promote behaves like exec

From inside a turn, a failed promotion returns `{:error, reason}` to the eval
that called it, with nothing loaded and nothing to roll back. A successful one
does not return. The eval ends at the promote call, and the turn continues on
the new code from the reply the canary obtained. If that reply asked for evals,
they are marked `deferred` so the loop knows nobody has started them.

This puts each outcome where it can be trusted. Failure is only ever handled by
the old code, which is known to work. Success is only ever seen by the new code.
The decision between them is made by the old code waiting on a process's exit
status, never by the code under test. And an eval cannot continue past a
promotion, so it can never find itself running in a module that has been
replaced underneath it.

### What the canary does not cover

It proves one path: the new code can carry on this conversation with the real
model. Other conversations, rarely used paths and features are covered only
where they have tests. The aim is not to verify everything but to verify what
is needed to fix everything else: if the agent can still think, run code,
promote and hear from the owner, any other breakage is one commit away from
being reverted.

Other conversations run on the new code from the moment it is loaded; only the
promoting one has been checked against the real model. A promotion made outside
a turn, or from a process an eval started, has no conversation to check and
gets no canary.

To shorten the time before such breakage is noticed, a turn that ends in an
error within half an hour of a promotion is reported to the conversation that
made the change, once per failing conversation and commit. The same report is
always written to the `notices` log too, so a promotion made by a peer, or by
no conversation, is not lost.

### Hot loading

Source files in git are always the truth. The compiled code in the node is a
cache of them.

The node never compiles its own code, and a module is never absent while it is
being replaced. An earlier version recompiled inside the node, which removes a
module before redefining it; a turn that restarted in that window found the
module missing and crashed. Only modules whose compiled code actually changed
are reloaded, so a process waiting inside an unchanged module is not disturbed.

Hot loading is an optimisation here, not a safety feature. Everything that
decides whether a change is safe happens in fresh processes before it. What hot
loading buys is that other conversations are not interrupted by a promotion.

The BEAM keeps one previous version of a module, so replacing a module a second
time kills any process still running the oldest one. A promoting eval ends at
its promotion and is never caught by this; a turn elsewhere that sits through
two promotions of a module it is running in is killed and rebuilt from its log,
like any crashed process.

## Security

What follows describes the system as built. A plan to replace the taint gate
with a judge in the gateway and approvals the kernel shows is in
[docs/judged-authority.md](docs/judged-authority.md).

Prompt injection cannot be prevented, only contained. No prompt or filter
reliably stops a model from following instructions planted in what it reads. So:
assume any loop that has read untrusted content is compromised, and limit what it
can do.

- **Taint is a property of the log.** A log is tainted once it holds any event
  from an untrusted source.
- **Tainted loops lose main-node eval.** A tainted loop's eval requests are
  refused. A tainted loop therefore cannot run code at all; giving it a
  separate sandbox to run code in is not built.
- **Promotion needs an untainted loop.** Changing its own code makes injection
  worse than in an ordinary agent, because a planted change that is promoted
  becomes permanent. This follows from the previous rule: only main-node eval can reach
  the promoter.
- **Secrets live outside the node.** Built: the gateway holds the API key and
  adds it to outgoing requests, and on Linux the sandbox leaves the node able
  to reach nothing but the gateway. The gateway also owns the budget. Events
  from outside (webhooks and the like) would have to arrive the same way: through
  code outside the node that verifies them and stamps `source`.
- **Tainted-to-trusted crossings are narrow.** Free text passed to a trusted loop
  carries the injection with it. Results cross as fixed-shape data or through
  human approval. This is the least settled part of the design.
- **No loop combines private data, untrusted content and a way to send data
  out.**
- **Rules inside the node are conventions.** The trust gate is enforced by
  `Cultivar.Loop` and the in-node budget by `Cultivar.Budget`, and a trusted loop could
  change either. The gate holds because a tainted loop cannot run code to change
  it; the gateway's budget is the real one.
- **Eval results are trusted because eval sees only the sandbox.** Anything
  that lets outside content into the sandbox (a tainted loop that can run code
  and write files, a download, a provider-run tool) must carry its label with
  it, or the label is lost on the way through.
- **The interface is the root of trust.** Events from it count as the owner. It
  binds to localhost and is reached through Tailscale Serve, which supplies the
  visitor's identity. The node itself stays off the tailnet.

## Dependencies

A curated set is fixed from the start; adding or upgrading one is a kernel
change. cultivar has none: HTTP is `:httpc`, JSON is the built-in `JSON` module,
tests are ExUnit. Any that are added later are vendored, so builds need no
network.

Elixir 1.18 or later is required. Protocol consolidation is off so new protocol
implementations can be hot-loaded.

## Guidance for the model

The model already knows Elixir. The prompt is mostly about its situation:

- It lives inside the running system. Eval and reflect; do not behave as if in an
  ordinary repository. Changes are not live until promoted. Never restart the
  node.
- The system prompt is `priv/prompt.md` and the frozen `kernel/INVARIANTS.md`,
  plus two lines about the loop: its log and whether it is tainted. Nothing in
  it changes from one promotion to the next unless the prompt file itself does.
- That stability is deliberate. The API caches a request by its prefix and ties
  each reasoning block to the system prompt it was made under, so a prompt that
  changed with every promotion threw away the cache and the earlier reasoning
  each time. It also has to be the same in the canary as in the live node,
  which is why it names no paths.
- The system map (modules and their one-line descriptions) is generated from
  the running node and is not in the prompt. The prompt says how to read it
  with eval. A conversation's memory is its log, memory about the code is the
  code and its comments, and what every conversation needs is the prompt.
- The `code_changed` note lists the files a promotion changed, so a running
  conversation knows when to read the map again.

Start small and add guidance only when the logs show a specific failure,
recording the reason next to each addition.

## What cultivar is expected to improve itself

The body is meant to be developed mostly by cultivar itself, with the owner
deciding what to work on and reading what was promoted. That is how the
console's line handling, cut-off replies, faster promotions, the cluster's body
and console conversations were built. These are the kinds of change it should
be able to make on its own, without a change to the kernel:

- **Fixing its own bugs** from what its logs show: a failed turn, a refused
  request, a slow promotion.
- **New tools** as ordinary modules it finds by reflection: helpers to search
  and read its logs, edit files in a worktree, summarise a diff, watch a
  long-running command.
- **Its own context handling**: better compaction summaries, smaller views of
  long eval output, better size estimates.
- **The console**: new commands and better views of conversations and notices.
- **Its prompt**, from failures seen in the logs, recording the reason next to
  each addition.
- **Its tests**, and how long they take, since every promotion runs them.
- **Scheduled work**: timers and periodic jobs written as events in a log, so
  they survive a restart like everything else.
- **Scratch space per conversation** under `data/`, cleaned up when the
  conversation is done, instead of one shared `/tmp`.
- **Finer taint rules** in `Cultivar.Trust`, for example counting each kind of
  provider-run tool as trusted or not, where a kind not listed taints.

Some changes need the owner, because they move the boundary: a dependency, a
new way in or out of the sandbox (a web interface, a webhook, access to files
outside the checkout), a wider gateway policy, or any change to `kernel/`. cultivar
can write and test such a change in a worktree, but the promoter refuses it, and
the owner applies it by hand after reading it.
