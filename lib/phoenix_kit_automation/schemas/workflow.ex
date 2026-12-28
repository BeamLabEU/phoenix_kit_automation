defmodule PhoenixKitAutomation.Schemas.Workflow do
  @moduledoc """
  A workflow: its draft graph (what the editor changes), its settings and the
  version runs start from (`active_version_uuid`, set on activation).

  `settings`: `"max_concurrency"` (runs at once, default 4; a run that only
  waits for a person is not counted), `"max_waiting"` (opt-in: no new run starts
  while this many wait for a person), `"budget"`
  (dollars per run, a string), `"deadline_minutes"`, `"retry_failed_items"`
  (`true`: a failed item's trigger key is freed, so it can start again, up to
  three failed runs), `"delete_old_runs"`
  (`true` opts in to deleting finished runs older than `"keep_days"`, 30 when
  blank; anything else keeps every run).
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  import Ecto.Changeset

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  @type t :: %__MODULE__{}

  @statuses ~w(draft active paused archived)

  schema "phoenix_kit_automation_workflows" do
    field(:name, :string)
    field(:description, :string)
    field(:status, :string, default: "draft")
    field(:graph, PhoenixKitAutomation.Schemas.StoredGraph, default: %{})
    field(:settings, :map, default: %{})
    field(:active_version_uuid, UUIDv7)
    field(:trigger_state, :map, default: %{})
    field(:created_by_uuid, UUIDv7)
    timestamps(type: :naive_datetime)
  end

  def statuses, do: @statuses

  def changeset(workflow, attrs) do
    workflow
    |> cast(attrs, [:name, :description, :status, :graph, :settings, :created_by_uuid])
    |> update_change(:name, &(&1 && String.trim(&1)))
    |> validate_required([:name])
    |> validate_length(:name, max: 200)
    |> validate_inclusion(:status, @statuses)
  end
end
