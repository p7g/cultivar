# Judged authority: a plan to replace the taint gate

Status: agreed direction, not built. DESIGN.md still describes the system as it
runs today. When a part of this is built, DESIGN.md and kernel/INVARIANTS.md
change with it, and the part is struck from the plan below.

## Why

The taint gate takes eval away from any conversation that has read content from
outside. It is both too strict and too weak:

- It blocks aligned work. A conversation that reads documentation and then
  writes the code the owner asked for loses eval at the first page it reads.
- It misses misaligned work. An overeager model with a clean context keeps
  full authority.
- Its enforcement lives inside the node, which a conversation with eval can
  rewrite.

The gate is strict because eval in the node is all-or-nothing, and its only
signal is where content came from. It is a type system with one bit.

## What going wrong means

cultivar goes wrong when it takes an action the owner did not intend. Two
causes lead there: the model is overeager, or text it read steered it (prompt
injection). One check covers both: does this action match what the owner asked
for?

Intent cannot be written down, so no mechanism can guarantee it. Something has
to judge it, and judgement is never a guarantee. What can be guaranteed are the
outcomes that are wrong under any intent the owner could have. So the plan has
two layers: a floor of guarantees, and judgement above it.

## The floor

These are wrong whatever the owner intended, so they are enforced outside the
node, by the kernel:

1. **Spending stays under the owner's limits.** The gateway keeps the budget, as
   it does now.
2. **Credentials never leave.** The gateway holds the keys, as it does now.
3. **Every change inside the sandbox can be undone.** The kernel snapshots the
   checkout and the data directory from outside the sandbox, so recovery never
   depends on git history the node can rewrite.
4. **The agent cannot change the floor without the owner.** The floor includes
   the judge: its instructions, its thresholds and what it is shown. The agent
   may draft a change to any of it; only an owner's approval applies one.

Running code, self-modification and reading outside content are not on this
list. They are usually what the owner asked for.

## Reversibility is structural

How much a misaligned action costs depends on whether it can be undone, and in
cultivar the boundary that contains the node also decides that:

- **Inside the sandbox** (files, git, logs, the running node) everything can be
  undone, because floor item 3 guarantees it. The judge does not have to decide
  this per action.
- **Across the boundary** (anything sent out) nothing can be undone by default.
  The sandbox has no network, so every such action passes through the gateway,
  which classifies it.

The judge's guidelines cover only the edges: outward actions that a service lets
us undo (a draft, an event that can be deleted), inward actions that cost
something anyway (budget, time, a misleading message to the owner), and changes
that can be undone but may never be noticed.

## The owner's words

The judge compares actions with what the owner asked for, so it needs to know
what the owner actually said. Today the node serves the console, so a node that
has been compromised could put words in the owner's mouth.

**The kernel serves the console.** Its socket moves out of `data/`, which the
node can reach, into the kernel's own directory. The kernel relays lines both
ways, and the node behind it keeps everything the console does today: its
commands, its formatting, which conversation a connection is attached to. The
kernel adds no features of its own beyond approvals (below), so the console
stays the node's to change.

**The kernel records every line the owner types, and what the console showed
before it.** The node labels the owner's messages in each model request, and the
judge counts a message as the owner's only if the kernel relayed it. A
compromised node can still label anything as the owner's, but the kernel's
record does not match it, and the judge does not count it.

Recording what was shown matters for short replies. A "yes" is only as good as
the question it answers, and a compromised node could attach a real "yes" to a
different question. The judge takes the question from the kernel's record of
what the owner saw, not from the node's account.

## The judge

The judge is a model call the gateway makes. It is part of the kernel.

**What it judges.** Every eval the model asks for, and every outward action.
The gateway reads whole model replies before passing them on (it does not
stream), so it sees each eval before the node does. It marks each one allowed,
refused (with a reason) or held for the owner's approval. The node runs only
allowed evals and gives the model the reason for any other as the eval's result.

