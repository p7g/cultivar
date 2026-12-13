# molt

An agent harness that can modify its own source while it runs, built on Elixir
and the BEAM. See [DESIGN.md](DESIGN.md) for the reasoning.

This is the embryo: the smallest version that can change itself and recover
when a change is bad. It has one tool (eval), one interface (a plain-text
console), no dependencies, and a watchdog outside the node.

## Requirements

Elixir 1.18 or later, Erlang/OTP 25 or later, git, and a POSIX shell.

## Run it

```sh
export ANTHROPIC_API_KEY=...     # or MOLT_BACKEND=fake to try it with no model
kernel/watchdog.sh
```

The watchdog starts the node and keeps it alive. In another terminal:

```sh
nc 127.0.0.1 4040
```

Type a message. `/cancel` stops the current turn. With `MOLT_BACKEND=fake` the
"model" is a script: `eval: 1 + 1` runs code, anything else is echoed.

State lives in `data/` (logs, worktrees, heartbeat, `node.log`,
`watchdog.log`). Delete it to start over.

## Settings

| Variable | Default | Meaning |
| --- | --- | --- |
| `MOLT_BACKEND` | `anthropic` | `anthropic` or `fake` |
| `MOLT_MODEL_ID` | `claude-sonnet-5-5` | model to call |
| `ANTHROPIC_API_KEY` | unset | sent as `x-api-key` when set |
| `MOLT_API_BASE` | `https://api.anthropic.com` | where to send model calls |
| `MOLT_CONSOLE_PORT` | `4040` | console port on localhost; `0` turns it off |
| `MOLT_DATA` | `<root>/data` | data directory |
| `MOLT_MAX_CALLS_PER_HOUR` | `200` | model-call budget |
| `MOLT_MAX_STEPS_PER_TURN` | `50` | model calls allowed in one turn |
| `MOLT_EVAL_TIMEOUT_MS` | `300000` | default time limit for an eval |
| `MOLT_EVAL_MAX_HEAP_MB` | `512` | memory limit for an eval |

## Tests

```sh
mix test                      # unit tests, about two seconds
mix test --only acceptance    # a live node under the watchdog, about two minutes
```

The acceptance test copies the project to a scratch directory, starts a real
node there under the real watchdog, and has it ship changes to itself, refuse
bad ones, and get recovered after a freeze and after a bad commit.

## Layout

```
kernel/     frozen: watchdog, smoke test, invariants. The agent cannot change these.
lib/molt/   the body: everything the agent can rewrite.
priv/       the system prompt.
NOTEBOOK.md the agent's own notes, loaded into every prompt.
test/       unit and acceptance tests.
```

## Status

Tested against a scripted model and against a local stand-in for the Anthropic
API. It has not yet been run against the real API. Secrets still live in the
node's environment; moving them out is the next step in DESIGN.md.
