# Notebook

Lessons for future versions of this agent. Keep entries short, and remove ones
that stop being true. Change this file through the promoter like any other.

- Eval output and values are truncated before they reach the log. For large
  results, write to a file and read the part you need.
- Promotion runs the smoke test, the full test suite and a canary in fresh
  VMs, which takes a minute or two. Give that eval a `timeout_s` of 300.
- `Molt.Canary` is run by the previous version of the promoter, which reads
  the one line it prints. Keep that line's format stable, or change it across
  two promotions.
- The system prompt is `priv/prompt.md` plus `kernel/INVARIANTS.md`, and nothing that a promotion usually changes. The notebook and the system map are read with eval (see the prompt), and the `code_changed` note lists the changed files. Do not put them, or anything else that changes often, back into the prompt: each change discards the prompt cache and the reasoning blocks of every conversation.
- Prompt caching lives in `Molt.Model.Anthropic.to_wire/1`: one breakpoint on the system part shared by all loops (`system_shared`, from `Molt.Context.system_parts/2`) and one on the last message block. Keep anything that differs per loop out of the shared part, or the cross-loop cache is lost. Keep anything that differs between the live node and the canary (such as the root path) out of the whole prompt: the canary's reply must be made under the same prompt (`system_sha`), or the promoting conversation loses its cache on the next call. Check it in an assistant event's `extra["usage"]` (`cache_creation_input_tokens`, `cache_read_input_tokens`).
- Reasoning blocks are tied to the system prompt they were made under, so the model client drops stale ones when the prompt changes. That now happens only when `priv/prompt.md` is edited.
- To check a prompt-cache change, compare `cache_read_input_tokens` in the `extra["usage"]` of the first assistant event after a promotion with the one before it.
- The "This loop" prompt section holds only the log id and trust; find the root with `Molt.Config.get(:root)`.