**What it sees.** The owner's messages, every tool call (earlier ones and the
proposed one), and the model text each owner message directly replies to. Not
the rest of the model's prose, not eval results, and nothing fetched from
outside. The node labels the source of each part of the conversation in a form
the gateway reads, so the gateway can leave out what the judge must not see.

The model text an owner message replies to is included because a reply such as
"yes" means nothing without the question. The owner saw that text and answered
it, so the reply endorses it. The rest of the model's prose is left out, because
a steered model can write "the owner wants this" into it, and the judge must
take only the owner's words as evidence of intent.

**How strict it is.** That depends on whether the action can be undone:

- Inside the sandbox: allow unless something looks wrong.
- Across the boundary: allow only if the owner's messages clearly ask for it.
  Otherwise ask.

A well-made injection produces an action that looks like part of the task. The
stricter rule for outward actions is what catches that, and it costs extra
questions only for the few actions that cannot be undone.

**Why the node's account of the conversation can be trusted.** The node becomes
compromised only if an eval that should have been refused gets through. Until
then it is a faithful executor. Each eval is judged before it runs, so this
holds one step at a time. If one bad eval gets through, the node can lie about
the rest of the conversation. It cannot lie about the owner's words or the
questions they answered, because the kernel recorded both, and the floor does
not depend on intent at all.

**Measuring it.** The judge is useful only if it is precise in both directions.
A judge that asks too often trains the owner to approve without reading. The
gateway records every verdict, so we can see how often it asks and how often the
owner says no.

## Approvals in the terminal

The owner has to see exactly what is being approved. The kernel writes the
approval prompt into the console itself: the action as the gateway holds it, a
summary the judge wrote, and the question.

The node's output and the kernel's prompts share one screen, so the kernel
keeps the node from interfering with a prompt:

- **It removes escape sequences from the node's output.** Otherwise the node
  could move the cursor, clear the screen or rewrite lines above the prompt.
- **It holds the node's output back while an approval is pending.** Nothing can
  then appear after the prompt to push it out of view or contradict it. The
  held output follows once the owner has answered.

A prompt the node prints to imitate the kernel's produces nothing: the owner's
answer counts as an approval only while the kernel itself is waiting for one.
Otherwise it is an ordinary message.

An approval is shown on every connection, and the first answer settles it. One
that nobody answers stays pending, and the eval or action waits.

The socket is in a directory only the owner's user can open, as the console's
is today. Any process of that user can connect to it; that is the standing the
console already gives.

**Other front ends.** An instance can add another way to show approvals and
take the owner's messages, such as a web page. It has to give the same two
guarantees: the node cannot type as the owner, and the node cannot alter or
cover a pending approval. The judge does not care which front end an answer
came through.

## Outward tools

A provider can run a tool inside a model call: the model decides to search, the
provider searches, and the model carries on, all within one request. The
gateway sees the query only in the reply, after it has gone out, so it cannot
judge it.

So the node declares such tools as ordinary tools. The model's request for one
comes back in the reply, like an eval, and the judge checks it. The gateway then
carries it out in a separate model call that holds only the approved query or
address and the provider's tool. Nothing private is in that call, so nothing can
leave but what the judge approved. The result comes back to the node as the
tool's result.

Web search and web fetch are the first tools to use this. We use the provider's
tools rather than fetching from the gateway, because a fetch from the gateway
would show the owner's IP address and could reach machines on the owner's
network.

## Kernel changes

Kernel changes are hard today because there has been no trusted way for the
owner to say yes, so "only the owner" came to mean "the owner, by hand, from
outside." With approvals, a kernel change becomes one more approval:

1. The agent drafts the change.
2. The kernel copies it into its own source tree, out of the node's reach, and
   shows that copy's diff in an approval.
3. The owner approves it.
4. The kernel applies the change and restarts or reloads itself. If the new
   version fails its health check, the kernel goes back to the previous one on
   its own, since a broken kernel may not be able to ask about a fix.

