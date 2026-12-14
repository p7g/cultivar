# molt: design

molt is a personal agent that runs as a long-lived service on its owner's
machine, built on Elixir and the BEAM. It is inspired by Pi (pi.dev): a small
core, one way to act, and an agent that grows its own tools.

This document records the decisions behind the design and the reasons for them.
It is the context for anyone, human or model, who picks the project up.

## The idea

molt is meant to be an agent you can leave running: one that holds many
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
module by hand, and it is how most of molt's body has been built so far: the
owner describes a problem, molt builds, tests and promotes the fix. Open-ended
self-modification, where the agent reshapes itself with less supervision, is
explored in a separate project, kudzu. molt stays conservative about it.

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
   later, by the owner or by molt. The boundary, the log format and the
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
| `Molt.Log` | Append-only event files. All state. |
| `Molt.Event` | The event envelope. |
| `Molt.Router` | Decides which log an event belongs to, and makes sure a loop is running for it. |
| `Molt.Loop` | One per log. Reads the log, calls the model, runs evals, appends results. |
| `Molt.Context` | Builds the prompt from a log. The log is never rewritten; context is a view. Starts from the latest `compacted` event. |
| `Molt.Compact` | Context compaction: where to cut, the mechanical facts, the summary request, and the triggers (request, size, too long, idle). |
| `Molt.Model` | One function that calls a model. `Anthropic` and `Fake` backends. |
| `Molt.Eval` | Runs code in a separate process with a timeout and a heap limit. |
| `Molt.Promoter` | The only path by which the source changes. Serialised. |
| `Molt.Canary` | Run in a fresh VM on new code: makes the promoting conversation's next model call. |
| `Molt.Reload` | Compiles out of process, then swaps the changed modules into the running node in one atomic step. |
| `Molt.Sh` | Runs external commands with a time limit. |
| `Molt.Trust` | Which sources are trusted; whether a log is tainted. |
| `Molt.Budget` | Caps model calls per hour. |
| `Molt.Health`, `Molt.Heartbeat` | Self-check, and the file the watchdog watches. |
| `Molt.Console` | Plain-text console (socket file or localhost TCP). The first interface. A connection starts a new conversation (id `YYYYMMDD-HHMMSS-xxxxxxxx`, UTC; the log is created at the first message). Lines: a message, `/continue`, `/resume NAME`, `/logs`, `/new`, `/notices`, `/context`, `/nodes`, and on the attached conversation `/later <text>` (follow-up), `/compact [focus]`, `/cancel`. |
| `Molt.Conversations` | Which logs are console conversations (`console` and ids of that form): new ids, listing, last activity, resolving a name or prefix. |
| `Molt.Window` | The context window of a model and the one compaction threshold (`MOLT_COMPACT_AT`). Window from `MOLT_CONTEXT_WINDOW`, else the gateway (`GET /v1/models/MODEL`, asked once per model), else a "N tokens > M maximum" error; remembered in `data/context_windows.json`. A token threshold is capped at 90% of a known window; unknown window: 100000. |
| `Molt.Notices` | The fixed `notices` log: notes for the owner that belong to no conversation, and which of them have been shown (derived from `notices_shown` events). |

### The kernel (outside the node, frozen)

