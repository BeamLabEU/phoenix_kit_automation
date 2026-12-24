# Decisions on the open question of PR #3 (2026-12-24)

Put to the external panel (kimi K3.1 Pro on the brief, codex on the diff) and decided
on the arguments.

## An item whose run can never start holds the trigger cursor

**Decided: keep the cursor strict; make the hold visible; close the item-specific
failure kimi found.**

- Skipping an item after N failed polls was rejected: `Engine.start_run/3` fails mostly
  for reasons that hit every item (the version gone, the database down), and a skip
  rule would then drop every item of an outage. Holding the cursor loses nothing.
- What was missing is that nobody could see the hold (a log line only). A held trigger
  now records `%{"key", "reason", "since"}` under `"stuck"` in its `trigger_state`
  (`Triggers.stuck/1`; the reason is a tag, never the item's values), kept with its
  first time while the same item holds it, and cleared by the first poll whose items
  all start. The editor shows a "Trigger held back" badge with the item's key, since
  when and why.
- The one item-specific failure found (kimi): a bitstring that is not whole bytes
  (`<<1::1>>`) passed `Engine.json_safe/1` unchanged and failed the run's insert on
  every poll. It is now written as `"<N bits>"`.