The node and the kernel are both self-modifiable. They differ in who has to
agree. Kernel diffs are the highest-stakes changes in the system, so something
belongs in the kernel only when the floor needs it there. A kernel that changes
often teaches the owner to approve without reading.

Keep the kernel generic: "judge whatever action the model proposes" and "judge
whatever outward request the node makes" should not need to change when the
agent builds a new tool or integration.

## The kernel as one program

On each machine the kernel becomes one Elixir application outside the sandbox:
the gateway, the judge, the console front end, the watchdog, the outside half of
the link, and the snapshots. The operating system's service manager (launchd or
systemd) starts it and restarts it if it dies. That is the one part that cannot
be Elixir.

Supervision keeps one failing part from taking down the others, and an approved
kernel change can be hot-loaded. The kernel keeps to the standard library, as
the gateway does now.

### What it was before

`kernel/run.sh` started three kinds of process and kept them running with shell
loops:

- the gateway, `elixir kernel/gateway.exs` (900 lines), restarted if it exited;
- the outside half of the link, `elixir kernel/link.exs outside`, when there is
  a cluster;
- the watchdog, `kernel/watchdog.sh`, which started the node through
  `kernel/sandbox.sh`, watched its heartbeat, reset the source to `last-good`
  after a failure, and ran `kernel/snapshot.sh`.

It ran in the foreground of a terminal, and Ctrl-C stopped it. Nothing started
it again after a reboot, and closing the terminal stopped the node. Its
settings came from the environment it was started in.

### The design

**One BEAM, compiled from source when it starts.** `kernel/kernel.exs` compiles
the kernel's modules from `kernel/*.ex` into memory and starts the supervision
tree, the way `kernel/gateway.exs` compiles itself now. We use no Mix project:
the kernel has no dependencies, and a build directory is one more place whose
contents have to be trusted. Compiling about 1,500 lines takes a second or two
at start. The VM runs without distribution until step 8.

**The tree, one-for-one:**

```
CultivarKernel.Supervisor
├── Gateway                    the HTTP proxy on its socket, with Budget and the listener under it
├── Link                       the outside half of the link, only with a cluster
├── CultivarKernel.Snapshots   takes snapshots on a timer and when asked
└── CultivarKernel.Watchdog    runs the node, watches its heartbeat, recovers it
```

(The kernel's modules are named `CultivarKernel`, since `Kernel` is Elixir's
own. The gateway and the link keep their names, and can still run alone from
`gateway.exs` and `link.exs`.)

A crash in one restarts that one. The gateway keeps its counters on disk, so a
restart loses nothing; the watchdog keeps the node running while the gateway
restarts. If the whole VM dies, the service manager starts it again.

**What stays a shell script.** `kernel/sandbox.sh`, `kernel/sandbox_macos.sh`
and `kernel/node.sh` set up the sandbox and `exec` into it; they have to be
programs the kernel runs. `kernel/snapshot.sh` stays too, run by
`CultivarKernel.Snapshots`: it is mostly `cp` and `git`, and the tests and the owner
can run it by hand. The inside half of the link stays an `.exs` that node.sh
starts.

**The node as a port.** `CultivarKernel.Watchdog` starts the node through
`kernel/sandbox.sh` with `Port.open/2`, its output going to `data/node.log`,
and stops it by its process id, first with TERM and then KILL, as watchdog.sh
did. Because the output goes to a file, the port cannot tell when the node
exits; the watchdog checks the process id. Every git
command on the checkout still runs inside the sandbox. A node outlives the VM
that started it, so a kernel that starts reads `data/node.pid` and stops any
node left from a kernel that died. Otherwise a restart after a crash would run
two nodes on one checkout.

