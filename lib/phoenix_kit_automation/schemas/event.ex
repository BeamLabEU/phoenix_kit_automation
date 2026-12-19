defmodule PhoenixKitAutomation.Schemas.Event do
  @moduledoc "The audit trail of a run or workflow: who paused, edited, retried, skipped, approved."
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  schema "phoenix_kit_automation_events" do
    field(:run_uuid, UUIDv7)
    field(:workflow_uuid, UUIDv7)
    field(:step_uuid, UUIDv7)
    field(:kind, :string)
    field(:actor_uuid, UUIDv7)
    field(:data, :map, default: %{})
    field(:inserted_at, :naive_datetime_usec, read_after_writes: true)
  end
end
