# Pre-PR review of the local change set (2026-12-24)

Scope: `git diff upstream/main...main`: the run budget a node compares with, the
trigger cursor kept before an item whose run did not start, the cap on "Try failed
items again", engine messages, the indexing template. Reviewed with the AI module's
nodes, which run here. Seat: codex (GPT-6.3-Astra); the re-review of the fixes went to kimi (K3.1 Pro), which found them sound. Every finding checked in the code.

## Accepted and fixed

| Finding | Commit |
|---|---|
| `error_message({:not_a_list, value})` interpolated the value: a node returning a map there raised `Protocol.UndefinedError` while the failure was being recorded. | `8ffa69b` |
| `Node` and `Triggers` moduledocs still promised "at most one run per key, ever", which "Try failed items again" changes (up to three failed runs). | `bb7e95f` |

## Rejected, with the reason

- *Retention resets the failed-run count.* An item re-offered after its failed runs were pruned (`keep_days`) starts fresh; bounded by the retention the site chose.

## For Max

- **A trigger stalls on an item whose run can never start.** The cursor now stays before an item whose start failed (so nothing is skipped), which also means one item that fails to start every time holds back every later item, with a warning in the log on every poll. Starts fail on workflow-level problems in practice (no version, no trigger), where stopping is right; an item-specific one would be a database refusal of its data. Advance past an item after N failed polls, or keep it strict?

## Tests and gate

`mix test`: 92 tests, 0 failures. `mix precommit` on the Hex lock: passed.