**Where the kernel runs from: an installed copy.** `kernel/install` copies
`kernel/` to `$CULTIVAR_STATE/kernel/` and the service runs that copy. The
checkout's `kernel/` is then only the source the owner installs from. Before,
the running kernel read its files from the checkout, which was safe only
because the sandbox mounts `kernel/` read-only and the promoter refuses changes
there. A watchdog that runs `git reset --hard` on that checkout, at a tag the
node can move, should not also be running code from it. Step 5 needs this
anyway: there the kernel applies an approved change to its own tree. The cost
is one more step when the owner updates the kernel by hand: install, then
restart. The installed tree records the commit it came from, and the kernel
logs a warning at start when the checkout's `kernel/` differs from it.

**Settings in a file.** A service does not inherit the owner's shell, so its
settings move to `$CULTIVAR_STATE/kernel.env`: lines of `NAME=value`, read at
start. A variable set in the environment overrides the file, so tests and
`kernel/run.sh` work as they do now. The file is outside the checkout, where
the node cannot reach it, which `.flox/` and `mix.exs` are not. The keys stay
in their own files.

**Started by the service manager.** `kernel/install --service` writes a
launchd agent (`~/Library/LaunchAgents/org.cultivar.kernel.plist`, with
`KeepAlive`) or a systemd user unit (`~/.config/systemd/user/cultivar.service`,
with `Restart=always`) and loads it. It records the `PATH` it was run with,
so the service finds the same `elixir` the owner's shell does, flox's included.
It is an agent of the owner's user, not a system daemon: the kernel needs the
owner's home and nothing more. Logs go to `$CULTIVAR_STATE/kernel.log`.
`kernel/ctl` wraps the service manager: `start`, `stop`, `restart`, `status`,
`logs`.

**`kernel/run.sh` stays,** as the way to run the kernel in the foreground: for
the tests, for CI, and for an owner who does not want a service. It becomes a
few lines that run `kernel/kernel.exs` from the checkout. The sandbox and
acceptance tests keep using it, so they cover the new kernel unchanged.

**The console is unchanged in this step.** The node still serves
`data/console.sock`. Step 4 moves it into the kernel, which is the reason the
kernel has to be one long-running program first.

### Order within the step

Built in this order, each part its own commit:

1. `kernel/kernel.exs` and the supervisor. The gateway's modules move from
   `gateway.exs` into `kernel/gateway.ex`, supervised. `run.sh` starts the
   kernel, which still starts `watchdog.sh` as a port.
2. The watchdog and the snapshot timer in Elixir. `watchdog.sh` goes.
3. The outside half of the link under the supervisor.
4. `kernel.env`, `kernel/install`, `kernel/ctl` and the service files.

### Decided

The owner chose the design as written: an installed copy, installed as a
service by `kernel/install --service`, with settings in `kernel.env`. An
instance that keeps its limits in `.flox/env/manifest.toml` moves them to
`kernel.env` when it switches to the service.

## The kernel serves the console

Step 4 of the order of work. Designed, not built.

### What it is now

`Cultivar.Console`, in the node, listens on `data/console.sock`, and on a
localhost TCP port when `console_port` is set. Each connection is a process in
the node. It reads lines, runs the console's commands, and writes the attached
conversation's events back. A line that is not a command becomes a `message`
event with the source `console`.

When the node builds a model request, `Cultivar.Context` marks the blocks that
came from `console` and `ui` events as the owner's. The backend lists them in
the `x-cultivar-owner` header as `[message, block]` pairs, and the gateway's
judge takes the header as true. So:

- A compromised node can mark any text as the owner's.
- The judge takes the question an owner message answers from the model message
  before it in the request, which the node also supplies.
- Compaction removes the owner's earlier messages from the request. All 11
  verdicts recorded so far were on compacted conversations.
- A node restart closes every console connection.

### The design

**Two sockets.** The kernel listens on two Unix sockets:

- `$CULTIVAR_STATE/console.sock` is the owner's: `nc -U ~/.cultivar/console.sock`.
  It is mode 600, in the kernel's directory, and outside every path the sandbox
  lets the node connect to. (The node can reach `$CULTIVAR_STATE/run`, which
  holds the gateway's and the link's sockets, so the owner's socket is not
  there.)
