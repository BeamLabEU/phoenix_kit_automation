defmodule PhoenixKitAutomation.Schemas.Record do
  @moduledoc """
  A saved result: the "Save record" node writes one per `(collection, key)`,
  replacing the previous one. A simple place for a workflow's output when the
  site has no table of its own for it (a host node writes to the site's own).
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  schema "phoenix_kit_automation_records" do
    field(:collection, :string)
    field(:key, :string)
    field(:data, :map, default: %{})
    field(:workflow_uuid, UUIDv7)
    field(:run_uuid, UUIDv7)
    timestamps(type: :naive_datetime)
  end
end
