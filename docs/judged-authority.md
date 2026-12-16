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
4. **The kernel serves the console:** it relays lines, records the owner's,
   and shows approvals in the terminal.
5. **Kernel changes through approvals,** with the kernel's automatic fallback.
   Every later kernel step can then be made this way.
6. **Outward tools through the gateway,** judged one call at a time.
7. **The judge enforces; the taint gate goes.** The node honours the verdicts.
   INVARIANTS.md is rewritten to match.
8. **The kernels as a cluster:** approvals reach the owner from any machine,
   kernel changes are applied everywhere, and the owner's messages are signed
   and forwarded between nodes.
