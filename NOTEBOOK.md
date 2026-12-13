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
- Prompt caching lives in `Molt.Model.Anthropic.to_wire/1`: one breakpoint on the system part shared by all loops (`system_shared`, from `Molt.Context.system_parts/2`) and one on the last message block. Keep anything that differs per loop out of the shared part, or the cross-loop cache is lost. Check it in an assistant event's `extra["usage"]` (`cache_creation_input_tokens`, `cache_read_input_tokens`).
- Reasoning blocks are tied to the system prompt they were made under, so the model client drops stale ones after a promotion changes the prompt.