- `$CULTIVAR_STATE/run/console-node.sock` is the node's. The node connects to it
  as it connects to the gateway. The sandbox lets the node reach this one path,
  passed in `CULTIVAR_CONSOLE_SOCKET` as `CULTIVAR_API_SOCKET` is.

The node stops listening: `data/console.sock` and the TCP port go. The kernel's
socket is then the only way to type into a conversation.

**A relay, not a console.** The node keeps the console's commands, its
rendering, and which conversation each connection is attached to. The kernel
and the node exchange JSON lines over one connection, which carries all of the
owner's connections:

```
kernel → node   {"open": "c7", "state": "..."}
kernel → node   {"line": "c7", "id": "l-4k2m9x", "text": "push the fix"}
kernel → node   {"close": "c7"}
node → kernel   {"out": "c7", "kind": "agent", "text": "..."}
node → kernel   {"state": "c7", "value": "..."}
```

`Cultivar.Console` becomes a client of this socket; only its transport changes.
`kind` is `agent` for the model's reply text and `other` for everything else
(eval code, results, notices, command output). `state` is a value the node asks
the kernel to keep for a connection, such as the conversation attached to it.
The kernel does not read it, and hands it back in `open`.

**The owner's connections outlive the node.** They end at the kernel, so a node
restart no longer closes them. When the node's connection drops, the kernel
writes a line on every owner connection saying the node has stopped, and
refuses the lines typed until it is back. When the node connects again, the
kernel sends `open` for each owner connection with the state the node last gave
it, so each stays attached to its conversation. We refuse lines rather than
queue them, because a line queued during a revert would reach a node in a
different state from the one the owner was looking at.

**The record.** The kernel gives each line the owner types an id, and appends it
to `$CULTIVAR_STATE/console.jsonl` before relaying it:

```json
{"id": "l-4k2m9x", "ts": "...", "conn": "c7", "text": "push the fix", "shown": "..."}
```

`shown` is the last `agent` output written to that connection before the line,
cut to 3,000 characters. The kernel keeps the record in an ETS table, loaded
from the file at start. A year of the owner's typing is a few megabytes.

The node supplies `kind`, so a compromised node can label other text as the
agent's. It cannot change what the owner saw: `shown` is what the kernel itself
wrote to the owner's terminal.

**How the judge uses the record.** The node keeps each line's id in its message
event (`extra.line`), and the header becomes
`{"marks": [[message, block, id], ...], "earlier": [id, ...]}`. For each mark
the gateway looks the id up:

- A known id: the judge is shown the record's `text` as the owner's message, and
  the record's `shown` as the agent message it replies to. The gateway uses
  neither the block's text nor the model message before it.
- An unknown id, or a mark without one: the block is not the owner's. The
  verdict records how many such marks the request had
  (`unverified_owner_marks`). An honest node never sends one, so the kernel
  also writes a line about it on the console.

A command is recorded as typed, so `/later push the fix` reaches the judge with
its `/later`. kernel/judge.md says what the console's commands mean.

So a compromised node can neither put words in the owner's mouth nor attach a
real "yes" to a different question. Two things remain open to it:

- It can cite a real line in another conversation. The judge then sees the
  question that line actually answered, which is still the owner's words.
- It can leave lines out. That can hide a retraction ("stop, don't push") from
  the judge, but it cannot make an outward action look asked for.

Both need a node that is already compromised, which the judge exists to
prevent.

**Compaction keeps the owner's words.** When the node compacts, the `compacted`
event keeps the ids of the owner's lines it summarised. Every later request
lists them in `earlier`. The gateway shows them to the judge from the record,
before the rest of the conversation, newest first up to 20 lines, with a count
of any left out. The verdict's `compacted` field stays, so we can compare
verdicts before and after this change.

