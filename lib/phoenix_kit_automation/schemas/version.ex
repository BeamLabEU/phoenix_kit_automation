defmodule PhoenixKitAutomation.Schemas.Version do
  @moduledoc "A frozen copy of a workflow's graph. Runs pin one, so editing never changes a run."
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  schema "phoenix_kit_automation_versions" do
    field(:workflow_uuid, UUIDv7)
    field(:number, :integer)
    field(:graph, PhoenixKitAutomation.Schemas.StoredGraph)
    field(:settings, :map, default: %{})
    field(:note, :string)
    field(:created_by_uuid, UUIDv7)
    field(:inserted_at, :naive_datetime, read_after_writes: true)
  end
end
