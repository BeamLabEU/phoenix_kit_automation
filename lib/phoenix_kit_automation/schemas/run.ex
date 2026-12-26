defmodule PhoenixKitAutomation.Schemas.Run do
  @moduledoc """
  One run of a workflow version, usually for one item (a media file, a post).

  `status`: `queued` (waiting for a concurrency slot; a run that only waits
  for a person holds none) → `running` → `succeeded`
  / `failed` / `cancelled`; `paused` holds every step that is ready (running
  steps finish). `stepping: true` with `paused`: "Step" releases one step.
  `current_nodes` lists the node ids with a running, ready or waiting step,
  for the Live threads page.
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  @type t :: %__MODULE__{}

  @live ~w(queued running paused)
  @finished ~w(succeeded failed cancelled)

  schema "phoenix_kit_automation_runs" do
    field(:workflow_uuid, UUIDv7)
    field(:version_uuid, UUIDv7)
    field(:status, :string, default: "queued")
    field(:stepping, :boolean, default: false)
    field(:trigger, :string, default: "manual")
    field(:title, :string)
    field(:input, :map, default: %{})
    field(:dedupe_key, :string)
    field(:parent_run_uuid, UUIDv7)
    field(:started_by_uuid, UUIDv7)
    field(:error, :map)
    field(:cost, :decimal, default: Decimal.new(0))
    field(:current_nodes, {:array, :string}, default: [])
    field(:breakpoints, {:array, :string}, default: [])
    field(:counts, :map, default: %{})
    field(:deadline_at, :naive_datetime)
    field(:started_at, :naive_datetime)
    field(:finished_at, :naive_datetime)
    timestamps(type: :naive_datetime)
  end

  def live_statuses, do: @live
  def finished_statuses, do: @finished
  def finished?(%__MODULE__{status: s}), do: s in @finished
end
