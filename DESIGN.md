# molt: design

molt is an agent harness that can modify its own source while it runs. It is
inspired by Pi (pi.dev), reimagined on a runtime built for changing a live
system: Elixir on the BEAM.

This document records the decisions behind the design and the reasons for them.
It is the context for anyone, human or model, who picks the project up.

## The idea

Pi keeps a tiny core and lets the agent write its own extensions. Smalltalk and
Lisp go further: the program is a live, mutable system and you change it from
inside. molt takes that second model seriously. The agent does not edit a
repository from outside and restart; it lives in the running node, inspects it,
and replaces its own modules while they run.

The BEAM was chosen over Smalltalk and Common Lisp because it trades a persistent
image for something an LLM-written system needs more: surviving its own mistakes.

- Isolated processes under supervisors. A bad self-written module crashes one
  process, not the system.
- Hot code loading with two live versions of a module.
- Live introspection of every process.
- A maintained ecosystem.

What is given up: there is no image, so persistence is explicit, and there is no
fix-and-continue debugger. The philosophy is "restart clean from durable state",
not "repair in place".

## Principles

1. **The embryo needs to be recoverable and legible, not good.** It can rewrite
   anything that is bad. The design effort goes into the few things it cannot
   easily modify its way out of.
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
| `Molt.Context` | Builds the prompt from a log. The log is never rewritten; context is a view. |
| `Molt.Model` | One function that calls a model. `Anthropic` and `Fake` backends. |
| `Molt.Eval` | Runs code in a separate process with a timeout and a heap limit. |
| `Molt.Promoter` | The only path by which the source changes. Serialised. |
| `Molt.Reload` | Compiles out of process, then swaps the changed modules into the running node in one atomic step. |
| `Molt.Sh` | Runs external commands with a time limit. |
| `Molt.Trust` | Which sources are trusted; whether a log is tainted. |
| `Molt.Budget` | Caps model calls per hour. |
| `Molt.Health`, `Molt.Heartbeat` | Self-check, and the file the watchdog watches. |
| `Molt.Console` | Plain-text TCP console on localhost. The first interface. |

### The kernel (outside the node, frozen)

Everything under `kernel/`, plus `mix.exs`, `mix.lock` and `deps/`. The promoter
refuses any change that touches these, and inside the sandbox they are mounted
read-only, so the node cannot change them directly either. Only a human changes
them, by hand.

- `kernel/run.sh` starts the system: the gateway, then the watchdog.
- `kernel/gateway.exs` is a separate OS process that holds the API key, adds it
  to model calls, and enforces a budget kept on disk where the node cannot
  reach it. It forwards to one fixed address and serves nothing else.
- `kernel/sandbox.sh` runs a command inside a bubblewrap container. The node,
  and everything it starts, runs through it.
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
kernel. Two socket files are the only ways across: the gateway's, for model
calls, and the console's, for the owner. The gateway's state directory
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
  node cannot modify (today the console; later the gateway).
- `extra` is an opaque slot. The model backend stores the provider's raw content
  blocks there so they can be sent back unchanged.

The log stores molt's own message shapes, never a provider's wire format.
Translation happens at the edge, in the model backend.

Event types in use:

| Type | Meaning | Wakes the loop |
| --- | --- | --- |
| `message` | Text from a person or another source. | yes |
| `event` | A structured outside event. | yes |
| `assistant` | A model reply: text plus zero or more eval requests. Records `seen`, the last event id it had read. | no |
| `eval_result` | The result of one eval. | no |
| `code_changed` | The promoter changed the source. Appended to every log. | no |
| `cancel` | Stop the running turn. | handled directly |
| `cancelled`, `error` | A turn ended without a final reply. Records `seen`. | no |

Whether a loop has work to do is computed from the log alone, using `seen`. A
message that arrives mid-turn is after the reply's `seen` marker, so it triggers
another turn. This is also what lets a loop resume correctly after a crash.

## Loops and routing

- A loop takes a log id; it is not a singleton. An outside event gets its own
  conversation, not a place in the middle of yours.
- The log id is derived from a natural key of the source where there is one, for
  example `slack:workspace:channel:thread`. All derivation lives in
  `Molt.Router.route/1`, the single place to change when the mapping stops being
  one-to-one.
- A loop wakes on log appends, not on console input. The console is one event
  source among many.
- Events that arrive mid-turn queue until the turn ends. `cancel` is the
  exception: it kills the running turn.
- After a code change each loop rebuilds its state at the next turn boundary.

## The change protocol

A model must never hold a lock while it thinks, so the lock covers only
promotion.