Everything under `kernel/`, plus `mix.exs`, `mix.lock`, `deps/` and `.github/` (a workflow runs on GitHub with the repository's own token once the owner pushes). The promoter
refuses any change that touches these, and inside the sandbox they are mounted
read-only, so the node cannot change them directly either. Only a human changes
them, by hand.

- `kernel/run.sh` starts the system: the gateway, then the watchdog.
- `kernel/gateway.exs` is a separate OS process that holds the API keys, adds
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
  widen the lists (`MOLT_GATEWAY_TOOLS`, `MOLT_GATEWAY_BETAS`,
  `MOLT_GATEWAY_FIELDS`). What it sends upstream is the request as it read and
  checked it, encoded again, never the node's own bytes.
- `kernel/sandbox.sh` runs a command inside a bubblewrap container. The node,
  and everything it starts, runs through it.
- `kernel/link.exs` joins nodes on different machines into one cluster while
  each node still has no network (see "A cluster of nodes"). `kernel/node.sh`
  is what the watchdog starts inside the sandbox: the inside half of the link,
  in a cluster, and then the node.
- `kernel/watchdog.sh` runs as a separate OS process, outside the sandbox. It
  starts the node and watches its heartbeat. If the node dies or goes quiet
  while unverified code is checked out, it resets the source to the `last-good`
  tag and restarts.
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
(`~/.molt` by default) holds the key, the budget counters and the usage log,
and is not visible inside at all.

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

The log stores molt's own message shapes, never a provider's wire format.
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

- A `queued` event is not shown to the model (`Molt.Context` skips it) and does
  not make a loop pending, so `seen` means what it always meant. The canary
  reads the log through the same `Molt.Context`, so it ignores queued events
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
- "Undelivered" is computed from the log alone (`Molt.Loop.undelivered/1`): a
  queued event after the last `cancel`, with no message that has its delivery
  id. A `cancel` discards the queued events before it just by being later in the
  log; nothing else is written.
- A loop with no turn running delivers a queued event at once, and a loop that
  starts (after a restart) with undelivered ones delivers them
  (`Molt.Router.resume_all/0` counts them as work).
- A queued event counts for taint as soon as it is in the log, like any event,
  even though the model has not read it yet. That is the safe side.

## Context compaction

A log only grows, so a long conversation would exceed the model's window.
Compaction is an event, never a rewrite: the log stays whole on disk, and
`Molt.Context` builds a shorter view from it. Everything below is derivable from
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
- **The cut.** `Molt.Compact.plan/2` walks back from the newest event until the keep
  budget (`MOLT_COMPACT_KEEP_TOKENS`, estimated from characters) is used; the newest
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
- **Triggers.** (1) A request: `/compact [focus]` or `Molt.Compact.request/1` from eval.
  Both only append a `compact_request`, so a request from inside an eval cannot deadlock;
  the loop performs it between the steps of a turn, or at once when idle. (2) Size: before a
  model call, if the last reported context size is above the threshold of `Molt.Window`: `MOLT_COMPACT_AT` (tokens, default 300000, or a share such as `70%`) against the model's context window.
  `Molt.Model.context_size/1` gives one number for every backend. Only a size reported
  after the latest `compacted` or `compact_skipped` counts, so stale sizes and failed
  attempts do not repeat. (3) A model call that fails with "prompt too long": compact and
  retry once.
- **Idle compaction.** The Anthropic cache keeps a prefix for a limited time (`MOLT_CACHE_TTL`,
  `5m` or `1h`, the same lifetime on every breakpoint). A summary call made while the old
  prefix is still cached costs a fraction of one made after it expired, and a conversation that
  has gone quiet will expire. So, with `MOLT_IDLE_COMPACT` on (default: only with `1h`, never
  for the openai backend), a loop that goes idle sets a timer for `cache lifetime - margin`
  (`MOLT_IDLE_COMPACT_MARGIN_MS`, default 2 minutes), counted from the start of its last model
  call (recorded in `extra["call_started_ms"]` of the `assistant` event). When it fires, if the
  loop is still idle (no turn, request or follow-up) and the last reported size is above
  `MOLT_IDLE_COMPACT_FLOOR_TOKENS` (default 30000), it compacts with trigger `idle`. The timer
  lives in the process only, which is fine: a restarted loop rebuilds it from the log, and
  never for a call whose cache has already run out. A turn starting cancels it. Because the size
  counts only after the latest compaction attempt, it does not repeat until a new call reports.
- **Taint.** The log is whole, so `Molt.Trust.tainted?/1` is unchanged by compaction.

## Loops and routing

- A loop takes a log id; it is not a singleton. An outside event gets its own
  conversation, not a place in the middle of yours.
- The log id is derived from a natural key of the source where there is one, for
  example `slack:workspace:channel:thread`. All derivation lives in
  `Molt.Router.route/1`, the single place to change when the mapping stops being
  one-to-one.
- A loop wakes on log appends, not on console input. The console is one event
  source among many.
- **Conversations and notices.** A console connection starts its own conversation
  (`YYYYMMDD-HHMMSS-xxxxxxxx`: sortable, readable, a random suffix and an existence check make it unique)
  and its log comes into being with its first message. `/continue` and `/resume`
  attach a connection to an earlier one (only `console` and ids of that form can be
  attached: not `notices`, not tainted logs, not a job's log). Two connections may share one;
  the message carries a connection token in `extra` so the other connection can show it.
  `Molt.Router.route/1` still maps the source `console` to the log `console` for events that name no
  log (the smoke test in the kernel relies on it); the console itself always names one.
  Notes for the owner that belong to no conversation (`cluster_diverged`, catch-up notes, a turn that failed
  after a promotion) go to the log `notices`, where `Molt.Event.wake?/1` is false and the router starts no loop,
  so they cost no model call. "Shown" is a `notices_shown` event carrying the id of the last notice shown:
  the unseen ones are those after the furthest marker. `peer_promotion` notes stay with the promoting conversation.
- A message that arrives mid-turn steers: the turn's next model call sees it, or
  a new turn follows if the turn had already read the log for its last call.
  A `queued` event is held until the turn has ended (see "Steering and
  follow-ups"). `cancel` is the exception: it kills the running turn.
- After a code change each loop rebuilds its state at the next turn boundary.

## A cluster of nodes

One molt can run as several nodes on several machines: the same body, one line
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
                                                        -> in.sock
                                                           link (inside) -> 127.0.0.1:9100  node
```

- The node only ever talks to its own loopback. Each peer is a loopback
  address there, in the order of the peer list, and every node listens on port
  9100 of its own loopback. There is no port mapper.
- `kernel/link.exs` runs as two processes. The inside half joins the loopback
  addresses to socket files. The outside half is the only part with a network:
  it connects out only to the addresses in the owner's peer list
  (`MOLT_CLUSTER_PEERS`), and accepts connections only from those hosts.
- The link is a pipe, not a filter. It decides where connections may go and
  does not look at what is said over them. (The gateway is the other kind: it
  reads every request.)
- The node is told its own name and its peers' names, never their addresses.
  It cannot add a peer: the list is in the launcher's environment, outside.
- The cluster's shared secret (`~/.molt/cookie`) reaches the node as a file,
  never on a command line. It is not what keeps strangers out. The peer list,
  and the access rules of the network between the machines, are.

Decisions taken, and who builds them:

1. **One molt, not several.** One body and one line of commits for the whole
   cluster. Built (`Molt.Cluster.Sync`): a promotion is made on one node, under
   a cluster-wide lock (an Erlang `:global` lock, held by a small process with
   a lease). Afterwards the commit is offered to every peer as a git bundle;
   the peer checks it as a promotion is checked (descendant of its own commit,
   kernel untouched, the frozen smoke test and the unit tests in fresh VMs, no
   canary since that needs a conversation), fast-forwards, loads, runs its
   health check and tags `last-good`. A node that fails the new code stays on
   its old code and the promoting log gets a `peer_promotion` note saying why;
   nothing is forced back. When a peer connects (and every
   `MOLT_CLUSTER_SYNC_MS`) the nodes compare commits: the one strictly ahead
   offers its commits. If each has commits the other lacks, nothing changes
   and both write one `cluster_diverged` event to the `notices` log (which starts no
   turn, and which the console shows), which the owner has to reconcile. `promote` does not wait for the peers.
2. **One trust domain.** Connected nodes can run code on each other, so every
   machine in the peer list is trusted as much as any other. What a peer can
   reach on this machine is whatever this node's sandbox allows. A machine that
   should be trusted less does not belong in the peer list.
3. **A log lives on one node.** A log's loop runs where the log is. Loops on
   different nodes work together by appending messages to each other's logs
   (`Molt.Cluster.tell/3`, `ask/4`, `logs/0`). The receiving node sets the
   source: `node:NAME:LOG` when the sending log is clean, `node-tainted:NAME:LOG`
   when it has read untrusted content, which taints the receiving log like any
   untrusted source. `ask` does not return the reply of a tainted log to an
   eval. (A log's home being fixed by the source that starts it is not built:
   a log is on the node that first wrote it.)
4. **Keys and budgets stay per machine.** Each machine runs its own gateway.
5. **Peers that go quiet.** A peer whose connection closes is noticed at once.
   One that goes silent (a sleeping laptop) is noticed after about
   `MOLT_NODE_TICK` seconds (20 by default; Erlang's own default is 60). Nodes
   do not reconnect on their own; `Molt.Cluster` retries the peer list every
   `MOLT_CLUSTER_RETRY_MS`.

Two things follow from how distribution works. A function that exists on only
one node cannot be run on another, so calls between nodes should name a
module and function both sides have, and a promotion has to reach a node
before others call its new functions. And until a silent peer is noticed,
calls to it wait for their timeout rather than failing at once.

## The change protocol

A model must never hold a lock while it thinks, so the lock covers only
promotion.

1. `Molt.Promoter.checkout/0` creates a git worktree on a new branch from HEAD.
2. The loop edits files in the worktree and can run `Molt.Promoter.test/1`,
   which runs the test suite in a fresh VM. Hot-loaded code is global to a node,
   so a change cannot be tried in the live one.
3. `Molt.Promoter.promote/2` is serialised through one process. Before anything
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
(`Molt.Canary`). The call is the real one. Its reply is not thrown away: on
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

## Security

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
- **The interface is the root of trust.** Events from it count as the owner. It
  binds to localhost and is reached through Tailscale Serve, which supplies the
  visitor's identity. The node itself stays off the tailnet.

## Dependencies

A curated set is fixed from the start; adding or upgrading one is a kernel
change. molt has none: HTTP is `:httpc`, JSON is the built-in `JSON` module,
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

## Known limits

Of the sandbox and gateway:

- **The link's outside half connects to a socket file the node controls.** In a
  cluster, a connection from a peer is handed to `$MOLT_DATA/link/in.sock`. The
  outside half checks that this is a socket before connecting, but the node owns
  the directory and can swap a symbolic link in between the check and the
  connect. The outside half runs as the owner with no sandbox, so a peer could
  then reach any socket the owner can (a session bus, a Docker socket). Do not
  run a cluster until this is fixed: the outside half should accept connections
  that the inside half makes to a socket in a directory only the outside can
  write, instead of connecting into the node's directory.
- **Results of provider-run tools do not taint a log.** If the owner allows one
  (`MOLT_GATEWAY_TOOLS`, such as `web_search`), its results arrive inside the
  model's reply, whose source is `model`, which is trusted. `Molt.Trust` has to
  count them as untrusted before any such tool is allowed.
- **The cluster's body half is tested on one machine only.** The tests use real
  nodes on the loopback, each with its own checkout. A promotion check on a peer
  takes as long as a promotion does, and the promoting node waits for the
  peers only in the background. Nodes on different histories are not merged.
- **The link has been run on one machine only**, with TCP on the loopback
  standing in for the network between machines. It has not been run between
  real machines, across Erlang versions, or with a laptop asleep for hours.
- **The link's inside half needs loopback addresses beyond 127.0.0.1.** Linux
  has them. With `MOLT_SANDBOX=off` on macOS they must be added by hand, and
  there the node also has a network of its own, so the peer list is not
  enforced. A cluster is only as closed as its sandboxes.
- **The request policy is a list of what is known to be safe, not a proof.**
  It reflects the two providers' APIs as read in December 2026. A provider
  could give an already-allowed field a new meaning that reaches outside, and
  the gateway would not notice. Text sent to the model can also still name a
  URL; that is harmless only as long as no provider-run tool is allowed.
- **Linux only.** The sandbox uses bubblewrap. On macOS the system runs with
  `MOLT_SANDBOX=off`: the key is still kept out of the node's environment, but
  nothing stops the node reading the key file or using the network.
- **The checkout belongs to the node, including its git history.** Do not run
  git or mix on the live checkout from outside the sandbox: a compromised node
  could have planted hooks, git configuration or code that those tools would
  run with your privileges. Use `kernel/sandbox.sh git ...`, or fetch from it
  into a separate clone. For the same reason, kernel files are protected from
  direct writes, but a node could commit a change to them, and that change
  would take effect if a person later checked it out from outside. Review
  before you do. A stronger layout would run the kernel from a separate,
  owner-controlled clone; that is not built.
- **The watchdog guards against bugs, not against a hostile node.** It trusts
  the `last-good` tag, which the node can move.
- **No resource limits.** The node can fill the disk or exhaust memory.
- **Data can still leave through the two sockets:** to the model provider in
  prompts, and to the owner through the console.
- **The sandbox is only as good as its test.** It was first written without
  dropping capabilities, which passed every write test and still let a node
  started by root remount the kernel writable. `test/sandbox_test.exs` now
  tries that and the other escapes it could think of. Add to it when you think
  of another.

Of the body:

- The in-node budget is a convention, and it resets on restart. The gateway's
  budget is the real one.
- The trust gate is enforced by `Molt.Loop`, which a trusted loop could change.
  It holds against tainted loops because they have no eval at all.
- Eval results are labelled trusted. Eval cannot fetch outside content today, but
  it can read any file in the sandbox, so anything that lets untrusted content
  be written to a file (a tainted loop that can run code, a download) needs the
  file labelled too, or the label is lost on the way through.
- Compaction (see above) estimates sizes from characters (4 per token), does not count
  the system prompt or tool definition in the keep budget, and cannot shrink a single
  message that is larger than the window.
- An eval that is cut off by a crash or a cancel is not re-run. The model is told
  it was interrupted and that its effects are unknown.
- A subprocess that outlives its timeout is abandoned, not killed.
- The BEAM keeps one previous version of a module. Replacing a module a second
  time kills any process still running the oldest version. A promoting eval
  ends at the promotion, so it is never caught by this, but a turn in another
  conversation that sits through two promotions of a module it is running in
  will be killed and rebuilt from the log.
- During a promotion, other conversations run on the new code from the moment
  it is loaded. It has passed the tests and the canary by then, but only the
  promoting conversation has been checked against the real model.
- A promotion made outside a turn, or from a process an eval started, has no
  conversation to check, so it gets no canary.
- The view puts events in the order the model experienced them, using `seen`,
  not in log order. Anything that reads a log for display should do the same.

## What molt is expected to improve itself

The body is meant to be developed mostly by molt itself, with the owner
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
- **Finer taint rules** in `Molt.Trust`, for example counting each kind of
  provider-run tool as trusted or not, where a kind not listed taints.

Some changes need the owner, because they move the boundary: a dependency, a
new way in or out of the sandbox (a web interface, a webhook, access to files
outside the checkout), a wider gateway policy, or any change to `kernel/`. molt
can write and test such a change in a worktree, but the promoter refuses it, and
the owner applies it by hand after reading it.