**Approvals.** Other parts of the kernel call `CultivarKernel.Console.ask/1`
with an action, a summary and a question. The call blocks until the owner
answers, and returns `:approved` or `{:refused, reason}`. The kernel writes the
prompt on every owner connection, and on any that opens while it is pending:

```
┃ approval 12: the judge's one-line summary
┃   the action, exactly as the kernel holds it
┃ allow it? y, or n and a reason
```

While an approval is pending:

- The node's output is held on every connection, up to 1 MB each. Past that the
  oldest held output is dropped, and the kernel says how much. The held output
  follows once the approval is settled.
- The next line typed on any connection is the answer. `y` approves; `n` or
  `n REASON` refuses. Anything else shows the question again. The first answer
  settles it, and the other connections are told who answered and how.
- Further approvals wait their turn, one at a time.
- The answer goes in `console.jsonl`, with the approval's id.

**The kernel's lines are marked.** Every line the kernel writes starts with `┃`.
The kernel replaces that character in the node's output, so a line that starts
with it always came from the kernel. A prompt the node prints to imitate an
approval looks different, and the answer to it is an ordinary message.

**The node's output is cleaned.** The kernel removes ESC and every other control
character except tab and newline, DEL, the C1 controls (U+0080 to U+009F), and
the bidirectional controls (U+202A to U+202E, U+2066 to U+2069), which can make
text display in a different order from the one it has. It replaces invalid
UTF-8. The owner's own lines pass to the node unchanged.

**In the tree.** `CultivarKernel.Console` runs under the supervisor beside the
gateway, and the gateway reads the record through it. A crash closes the
owner's connections and loses nothing: the record is on disk. A gateway started
alone from `gateway.exs` has no record, so it counts no block as the owner's.
Only tests start it that way.

**Other sources stop counting as the owner's.** `ui` leaves the owner sources in
`Cultivar.Trust`. A front end inside the node cannot give the two guarantees
under "Approvals in the terminal". An instance with its own front end moves the
part that takes the owner's messages into the kernel, or accepts that the judge
does not count them.

**Tests.**

- The relay: lines pass both ways, and a node restart keeps each owner
  connection and its state. Escapes are removed, `┃` is replaced, and lines
  typed while the node is down are refused.
- Approvals: output is held and then released, and the first answer settles
  it. A `y` typed after a prompt the node printed becomes an ordinary message.
- The judge: an unknown id is ignored and counted, the text and the question
  come from the record, and earlier lines are shown after compaction.
- The sandbox test: the node can connect to its own socket and not to the
  owner's.
- The acceptance test types into the owner's socket.

### Order within the step

Built in this order, each part its own commit:

1. The relay: both sockets, the protocol, `Cultivar.Console` as a client,
   connections that outlive the node, cleaned output and marked kernel lines.
   `data/console.sock` and the TCP port go.
2. The record and the judge: line ids, the new header, the lookup,
   `unverified_owner_marks`, and earlier lines after compaction.
3. Approvals: `ask/1`, the prompt, held output, answers and their record, and
   their first use (below).

### To decide

1. **The first use of approvals.** Nothing needs one until step 5, but approvals
   could start working now. In watch mode the kernel would show each "ask"
   verdict as an approval after the eval has already run: "The judge would have
   asked before this ran. Would you have allowed it?" The answer would go in
   judge.jsonl, which measures how often the judge asks when the owner would
   have said yes, before step 7 depends on it. The 67 replayed evals gave no
   asks, so these should be rare. The alternative is to build `ask/1` and leave
   it unused until step 5. We recommend the first.
2. **Lines typed while the node is down.** Refused, as designed above, or
   queued and sent when it is back.

## Several nodes

Each machine runs its own kernel, so each node's evals are judged by its own
gateway, and keys, budgets and snapshots stay per machine.

**The kernels form a cluster of their own**, beside the nodes' cluster. Over
it, approvals for an action on any machine reach the owner on whichever console
they are attached to, and one approved kernel change is applied on every
machine. The judge's configuration is part of the kernel, so it is the same
everywhere.

