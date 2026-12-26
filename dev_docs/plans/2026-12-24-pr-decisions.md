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

### From the diff review (kimi)

- A successful poll cleared the hold it had read even when a concurrent poll had just
  recorded a newer one; it now clears only the hold it read, under the row lock.
- Two more item-specific failures that held a trigger for ever: an item key with a NUL
  or bytes that are not UTF-8 (now cleaned, non-UTF-8 written in hex so keys stay
  distinct; a key that is no text, such as a map, is written with `inspect/1` instead of
  raising), and a map key of that kind in the item's data (cleaned like a value).

### From the review round (2026-12-25)

- A start that **raises** (the run's insert refused, the database away) left no hold:
  only a returned `{:error, _}` was recorded, and the raise ended the workflow's whole
  poll. It is now a failed start like any other, recorded by the kind of what was
  raised (never its message), and the workflow's other triggers are still polled.
- More item shapes that failed the insert on every poll: a title with a NUL, bytes that
  are not text, no text form, or more than 300 code points (it was cut by graphemes);
  and data that is no map (kept under `"value"`).
- A key that is no text but has a `to_string/1` form (a date, a decimal) keeps that
  form, as before this PR, so an upgrade does not start its items a second time; the
  same for such a key in an item's data. Map keys of bytes are written in hex.
- A hold of a trigger that is no longer polled (switched off or removed, then a new
  version activated) is dropped by the workflow's next poll, and `Triggers.stuck/1`
  is empty while the workflow is not active.
