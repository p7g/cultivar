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
- `Molt.Model.OpenAI` is the Chat Completions backend (`MOLT_BACKEND=openai`, DeepSeek model id `deepseek-flash`). Its one rule: the raw assistant message of each reply is kept in `extra["message"]` and sent back unchanged, because DeepSeek answers 400 ("The reasoning_content in the thinking mode must be passed back to the API") if any earlier assistant message loses its `reasoning_content` when tools are in the request. Never rebuild, trim or reorder keys of those messages. A conversation that was begun under the Anthropic backend has no raw messages, so switching backends mid-conversation can trigger that 400; start a new log.
- To try the OpenAI backend for real without changing the node's settings, call it directly: `Molt.Model.OpenAI.complete(view, model_id: "deepseek-flash")`. The gateway counts every call, tests included.
- Tests run in a VM that inherits the host's `MOLT_*` variables, such as `MOLT_API_SOCKET`. `test_helper.exs` sets `:api_socket` to nil so no test reaches the real gateway, and `T.with_env/3` now restores the previous value instead of deleting it (deleting let the environment variable show through, and later tests made real calls).
- The promoter's test VM inherits the host's `MOLT_MODEL_ID`, so no test may assume a particular configured model id (a `refute Molt.Config.get(:model_id) == "deepseek-flash"` failed the whole suite on a node that uses that id). `Molt.Model.OpenAI.post/3` retries 429, 500, 502 and 503, up to four attempts with pauses of 2s, 8s and 18s, so a test that lives through a retry takes at least 2s.
