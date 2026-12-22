defmodule PhoenixKitAutomation.Schemas.Step do
  @moduledoc """
  One node's execution for one occurrence in a run. `occurrence` is `""` at
  the top level and `"3"` / `"3.0"` inside "For each" scopes (item 3, then
  item 0 of a nested list), so a node inside a loop has one step per item.

  `status`: `ready` (inputs complete; queued unless the run is paused) →
  `running` (leased until `lease_until`, `fence` bumped on every claim so a
  stale worker cannot complete it) → `succeeded` / `failed` / `skipped`;
  `waiting` for a timer (`wake_at`) or a person's decision. `override` is an
  operator's edit of the settings for this step only; `ports` lists the
  output ports the step emitted on.
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  schema "phoenix_kit_automation_steps" do
    field(:run_uuid, UUIDv7)
    field(:node_id, :string)
    field(:occurrence, :string, default: "")
    field(:status, :string, default: "ready")
    field(:input, :map, default: %{})
    field(:settings, :map)
    field(:override, :map)
    field(:output, :map)
    field(:ports, {:array, :string}, default: [])
    field(:error, :map)
    field(:attempt, :integer, default: 0)
    field(:fence, :integer, default: 0)
    field(:lease_until, :naive_datetime)
    field(:wake_at, :naive_datetime)
    field(:cost, :decimal, default: Decimal.new(0))
    field(:duration_ms, :integer)
    field(:started_at, :naive_datetime_usec)
    field(:finished_at, :naive_datetime_usec)
    timestamps(type: :naive_datetime_usec)
  end
end
