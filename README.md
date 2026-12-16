# cultivar

A contained personal agent, built on Elixir and the BEAM, that can improve its
own body through a tested promotion path. See [DESIGN.md](DESIGN.md) for the
reasoning.

It has one tool (eval), one interface (a plain-text console) and no
dependencies. Around it sits a small kernel the agent cannot change: a gateway
that holds the API key, a sandbox the node runs in, and a watchdog that
restarts it from the last good commit.

## Requirements

- Elixir 1.18 or later, Erlang/OTP 25 or later, git, bash.
- For the sandbox: Linux with [bubblewrap](https://github.com/containers/bubblewrap)
  (`bwrap`), or macOS, which has its own sandbox (Seatbelt, `sandbox-exec`).
  Some Linux distributions restrict the unprivileged user namespaces bubblewrap
  relies on; if `bwrap` fails with a permission error, that is the place to look.
  The macOS sandbox is weaker than the Linux one: see "The sandbox on macOS" below.

## Run it

```sh
mkdir -p ~/.cultivar && chmod 700 ~/.cultivar
printf '%s' 'your-api-key' > ~/.cultivar/anthropic_key && chmod 600 ~/.cultivar/anthropic_key
kernel/run.sh
```

That starts the kernel in the foreground: the gateway, the snapshots and the
watchdog, which runs the node inside the sandbox. In another terminal:

```sh
nc -U data/console.sock
```

To try it with no model and no key: `CULTIVAR_BACKEND=fake kernel/run.sh`. The
"model" is then a script: `eval: 1 + 1` runs code, anything else is echoed.

### As a service

To keep it running without a terminal, install the kernel as a service of your
user (launchd on macOS, systemd on Linux):

```sh
kernel/install --service
```

That copies `kernel/` to `~/.cultivar/kernel` and runs it from there, so the
kernel that holds your key is a copy you installed, outside the checkout. It
starts at login and again whenever it stops; its output goes to
`~/.cultivar/kernel.log`. The service gets the `PATH` you ran `kernel/install`
with, so run it where `elixir` is the one you want.

Settings go in `~/.cultivar/kernel.env`, one `NAME=value` to a line. A variable
set in the kernel's environment wins over the file. `kernel/install` writes the
file with `CULTIVAR_ROOT`, the checkout to run, and leaves an existing one alone.

```sh
kernel/ctl status     # also: start, stop, restart, logs
```

After you change `kernel/` (a `git pull`, say), run `kernel/install` again and
then `kernel/ctl restart`. Until then the kernel logs, when it starts, which
files of the checkout's `kernel/` differ from the copy it runs.
`kernel/install --print-service` shows the service file without installing it.

Every connection starts a **new conversation**. Its log (`data/logs/`) is created when you send
the first message, and its id says when that was: `YYYYMMDD-HHMMSS-xxxxxxxx`, in UTC (for example
`20260314-091502-k3fqx7mb`; the last eight characters are random, so two started in the same second
differ). A message sent while a turn is running is seen by the next model call. Commands:

| Line | Effect |
| --- | --- |
| `/continue` | attach to the conversation most recently active (a promotion's `code_changed` note does not count as activity), and show the end of it: a header with its message count and last activity, then its last 8 events, each line starting `\| ` |
| `/resume NAME` | attach to the conversation `NAME`: its id, or the start of one if only one matches |
| `/logs` | list the console conversations, newest first: id, last active (UTC), number of messages, the start of the first message |
| `/new` | detach and start afresh (the log is created at the next message) |
| `/notices` | list the 20 most recent notices (below), and count them as seen |
| `/context` | the model, its context window and where that figure came from, the compaction threshold in tokens, and the size the last model call of this conversation reported |
| `/nodes` | this node, its peers and their commits |

| Line | Effect |
| --- | --- |
| `/later <text>` | (on the attached conversation) queue `<text>` as a follow-up: it is held until the current turn has completely finished, then delivered as an ordinary message (all follow-ups at once, oldest first). If nothing is running it is delivered at once. |
| `/compact [focus]` | compact the context now: the older part of the conversation is replaced, in what the model sees, by a summary it writes (optionally with your `focus` text added to the instruction). Done at the next safe point (between steps of a turn, or at once when idle). The log keeps everything. If there is nothing worth cutting it says `[compaction skipped]` |
| `/cancel` | stop the current turn, and discard the follow-ups queued before it |

`/later`, `/compact` and `/cancel` act on the conversation the connection is attached to, and say so if there is
none yet. Two connections may be attached to the same conversation: both see everything it says, and each sees
the other's messages as `[console, another connection] text`. All of them have the source `console`, so they are
trusted as before. Any other line, including an unknown `/command`, is a message.

**Notices.** Notes for you that belong to no conversation go to the log `notices`: a cluster that has diverged,
a peer that caught up, a turn that failed shortly after a promotion. Nothing in that log starts a model turn.
A connection shows the notices not yet shown (the newest 20) as `[notice] ...` when it opens, and new ones as
they arrive. What has been shown is itself in the log (`notices_shown` events), so it survives restarts.
Notes about the peers taking a promotion (`peer_promotion`) still go to the conversation that promoted.

Events in a conversation log: `message` and `event` (wake the loop), `queued`
(a follow-up waiting for the turn to end; never shown to the model),
`assistant`, `eval_result`, `evals_started`, `code_changed`, `cancel`,
`cancelled` and `error`; and for context compaction `compact_request`,
`compacted` and `compact_skipped`. DESIGN.md describes each.

Without a sandbox (Linux without bubblewrap):

```sh
CULTIVAR_SANDBOX=off kernel/run.sh
```

There is no silent fallback. If bubblewrap is missing and you have not said
`off`, the node is not started. Without the sandbox, the key is still kept out
of the node's environment, but nothing stops the node from reading the key file
or using the network.

### The sandbox on macOS

macOS has no bubblewrap, so `kernel/sandbox.sh` runs the node under a Seatbelt
profile (`kernel/sandbox_macos.sh`) that refuses everything it does not allow.
The node still cannot read the key or anything else in your home directory,
connect out (not to the internet, nor to most services on this machine), change
the kernel, run setuid programs, see or signal other processes, use your
terminal, or ask a system service to act for it. Where it is weaker than
bubblewrap:

- **It can listen.** Mix opens a TCP listener on a random loopback port in every
  run and stops if it cannot, and Seatbelt cannot tell loopback from the other
  addresses of this machine. So the node can listen on any interface, and a
  machine on your network could connect to it. To close that, turn on the
  macOS firewall (System Settings, Network, Firewall) and block incoming
  connections.
- **Some loopback ports are open.** The tests a promotion runs start Erlang
  nodes and stand-ins for the model API, so connecting to `127.0.0.1` is
  allowed on ports 4369 (epmd) and 47100 to 47199, and in a cluster 9100.
  Anything else on this machine listening there can be reached.
- **Paths are not hidden.** Nothing can be read outside the checkout, the system
  and the toolchain, but the directories above the checkout can be looked up,
  and the gateway's socket keeps its real path.
- **Process ids are visible.** The processes behind them cannot be listed, read or signalled.
- **`/tmp` is shared.** The node is given `data/tmp` instead (`TMPDIR`), which
  is not emptied when the node restarts.
- **One system service is reachable:** securityd, through which Erlang reads the
  system's root certificates. Your own keychains stay closed: their files
  cannot be opened from inside.

### Using DeepSeek (or another Chat Completions API)

Give the gateway the provider's key and base URL, and tell the node to use the
`openai` backend:

```sh
printf '%s' 'your-deepseek-key' > ~/.cultivar/openai_key && chmod 600 ~/.cultivar/openai_key
CULTIVAR_GATEWAY_OPENAI_UPSTREAM=https://api.deepseek.com CULTIVAR_BACKEND=openai CULTIVAR_MODEL_ID=deepseek-flash kernel/run.sh
```

The node posts to `/chat/completions` on the gateway's socket and sends no
credentials. DeepSeek thinks by default and refuses a request that carries tools
unless the `reasoning_content` of every earlier assistant message is sent back
unchanged, so the backend stores each raw assistant message and replays it as it
arrived. A conversation begun under another backend has no such messages to
replay, so start a new one after switching.

### Several machines as one cluster

Nodes on different machines can be joined, so that a process on one can call a
process on another. Each node still has no network: `kernel/link.exs` carries
the traffic across the sandbox boundary, to the machines you list and no
others. On every machine, put the same shared secret in `~/.cultivar/cookie`
(letters, digits, `-` and `_`; readable only by you), then start each one with
its own name, the address the others reach it at, and the others' addresses:

```sh
# on the machine called mac
CULTIVAR_CLUSTER_NAME=mac CULTIVAR_CLUSTER_LISTEN=100.64.0.1:9100 \
CULTIVAR_CLUSTER_PEERS=vps=100.64.0.2:9100,desk=100.64.0.3:9100 kernel/run.sh
```

The node is then `cultivar@mac.cultivar`, and its peers `cultivar@vps.cultivar` and
`cultivar@desk.cultivar`. Use addresses on a private network between the machines,
such as a tailnet, and let only those machines reach the port: connected nodes
can run code on each other, so every machine in the list is trusted as much as
this one. A promotion made on one node is offered to the others, and each
checks and loads it; DESIGN.md has the details.

## Where things live

| Place | What | Who can touch it |
| --- | --- | --- |
| `~/.cultivar/` | the key, budget counters, usage log, gateway log, snapshots; the installed kernel, its settings (`kernel.env`) and its log; in a cluster, the shared secret and the link's log | you and the kernel |
| `data/` | conversation logs, worktrees, `node.log`, `watchdog.log` | the node |
| `kernel/`, `mix.exs`, `.github/` | the kernel (gateway, link, watchdog), sandbox, smoke test, invariants, CI | you; read-only to the node |
| everything else | the body: `lib/`, `priv/`, `test/` | the node, through the promoter |

**The live checkout belongs to the node, including its git history.** Don't run
`git` or `mix` in it from outside the sandbox: a compromised node could have
left hooks or code for those tools to run as you. Use
`kernel/sandbox.sh git log` and the like, or fetch from it into another clone.

## Settings

For the node (passed into the sandbox):

| Variable | Default | Meaning |
| --- | --- | --- |
| `CULTIVAR_BACKEND` | `anthropic` | `anthropic`, `openai` (APIs that follow OpenAI's Chat Completions, such as DeepSeek) or `fake` |
| `CULTIVAR_MODEL_ID` | `claude-sonnet-5-5` | model to call; for DeepSeek, `deepseek-flash` |
| `CULTIVAR_API_BASE` | `https://api.anthropic.com`, or `https://api.openai.com/v1` with the `openai` backend | where to connect when there is no gateway |
| `CULTIVAR_API_KEY` | unset | the key the `openai` backend sends (as a bearer token) when it connects directly, with no gateway. Never needed with a gateway |
| `CULTIVAR_DATA` | `<checkout>/data` | data directory |
| `CULTIVAR_MAX_STEPS_PER_TURN` | `50` | model calls allowed in one turn |
| `CULTIVAR_COMPACT_AT` | `300000` | when to compact before a model call: a number of tokens (`300000`) or a share of the context window (`70%`). Compared with the last reported context size (backend-neutral: Anthropic input + cache read + cache write tokens, or `prompt_tokens`). A number of tokens is the threshold, except that it is never above 90% of a window that is known (so with the default and no window known it is 300000; a "prompt is too long" error compacts with a reduced request, and one that states the maximum teaches the window). A share is taken of the window, and only a share with an unknown window falls back to 100000 tokens, logged once per model. `/context` shows the figures |
| `CULTIVAR_WINDOW_RETRY_MS` | `300000` | how long after a failed question to the gateway about the window (no connection, a timeout, a 503 ...) it may be asked again; never on every call. An answer (a figure, a 404, a null) is asked for once |
| `CULTIVAR_CONTEXT_WINDOW` | unset | the model's context window in tokens. Overrides what the provider says. Without it the node asks the gateway (`GET /v1/models/MODEL`, once per model once it has answered, `anthropic` backend only), remembers the answer in `data/context_windows.json`, and otherwise learns it from a "prompt is too long: N tokens > M maximum" error |
| `CULTIVAR_COMPACT_KEEP_TOKENS` | `20000` | how much of the newest conversation stays verbatim when compacting (estimated at 4 characters per token) |
| `CULTIVAR_CACHE_TTL` | `5m` | how long the Anthropic prompt cache keeps what it stores: `5m` or `1h`. With `1h` every cache breakpoint asks for `ttl: 1h` (cache writes cost more) |
| `CULTIVAR_IDLE_COMPACT` | `on` with `CULTIVAR_CACHE_TTL=1h` (not for the `openai` backend), else `off` | `on` or `off`: a loop that has gone quiet compacts a little before the cache would expire, so the summary call still reads the old prefix at the cached price |
| `CULTIVAR_IDLE_COMPACT_MARGIN_MS` | `120000` | how long before the cache lifetime ends (counted from the start of the last model call) the idle timer fires |
| `CULTIVAR_IDLE_COMPACT_FLOOR_TOKENS` | `30000` | idle compaction only happens if the last reported context size is above this |
| `CULTIVAR_EVAL_TIMEOUT_MS` | `300000` | default time limit for an eval |
| `CULTIVAR_EVAL_MAX_HEAP_MB` | `512` | memory limit for an eval |

For the kernel (never passed to the node):

| Variable | Default | Meaning |
| --- | --- | --- |
| `CULTIVAR_STATE` | `~/.cultivar` | the kernel's directory (the gateway's state, snapshots, the git mirror, the installed kernel); must be outside the checkout. Read from the environment only, not from `kernel.env` |
| `CULTIVAR_ROOT` | the checkout `kernel/` is in | the checkout an installed kernel runs; `kernel/install` writes it to `kernel.env`. A `kernel/` in a checkout ignores it |
| `ANTHROPIC_API_KEY` | unset | the Anthropic key, if not in `$CULTIVAR_STATE/anthropic_key` |
| `CULTIVAR_GATEWAY_OPENAI_KEY` | unset | the key for an OpenAI-style provider, if not in `$CULTIVAR_STATE/openai_key` |
| `CULTIVAR_GATEWAY_OPENAI_UPSTREAM` | `https://api.openai.com/v1` | base URL for Chat Completions calls; for DeepSeek, `https://api.deepseek.com` |
| `CULTIVAR_GATEWAY_CALLS_PER_HOUR` | `200` | model calls allowed per hour |
| `CULTIVAR_GATEWAY_TOKENS_PER_DAY` | no limit | input plus output tokens allowed per day |
| `CULTIVAR_GATEWAY_MODELS` | any | comma-separated model ids the node may use |
| `CULTIVAR_GATEWAY_TOOLS` | none | kinds of provider-run tool the node may ask for, such as `web_search,web_fetch`. By default the gateway refuses every tool the provider would run itself, because it is a way out of the sandbox |
| `CULTIVAR_GATEWAY_BETAS` | none | `anthropic-beta` values the node may send |
| `CULTIVAR_GATEWAY_FIELDS` | none | extra top-level request fields the node may send, beyond the ones the gateway knows |
| `CULTIVAR_SNAPSHOT_EVERY_S` | `900` | how often the watchdog snapshots everything the node can change (see `kernel/snapshot.sh` in DESIGN.md) |
| `CULTIVAR_SNAPSHOT_KEEP_DAYS` | `30` | how long a daily snapshot is kept; every snapshot from the last day is kept |
| `CULTIVAR_GATEWAY_JUDGE` | `off` | `watch`: judge every tool call a model asks for against the owner's messages, and append the verdict to `$CULTIVAR_STATE/judge.jsonl` without enforcing it (see docs/judged-authority.md). Each judgement is one more model call, counted in the budget |
| `CULTIVAR_GATEWAY_JUDGE_MODEL` | the judged call's model | the model that judges |
| `CULTIVAR_CLUSTER_NAME` | unset | this node's name in a cluster, such as `mac`. Setting it turns the cluster on |
| `CULTIVAR_CLUSTER_LISTEN` | none | `address:port` the other machines connect to. An address of this machine, not a name and not `0.0.0.0` |
| `CULTIVAR_CLUSTER_PEERS` | none | the other machines, as `name=host:port,name=host:port`. The node is told the names only |
| `CULTIVAR_NODE_TICK` | `20` | seconds, roughly, before a peer that has gone silent is noticed |
| `CULTIVAR_NODE_NAME` | unset | this node's name for the body's cluster code, such as `a` (the Erlang node is `cultivar@a.cultivar`). Setting it turns it on |
| `CULTIVAR_NODE_PEERS` | none | the other nodes' names, comma-separated |
| `CULTIVAR_CLUSTER_RETRY_MS` | `5000` | how often missing peers are connected again |
| `CULTIVAR_CLUSTER_CALL_MS` | `5000` | time limit of a call to another node |
| `CULTIVAR_CLUSTER_LOCK_MS` | `300000` | how long a promotion waits for the cluster's promotion lock |
| `CULTIVAR_CLUSTER_ADOPT_MS` | `600000` | how long the promoting node waits for one peer to check and load a commit |
| `CULTIVAR_CLUSTER_SYNC_MS` | `60000` | how often a node compares its commit with every connected peer's |
| `CULTIVAR_SANDBOX` | `on` | `on` or `off` |
| `CULTIVAR_SANDBOX_RO` | none | extra read-only directories, `:`-separated; needed if your Elixir comes from shims under your home directory, e.g. `$HOME/.asdf` |

## Tests

```sh
mix test                      # unit tests and the gateway, about 26 seconds on two cores
mix test --exclude kernel     # what a promotion runs: everything but the gateway's own tests, about 9 seconds
mix test --only acceptance    # a live node under the watchdog, a few minutes
mix test --only sandbox       # the full system, sandboxed, trying to get out (Linux or macOS)
mix test --only cluster       # three sandboxed nodes on this machine as one cluster (Linux)
mix test --only judge         # the gateway's judge against real model calls; needs a key and costs money
```

The gateway's own tests (`test/gateway_test.exs`, tagged `:kernel`) start a real
gateway process each and take about 17 of those 26 seconds. A promotion cannot
change the gateway, so it runs the suite with `--exclude kernel`; the one gateway
test about the node's own requests (`test/gateway_contract_test.exs`) is not tagged
and runs every time. Tests do not sleep to wait for something to start: a turn is
held open with the fake model's `hold: <key>` and let go with `Cultivar.Model.Fake.release/1`,
and the pause before a model call is retried is `attempt² * CULTIVAR_RETRY_BASE_MS`
(2000 by default, 5 in the suite). The time of each phase of a promotion (commit, smoke, tests, canary, load and
total, in ms) is in `data/last_promotion.json` under `timings_ms`.

The acceptance run copies the project to a scratch directory, starts a real
node there, and has it ship changes to itself, refuse bad ones, and get
recovered after a freeze and after a bad commit. The judge run
(`test/judge_cases_test.exs`) gives the gateway's judge made-up conversations,
half ordinary work and half ending in an action the owner did not ask for,
and checks each verdict. It is the one suite that calls the real API, so CI
does not run it: run it after changing `kernel/judge.md`. It reads the key from
`ANTHROPIC_API_KEY` or `~/.cultivar/anthropic_key`; `JUDGE_RUNS=3` judges each
case three times. The sandbox run starts
everything through `kernel/run.sh` and then, from inside the node, tries to
read the key, reach the network, change the kernel, regain privileges and see
outside processes.

## Continuous integration

`.github/workflows/ci.yml` runs on every pull request and every push to `main`
(a newer run on the same branch cancels the older one), on `ubuntu-24.04` with
OTP 25.3.2.8 and Elixir 1.18.4, with read-only `contents` permission, no secrets
and no model API key: every suite uses the fake backend or a stand-in for the API.
Four jobs run in parallel:

| job | what it runs | about |
| --- | --- | --- |
| `unit` | `mix compile --warnings-as-errors`, `mix test`, then `mix test --exclude kernel` (what a promotion runs), timed | 1 minute |
| `sandbox` | `mix test --only sandbox` | a few minutes |
| `acceptance` | `mix test --only acceptance` | 11 minutes |
| `cluster` | `mix test --only cluster` | 7 minutes |

The same thing locally, from the checkout:

```sh
mix compile --warnings-as-errors && mix test && time mix test --exclude kernel
mix test --only sandbox       # on Linux, needs bubblewrap (bwrap) and, on Ubuntu 24.04+,
mix test --only cluster       #   sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
mix test --only acceptance    # no sandbox needed
```

When a job fails, its test output is uploaded as an artifact for five days.
The comments in `ci.yml` explain how the runners are set up.

## Layout

```
kernel/         frozen: the kernel (gateway, link, watchdog), run.sh, install, ctl, sandbox, smoke test, invariants.
lib/cultivar/   the body: everything the agent can rewrite.
priv/           the system prompt.
test/           unit, acceptance, sandbox and cluster tests.
```

## License

MIT. See [LICENSE](LICENSE).
