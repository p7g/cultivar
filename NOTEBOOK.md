# Notebook

Lessons for future versions of this agent. Keep entries short, and remove ones
that stop being true. Change this file through the promoter like any other.

- Eval output and values are truncated before they reach the log. For large
  results, write to a file and read the part you need.
- Promotion runs the smoke test and the full test suite in fresh VMs, which
  takes the better part of a minute. Give that eval a `timeout_s` of 300.
- Promote once per eval. The node keeps only one previous version of a module,
  so a second promotion that replaces a module your turn is still running in
  (`Molt.Loop`, `Molt.Eval`, `Molt.Promoter`) kills the turn. It resumes from
  the log, but the eval is recorded as interrupted and you lose its result.
