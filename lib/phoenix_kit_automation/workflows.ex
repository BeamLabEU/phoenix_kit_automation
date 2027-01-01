defmodule PhoenixKitAutomation.Workflows do
  @moduledoc """
  Workflows and their runs, for the admin pages and for code.

      {:ok, wf} = Workflows.create(%{name: "Judge new Instagram media"})
      {:ok, wf} = Workflows.save_graph(wf, graph)
      {:ok, wf} = Workflows.activate(wf)        # freezes a version; triggers start polling
      {:ok, wf} = Workflows.reactivate(wf)      # back on after Off, with the version it ran
      {:ok, run} = Workflows.run_now(wf, %{"media_uuid" => "…"})
  """

  use Gettext, backend: PhoenixKitAutomation.Gettext

  import Ecto.Query, except: [update: 2, update: 3]

  alias PhoenixKitAutomation.{Engine, Graph, Triggers}
  alias PhoenixKitAutomation.Schemas.{Event, Record, Run, Step, StoredGraph, Version, Workflow}

  defp repo, do: Engine.repo()

  # A row deleted meanwhile is an error on the changeset, not a raise.
  defp update_row(changeset), do: repo().update(changeset, stale_error_field: :uuid)

  # ── workflows ──

  def list(opts \\ []) do
    statuses = opts[:statuses] || ["draft", "active", "paused"]

    repo().all(from(w in Workflow, where: w.status in ^statuses, order_by: [asc: w.name]))
  end

  def get(uuid), do: (u = uuid_or_nil(uuid)) && repo().get(Workflow, u)

  def get!(uuid) do
    case uuid_or_nil(uuid) do
      nil -> raise ArgumentError, "not a UUID: #{inspect(uuid)}"
      u -> repo().get!(Workflow, u)
    end
  end

  def create(attrs, actor \\ nil) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    %Workflow{graph: Graph.empty(), settings: %{"max_concurrency" => 4}, created_by_uuid: actor}
    |> Workflow.changeset(attrs)
    |> repo().insert()
    |> tap(&changed/1)
  end

  @doc """
  Changes the workflow. One deleted meanwhile is `{:error, changeset}`. The
  draft graph is not taken here: `save_graph/2` writes it.
  """
  def update(%Workflow{} = wf, attrs) do
    attrs = attrs |> Map.new(fn {k, v} -> {to_string(k), v} end) |> Map.delete("graph")
    changeset = Workflow.changeset(wf, attrs)

    # An update with nothing to change writes nothing and does not look for the
    # row, so it is not announced either: an open editor of a deleted workflow
    # would leave the page on that news.
    changeset
    |> update_row()
    |> tap(&if(changeset.changes != %{}, do: changed(&1)))
  end

  @doc """
  Saves the draft graph (any shape the editor produces; checked on
  activation). A workflow deleted meanwhile is `{:error, changeset}`.
  """
  def save_graph(%Workflow{} = wf, graph) do
    fn ->
      # What is stored there is kept for whoever repairs it. The row is read
      # as well: a page opened before the damage still holds the good graph.
      if StoredGraph.damaged?(wf.graph) or damaged_row?(wf.uuid),
        do: repo().rollback(:damaged_graph)

      case wf |> Ecto.Changeset.change(graph: graph) |> update_row() do
        {:ok, updated} -> updated
        {:error, changeset} -> repo().rollback(changeset)
      end
    end
    |> repo().transaction()
    |> tap(&changed/1)
  end

  # A row that is gone is left to the update, which says so.
  defp damaged_row?(uuid) do
    query =
      from(w in Workflow, where: w.uuid == ^uuid, select: %{graph: w.graph}, lock: "FOR UPDATE")

    case repo().one(query) do
      %{graph: graph} -> StoredGraph.damaged?(graph)
      nil -> false
    end
  end

  def update_settings(%Workflow{} = wf, settings) do
    wf
    |> Ecto.Changeset.change(settings: Map.merge(wf.settings || %{}, settings))
    |> update_row()
    |> tap(&changed/1)
  end

  @doc "Checks the draft strictly, freezes it as a version and makes it the one triggers run."
  def activate(%Workflow{} = wf, actor \\ nil, note \\ nil) do
    with {:ok, _} <- Graph.validate(wf.graph, strict: true),
         {:ok, version} <- Engine.freeze(wf, actor, note) do
      switch_on(wf, version, actor, :publish)
    end
  end

  @doc """
  Switches back on a workflow that was on before, with the version it ran
  then (`active_version_uuid`), checked strictly again. Changes made to the
  draft since stay a draft until they are published (`activate/3`, the
  editor's Publish changes). One never switched on has no such version:
  `{:error, :never_on}`.
  """
  def reactivate(wf, actor \\ nil)
  def reactivate(%Workflow{active_version_uuid: nil}, _actor), do: {:error, :never_on}

  def reactivate(%Workflow{active_version_uuid: v} = wf, actor) do
    case get_version(v) do
      nil ->
        {:error, :version_not_found}

      %Version{} = version ->
        with {:ok, _} <- Graph.validate(version.graph, strict: true) do
          switch_on(wf, version, actor, :resume)
        end
    end
  end

  # Under the row lock, so a poll's cursor written meanwhile is not lost.
  # A resume checks again, under the lock, that the version read before is
  # still the one the workflow ran: a publish in between would otherwise be
  # undone.
  defp switch_on(%Workflow{} = wf, %Version{} = version, actor, how) do
    repo().transaction(fn ->
      fresh =
        repo().one(from(w in Workflow, where: w.uuid == ^wf.uuid, lock: "FOR UPDATE")) ||
          repo().rollback(:not_found)

      if how == :resume and fresh.active_version_uuid != version.uuid,
        do: repo().rollback(:changed)

      state =
        if fresh.status == "active",
          do: fresh.trigger_state,
          else: restart_schedules(fresh.trigger_state, version.graph)

      fresh
      |> Ecto.Changeset.change(
        status: "active",
        active_version_uuid: version.uuid,
        trigger_state: state
      )
      |> repo().update()
      |> case do
        {:ok, updated} -> updated
        {:error, cs} -> repo().rollback(cs)
      end
    end)
    |> tap(&changed/1)
    |> tap(fn
      {:ok, _} ->
        log(wf, "activated", actor, %{
          "version" => version.number,
          "how" => Atom.to_string(how)
        })

      _ ->
        :ok
    end)
  end

  # Switched on after being off, a schedule starts from now: the minutes that
  # passed while it was off are not run late (they would be, up to a quarter
  # of an hour back). A trigger on a schedule also drops a batch it was
  # draining; its item cursor stays, so the next batch takes what was left.
  # A trigger that runs as items arrive keeps its cursor: that is where it
  # carries on.
  defp restart_schedules(state, graph) do
    Enum.reduce(Graph.triggers(graph), state || %{}, fn node, acc ->
      id = node["id"]

      case {Map.get(acc, id), node["type"], Triggers.run_mode(node)} do
        {nil, _, _} ->
          acc

        {node_state, "automation.schedule", _} ->
          Map.put(acc, id, Map.delete(node_state, "cursor"))

        {node_state, _, {:schedule, _}} ->
          Map.put(
            acc,
            id,
            node_state |> Map.drop(["checked", "slot"]) |> Map.put("draining", false)
          )

        _ ->
          acc
      end
    end)
  end

  @doc "Stops triggers starting runs (runs in flight go on)."
  def deactivate(%Workflow{} = wf, actor \\ nil) do
    wf
    |> Ecto.Changeset.change(status: "paused")
    |> update_row()
    |> tap(&changed/1)
    |> tap(fn
      {:ok, _} -> log(wf, "deactivated", actor, %{})
      _ -> :ok
    end)
  end

  def archive(%Workflow{} = wf), do: update(wf, %{status: "archived"})

  @doc """
  Deletes a workflow that has no runs, with its versions. One that has runs
  is `{:error, :has_runs}`: deleting it would take its whole history along
  (runs, steps, events, the keys of the items its triggers started), so it
  stays archived while it has any. Its runs go only when it is set to delete
  finished ones (`prune_runs/1`).
  """
  def delete(%Workflow{} = wf) do
    repo().transaction(fn ->
      # The row's own lock: a run being inserted holds a share of it (its
      # foreign key), so it is either seen below or refused after the delete,
      # never deleted along unseen.
      repo().one(from(w in Workflow, where: w.uuid == ^wf.uuid, lock: "FOR UPDATE")) ||
        repo().rollback(:not_found)

      if repo().exists?(from(r in Run, where: r.workflow_uuid == ^wf.uuid)),
        do: repo().rollback(:has_runs)

      case repo().delete(wf) do
        {:ok, wf} -> wf
        {:error, reason} -> repo().rollback(reason)
      end
    end)
    |> tap(&changed/1)
  end

  def duplicate(%Workflow{} = wf, actor \\ nil) do
    # A copy would hold the mark alone.
    if StoredGraph.damaged?(wf.graph),
      do: {:error, :damaged_graph},
      else: create_copy(wf, actor)
  end

  defp create_copy(wf, actor) do
    create(
      %{
        # The copy is named for whoever makes it; from then on it is their text.
        name: gettext("%{name} (copy)", name: wf.name),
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

  @doc """
  The versions to list: the newest `limit` and the one the workflow runs
  (always, however old), newest first, without their graphs.
  """
  def version_list(%Workflow{uuid: uuid, active_version_uuid: active}, limit \\ 15) do
    light = fn q ->
      from(v in q,
        select: struct(v, [:uuid, :workflow_uuid, :number, :note, :created_by_uuid, :inserted_at])
      )
    end

    newest =
      from(v in Version,
        where: v.workflow_uuid == ^uuid,
        order_by: [desc: v.number],
        limit: ^limit
      )
      |> light.()
      |> repo().all()

    running =
      if active && not Enum.any?(newest, &(&1.uuid == active)),
        do: from(v in Version, where: v.uuid == ^active) |> light.() |> repo().all(),
        else: []

    Enum.sort_by(newest ++ running, & &1.number, :desc)
  end

  def get_version(uuid), do: (u = uuid_or_nil(uuid)) && repo().get(Version, u)

  @doc "The graphs of these versions, `%{version uuid => graph}`, in one read."
  def version_graphs(uuids),
    do:
      repo().all(from(v in Version, where: v.uuid in ^uuids, select: {v.uuid, v.graph}))
      |> Map.new()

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
    q = if opts[:waiting_for_person], do: Engine.waiting_for_person(q), else: q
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

  @doc "How many runs are going now (queued, running, paused), per workflow uuid."
  def live_counts do
    from(r in Run,
      where: r.status in ["queued", "running", "paused"],
      group_by: r.workflow_uuid,
      select: {r.workflow_uuid, count(r.uuid)}
    )
    |> repo().all()
    |> Map.new()
  end

  @doc """
  The runs going now, per workflow uuid, in three parts:
  `%{workflow_uuid => %{working: n, waiting: n, queued: n}}`. `waiting` is
  the runs that only wait for a person (`Engine.waiting_for_person/1`, no
  slot held), `working` the other running and paused ones. Only workflows
  with a run going; `workflow:` narrows to one.
  """
  def live_breakdown(opts \\ []) do
    live =
      by_workflow(
        from(r in Run, where: r.status in ["queued", "running", "paused"]),
        opts[:workflow]
      )

    # One statement: the three counts come from the same snapshot.
    from(r in live,
      left_join: w in subquery(Engine.waiting_for_person(live) |> select([r], %{uuid: r.uuid})),
      on: w.uuid == r.uuid,
      group_by: r.workflow_uuid,
      select:
        {r.workflow_uuid, filter(count(r.uuid), r.status in ["running", "paused"]), count(w.uuid),
         filter(count(r.uuid), r.status == "queued")}
    )
    |> repo().all()
    |> Map.new(fn {uuid, going, waiting, queued} ->
      {uuid, %{working: going - waiting, waiting: waiting, queued: queued}}
    end)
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

  # What a step is without the item it carries: enough to draw a run and list
  # its steps.
  @step_state_fields [
    :uuid,
    :run_uuid,
    :node_id,
    :occurrence,
    :status,
    :ports,
    :error,
    :attempt,
    :cost,
    :duration_ms,
    :wake_at,
    :started_at,
    :finished_at,
    :inserted_at,
    :updated_at
  ]

  @doc """
  A run's steps without their data (input, settings, changed settings and
  output stay at their defaults), oldest first: for a page that draws the
  run and reloads it on every change. `steps/2` reads one node's in full.
  """
  def step_states(%Run{uuid: uuid}),
    do:
      repo().all(
        from(s in Step,
          where: s.run_uuid == ^uuid,
          order_by: [asc: s.inserted_at],
          select: struct(s, ^@step_state_fields)
        )
      )

  @doc "One node's steps in a run, in full, oldest first."
  def steps(%Run{uuid: uuid}, node_id) when is_binary(node_id),
    do:
      repo().all(
        from(s in Step,
          where: s.run_uuid == ^uuid and s.node_id == ^node_id,
          order_by: [asc: s.inserted_at]
        )
      )

  def steps(%Run{}, _node_id), do: []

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
        order_by: [desc: r.updated_at, desc: r.uuid],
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

  @doc """
  Deletes finished runs (succeeded, failed, cancelled) of the workflows that opted
  in, with their steps and events, in batches of `batch`. Nothing is deleted
  unless the workflow's `"delete_old_runs"` setting is `true` (the editor's
  "Delete finished runs automatically", off for every workflow until someone
  ticks it); then runs older than its `keep_days` (30 when blank) go. A
  `keep_days` stored without the switch deletes nothing. What the workflows
  saved (records) stays; trigger keys stay too, so a deleted run's item
  does not start again. At most `max_batches` batches per call (10 by
  default): a large backlog is worked off over several calls. Returns the count.
  """
  def prune_runs(opts \\ []) do
    batch = opts[:batch] || 1_000
    budget = opts[:max_batches] || 10
    now = opts[:now] || NaiveDateTime.utc_now()

    from(w in Workflow, select: {w.uuid, w.settings})
    |> repo().all()
    |> Enum.reduce_while({0, budget}, fn
      _, {total, 0} ->
        {:halt, {total, 0}}

      {uuid, settings}, {total, left} ->
        case keep_days(settings) do
          nil ->
            {:cont, {total, left}}

          days ->
            {n, used} = prune_workflow(uuid, NaiveDateTime.add(now, -days * 86_400), batch, left)
            {:cont, {total + n, left - used}}
        end
    end)
    |> elem(0)
  end

  @doc """
  How many days a workflow keeps its finished runs: nil (for ever) unless
  its settings opt in with `"delete_old_runs" => true`.
  """
  def keep_days(%{"delete_old_runs" => true} = settings) do
    case settings["keep_days"] do
      # A hundred years at most: further back there is no date to compare with.
      n when is_integer(n) and n > 0 -> min(n, 36_500)
      _ -> 30
    end
  end

  def keep_days(_settings), do: nil

  # Returns {deleted, batches used}. The delete repeats the conditions, so
  # a run reopened (retried) after it was picked is not deleted.
  defp prune_workflow(_uuid, _before, _batch, 0), do: {0, 0}

  defp prune_workflow(uuid, before, batch, left) do
    old = fn q ->
      from(r in q,
        where:
          r.workflow_uuid == ^uuid and r.status in ["succeeded", "failed", "cancelled"] and
            r.finished_at < ^before
      )
    end

    ids = Run |> old.() |> select([r], r.uuid) |> limit(^batch) |> repo().all()

    case ids do
      [] ->
        {0, 0}

      _ ->
        {n, _} = Run |> old.() |> where([r], r.uuid in ^ids) |> repo().delete_all()

        if length(ids) == batch do
          {more, used} = prune_workflow(uuid, before, batch, left - 1)
          {n + more, used + 1}
        else
          {n, 1}
        end
    end
  end
end
