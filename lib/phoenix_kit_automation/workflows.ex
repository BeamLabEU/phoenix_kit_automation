defmodule PhoenixKitAutomation.Workflows do
  @moduledoc """
  Workflows and their runs, for the admin pages and for code.

      {:ok, wf} = Workflows.create(%{name: "Judge new Instagram media"})
      {:ok, wf} = Workflows.save_graph(wf, graph)
      {:ok, wf} = Workflows.activate(wf)        # freezes a version; triggers start polling
      {:ok, run} = Workflows.run_now(wf, %{"media_uuid" => "…"})
  """

  import Ecto.Query, except: [update: 2, update: 3]

  alias PhoenixKitAutomation.{Engine, Graph}
  alias PhoenixKitAutomation.Schemas.{Event, Record, Run, Step, Version, Workflow}

  defp repo, do: Engine.repo()

  # ── workflows ──

  def list(opts \\ []) do
    statuses = opts[:statuses] || ["draft", "active", "paused"]

    repo().all(from(w in Workflow, where: w.status in ^statuses, order_by: [asc: w.name]))
  end

  def get(uuid), do: (u = uuid_or_nil(uuid)) && repo().get(Workflow, u)
  def get!(uuid), do: repo().get!(Workflow, uuid)

  def create(attrs, actor \\ nil) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    %Workflow{graph: Graph.empty(), settings: %{"max_concurrency" => 4}, created_by_uuid: actor}
    |> Workflow.changeset(attrs)
    |> repo().insert()
    |> tap(&changed/1)
  end

  def update(%Workflow{} = wf, attrs) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    wf |> Workflow.changeset(attrs) |> repo().update() |> tap(&changed/1)
  end

  @doc "Saves the draft graph (any shape the editor produces; checked on activation)."
  def save_graph(%Workflow{} = wf, graph) do
    wf |> Ecto.Changeset.change(graph: graph) |> repo().update() |> tap(&changed/1)
  end

  def update_settings(%Workflow{} = wf, settings) do
    wf
    |> Ecto.Changeset.change(settings: Map.merge(wf.settings || %{}, settings))
    |> repo().update()
    |> tap(&changed/1)
  end

  @doc "Checks the draft strictly, freezes it as a version and makes it the one triggers run."
  def activate(%Workflow{} = wf, actor \\ nil, note \\ nil) do
    with {:ok, _} <- Graph.validate(wf.graph, strict: true),
         {:ok, version} <- Engine.freeze(wf, actor, note) do
      wf
      |> Ecto.Changeset.change(status: "active", active_version_uuid: version.uuid)
      |> repo().update()
      |> tap(&changed/1)
      |> tap(fn _ -> log(wf, "activated", actor, %{"version" => version.number}) end)
    end
  end

  @doc "Stops triggers starting runs (runs in flight go on)."
  def deactivate(%Workflow{} = wf, actor \\ nil) do
    wf
    |> Ecto.Changeset.change(status: "paused")
    |> repo().update()
    |> tap(&changed/1)
    |> tap(fn _ -> log(wf, "deactivated", actor, %{}) end)
  end

  def archive(%Workflow{} = wf), do: update(wf, %{status: "archived"})

  def delete(%Workflow{} = wf), do: repo().delete(wf) |> tap(&changed/1)

  def duplicate(%Workflow{} = wf, actor \\ nil) do
    create(
      %{
        name: "#{wf.name} (copy)",
        description: wf.description,
        graph: wf.graph,
        settings: wf.settings
      },
      actor
    )
  end

  def versions(%Workflow{uuid: uuid}),
    do:
      repo().all(from(v in Version, where: v.workflow_uuid == ^uuid, order_by: [desc: v.number]))

  def get_version(uuid), do: (u = uuid_or_nil(uuid)) && repo().get(Version, u)

  @doc "Starts a run by hand: on the active version, or the draft with `draft: true`."
  def run_now(%Workflow{} = wf, input, opts \\ []), do: Engine.start_run(wf, input, opts)

  # ── runs ──

  @doc "Runs, newest first. Filters: `workflow:`, `statuses:`, `limit:` (50), `before:`."
  def runs(opts \\ []) do
    q =
      from(r in Run, order_by: [desc: r.inserted_at, desc: r.uuid], limit: ^(opts[:limit] || 50))

    q = by_workflow(q, opts[:workflow])

    q =
      case opts[:statuses] do
        [_ | _] = s -> where(q, [r], r.status in ^Enum.filter(s, &is_binary/1))
        _ -> q
      end

    q = if opts[:before], do: where(q, [r], r.inserted_at < ^opts[:before]), else: q
    repo().all(q)
  end

  @doc "Runs going now (queued, running, paused), oldest first: the Live threads page."
  def live_runs(opts \\ []) do
    q =
      from(r in Run,
        where: r.status in ["queued", "running", "paused"],
        order_by: [asc: r.inserted_at],
        limit: ^(opts[:limit] || 200)
      )

    q = by_workflow(q, opts[:workflow])
    repo().all(q)
  end

  # A filter from a URL or a form: anything but a UUID filters nothing out
  # and nothing in (no rows), rather than raising.
  defp by_workflow(q, nil), do: q

  defp by_workflow(q, uuid) do
    case uuid_or_nil(uuid) do
      nil -> where(q, false)
      uuid -> where(q, [r], r.workflow_uuid == ^uuid)
    end
  end

  defp uuid_or_nil(v) when is_binary(v) do
    case Ecto.UUID.cast(v) do
      {:ok, u} -> u
      :error -> nil
    end
  end

  defp uuid_or_nil(_), do: nil

  @doc "Counts by status over the last `hours` (24), per workflow."
  def run_stats(hours \\ 24) do
    since = NaiveDateTime.add(NaiveDateTime.utc_now(), -hours * 3600)

    from(r in Run,
      where: r.inserted_at >= ^since,
      group_by: [r.workflow_uuid, r.status],
      select: {r.workflow_uuid, r.status, count(r.uuid), sum(r.cost)}
    )
    |> repo().all()
    |> Enum.group_by(&elem(&1, 0), fn {_, s, n, cost} -> {s, n, cost} end)
  end

  def get_run(uuid), do: (u = uuid_or_nil(uuid)) && repo().get(Run, u)

  def steps(%Run{uuid: uuid}),
    do: repo().all(from(s in Step, where: s.run_uuid == ^uuid, order_by: [asc: s.inserted_at]))

  def get_step(uuid), do: (u = uuid_or_nil(uuid)) && repo().get(Step, u)

  def events(%Run{uuid: uuid}),
    do: repo().all(from(e in Event, where: e.run_uuid == ^uuid, order_by: [asc: e.inserted_at]))

  @doc "The version a run uses (its graph is what the run page draws)."
  def run_version(%Run{version_uuid: v}), do: repo().get(Version, v)

  # ── records ──

  def records(collection, opts \\ [])
  def records(collection, _opts) when not is_binary(collection), do: []

  def records(collection, opts) do
    repo().all(
      from(r in Record,
        where: r.collection == ^collection,
        order_by: [desc: r.updated_at],
        limit: ^(opts[:limit] || 100)
      )
    )
  end

  def collections do
    repo().all(
      from(r in Record,
        group_by: r.collection,
        select: {r.collection, count(r.uuid)},
        order_by: r.collection
      )
    )
  end

  def get_record(collection, key),
    do: repo().one(from(r in Record, where: r.collection == ^collection and r.key == ^key))

  # ── plumbing ──

  defp log(wf, kind, actor, data) do
    repo().insert(%Event{workflow_uuid: wf.uuid, kind: kind, actor_uuid: actor, data: data})
  end

  defp changed({:ok, %Workflow{uuid: uuid}}) do
    PhoenixKit.PubSubHelper.broadcast(Engine.topic(), {:automation_workflow_changed, uuid})
  rescue
    _ -> :ok
  end

  defp changed(_), do: :ok
end