1. `Molt.Promoter.checkout/0` creates a git worktree on a new branch from HEAD.
2. The loop edits files in the worktree and can run `Molt.Promoter.test/1`,
   which runs the test suite in a fresh VM. Hot-loaded code is global to a node,
   so a change cannot be tried in the live one.
3. `Molt.Promoter.promote/2` is serialised through one process. It:
   - commits the worktree;
   - refuses if the branch is not based on the current HEAD (the caller rebases
     and retries);
   - refuses if the diff touches the kernel;
   - runs the frozen smoke test and the test suite against the worktree, each in
     a fresh VM;
   - fast-forwards the main checkout, compiles it in a separate process, swaps
     the modules whose compiled code changed into the running node in one atomic
     step, and runs a live health check, which includes a real model call when a
     real backend is configured;
   - on success moves the `last-good` tag and appends `code_changed` to every
     log; on failure resets to the previous commit and reloads.

Source files in git are always the truth. The compiled code in the node is a
cache of them.

The node never compiles its own code, and a module is never absent while it is
being replaced. An earlier version recompiled inside the node, which removes a
module before redefining it; a turn that restarted in that window found the
module missing and crashed. Only modules whose compiled code actually changed
are reloaded, so a process waiting inside an unchanged module is not disturbed.

## Security

Prompt injection cannot be prevented, only contained. No prompt or filter
reliably stops a model from following instructions planted in what it reads. So:
assume any loop that has read untrusted content is compromised, and limit what it
can do.

- **Taint is a property of the log.** A log is tainted once it holds any event
  from an untrusted source.
- **Tainted loops lose main-node eval.** Built now: a tainted loop's eval
  requests are refused. Later they get a sandboxed peer with no network.
- **Promotion needs an untainted loop.** Self-modification makes injection worse
  than in an ordinary agent, because a planted change that is promoted becomes
  permanent. This follows from the previous rule: only main-node eval can reach
  the promoter.
- **Secrets live outside the node.** Built: the gateway holds the API key and
  adds it to outgoing requests, and on Linux the sandbox leaves the node able
  to reach nothing but the gateway. The gateway also owns the budget. Planned:
  the same gateway receives inbound webhooks, verifies them and stamps `source`.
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
change. The embryo has none: HTTP is `:httpc`, JSON is the built-in `JSON`
module, tests are ExUnit. Phoenix LiveView and Bandit are the planned additions
for the web interface, vendored so builds need no network.

Elixir 1.18 or later is required. Protocol consolidation is off so new protocol
implementations can be hot-loaded.

## Guidance for the model

The model already knows Elixir. The prompt is mostly about its situation:

- It lives inside the running system. Eval and reflect; do not behave as if in an
  ordinary repository. Changes are not live until promoted. Never restart the
  node.
- The system map (modules and their one-line descriptions) is generated by
  reflection on every turn, so it cannot go stale.
- `kernel/INVARIANTS.md` gives reasons and is frozen. `NOTEBOOK.md` is the
  agent's own, mutable through the change protocol.
- Each loop is told its own facts: its log and whether it is tainted.

Start small and add guidance only when the logs show a specific failure,
recording the reason next to each addition.

## Known limits

Of the sandbox and gateway:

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
- Eval results are labelled trusted. Once eval can fetch outside content, those
  results need source labels too.
- There is no context compaction. A long log will eventually exceed the model's
  window. `Molt.Context` is the one function to change.
- An eval that is cut off by a crash or a cancel is not re-run. The model is told
  it was interrupted and that its effects are unknown.
- A subprocess that outlives its timeout is abandoned, not killed.
- The BEAM keeps one previous version of a module. Replacing a module a second
  time kills any process still running the oldest version. Loops re-enter their
  code through fully qualified calls on every step, and a killed turn is rebuilt
  from the log, but an eval that promotes twice and replaces a module it is
  running in will be cut off. The rule for the agent is one promotion per eval.
- The view puts events in the order the model experienced them, using `seen`,
  not in log order. Anything that reads a log for display should do the same.

## Build order

1. **The embryo: log, loop, eval, console, promoter, watchdog.** Done.
2. **The sandbox and the gateway, with keys moved out of the node.** Done for
   Linux. A macOS sandbox is still to do.
3. The agent builds its own LiveView interface as a second reader of the log.
   This is the first real test of self-modification.
4. Taint enforcement beyond the simple gate: sandboxed eval for tainted loops,
   and the rules for crossing back.
5. External sources such as Slack. Only after step 4.

Questions the running system will answer better than more design: how big the
kernel really needs to be, how often promotions conflict, and how annoying the
taint rules are day to day.