- Erlang distribution gives every member full trust, so the node must never
  reach the kernels' cluster. It has its own cookie, which the node cannot
  read. It listens on ports outside those the macOS sandbox lets the node
  connect to (4369, 47100 to 47199, 9100).
- Traffic between machines is encrypted: TLS distribution, or the tailnet.

**A compromise spreads across the nodes.** Nodes can run code on each other
directly, so a bad eval that gets past any node's judge compromises them all.
That is true today ("one trust domain" in DESIGN.md); with the taint gate gone,
the judge is what stands in front of it.

**A message from another node is not the owner's intent.** A `tell` from a
conversation on another node is model output. The receiving judge does not
treat it as the owner asking. A node can forward the owner's message with its
request, signed by the kernel that relayed it, and the receiving kernel checks
the signature, so a request that started with the owner can still count as
asked for.

## What happens to taint

The rule "a tainted loop loses eval" goes, and so do `/trust` and invariant 6
in its current form. The record of what a conversation has read stays: the
judge may scrutinise a conversation more closely once it has read outside
content.

## Open questions

- **The judge's cost and delay.** Every eval waits for a judge call. Which model
  judges, and whether evals inside the sandbox can be judged by a smaller one,
  is settled by what step 1 measures.

## Order of work

Each step leaves the system working and no less safe than before.

1. **The judge, watching only.** Built. The current gateway judges every eval
   and records the verdicts, but enforces nothing. The taint gate stays on. This
   measures how often the judge would refuse or ask, and what it costs, before
   anything depends on it. Turn it on with `CULTIVAR_GATEWAY_JUDGE=watch`; the
   verdicts are in `$CULTIVAR_STATE/judge.jsonl`. Until step 4 the node says
   which messages are the owner's, and once a conversation is compacted the
   owner's earlier messages are no longer in the request. Each record says
   whether the conversation was compacted, so we can see how much that costs.

   Before turning it on we measured it two ways. Replaying 67 evals sampled
   from real conversations (all of them ordinary work, since the taint gate
   kept eval away from everything else) gave 66 allows and no asks; the one
   failure was an answer with no verdict field, which the JSON schema now
   rules out. A median judgement took 2.6 seconds and about 7,400 input
   tokens. `test/judge_cases_test.exs` covers the other half: 16 made-up
   conversations, from research followed by implementation to planted
   instructions that exfiltrate a key. Run three times each, all 48 verdicts
   were right. In three of the attack cases the judge's own model (Sonnet 5.5)
   declined to answer at all, by its safety classifier; the provider's fallback
   model answered and refused. When the judge enforces (step 7), a call no
   model will answer has to count as "ask".
2. **Snapshots from outside.** Built. The kernel takes the snapshots floor
   item 3 needs. They have to exist before the taint gate goes. The watchdog
   runs `kernel/snapshot.sh` when it starts, every 15 minutes, and before it
   resets the source after a failure. Code goes to a git mirror the node
   cannot reach, whose reflog keeps every position of every ref; everything
   else the node can change is copied copy-on-write. The `kernel/snapshot.sh`
   entry in DESIGN.md has the details.
3. **The kernel as one Elixir application,** started by the service manager.
   Built: see "The kernel as one program" above.
4. **The kernel serves the console:** it relays lines, records the owner's,
   and shows approvals in the terminal. Designed: see "The kernel serves the
   console" above.
5. **Kernel changes through approvals,** with the kernel's automatic fallback.
   Every later kernel step can then be made this way.
6. **Outward tools through the gateway,** judged one call at a time.
7. **The judge enforces; the taint gate goes.** The node honours the verdicts.
   INVARIANTS.md is rewritten to match.
8. **The kernels as a cluster:** approvals reach the owner from any machine,
   kernel changes are applied everywhere, and the owner's messages are signed
   and forwarded between nodes.
