defmodule PhoenixKitAutomation.Triggers do
  @moduledoc """
  Starts runs from trigger nodes that poll (a schedule, new Instagram media,
  new files). Every active workflow's polling triggers are asked each minute
  (`Workers.Tick`) and, for triggers that name a `wake:` topic, as soon as
  anything is broadcast there (`Triggers.Listener` → `Workers.Poll`).

  Each new item's key goes into the trigger inbox (unique per workflow), so
  a key starts at most one run however often it is seen; the cursor a poll
  returns is kept in the workflow's `trigger_state` under the node id.

  When a polling trigger runs is its node's `"when"` setting (the editor's
  "When it runs" dialog): `"arrives"` (the default) polls every minute and
  on a wake-up; `"schedule"` polls only from the minute tick, starting at
  each minute its `"when_cron"` names (site clock) and going on minute by
  minute until a poll finds nothing new, so a batch larger than the
  trigger's per-poll limit is still taken whole. The trigger's own
  schedule node (`automation.schedule`) keeps its own `cron`.
  """

  import Ecto.Query
  require Logger

  alias PhoenixKitAutomation.{Cron, Engine, Graph, Node, Registry}
  alias PhoenixKitAutomation.Schemas.{Version, Workflow}

  @doc "Polls every active workflow (the minute tick)."
  def poll_all do
    Engine.repo().all(from(w in Workflow, where: w.status == "active", select: w.uuid))
    |> Enum.each(&poll(&1, :tick))
  end

  @doc """
  Polls one workflow's triggers; returns how many runs started. `source` is
  `:tick` (the minute) or `:wake` (something arrived on a wake topic):
  a trigger set to run on a schedule ignores wake-ups.
  """
  def poll(workflow_uuid, source \\ :wake) do
    with %Workflow{status: "active", active_version_uuid: v} = wf when not is_nil(v) <-
           Engine.repo().get(Workflow, workflow_uuid),
         %Version{graph: graph} <- Engine.repo().get(Version, v) do
      reg = Registry.all()

      graph
      |> Graph.triggers(reg)
      |> Enum.filter(fn n -> reg[n["type"]].poll != nil and n["disabled"] != true end)
      |> Enum.map(fn node -> poll_when(wf, node, reg[node["type"]], source) end)
      |> Enum.sum()
    else
      _ -> 0
    end
  end

  @doc "How a trigger node runs: `{:arrives, nil}` or `{:schedule, cron}`."
  def run_mode(%{"type" => "automation.schedule"} = node),
    do: {:schedule, get_in(node, ["settings", "cron"])}

  def run_mode(node) do
    case get_in(node, ["settings", "when"]) do
      "schedule" -> {:schedule, get_in(node, ["settings", "when_cron"])}
      _ -> {:arrives, nil}
    end
  end

  # The schedule node answers its own minute; any other trigger on a
  # schedule starts a batch at its minute and drains it from the tick.
  defp poll_when(wf, %{"type" => "automation.schedule"} = node, spec, _source),
    do: poll_node(wf, node, spec)

  defp poll_when(wf, node, spec, source) do
    case run_mode(node) do
      {:arrives, _} ->
        poll_node(wf, node, spec)

      {:schedule, _} when source != :tick ->
        0

      {:schedule, cron} ->
        state = get_in(wf.trigger_state, [node["id"]]) || %{}
        slot = Cron.slot()
        starts? = state["slot"] != slot and Cron.due?(cron)

        cond do
          starts? ->
            put_state(wf.uuid, node["id"], %{"slot" => slot, "draining" => true})
            drain(wf, node, spec)

          state["draining"] == true ->
            drain(wf, node, spec)

          true ->
            0
        end
    end
  end

  defp drain(wf, node, spec) do
    wf = Engine.repo().get(Workflow, wf.uuid)

    case poll_node(wf, node, spec, true) do
      {0, :empty} ->
        put_state(wf.uuid, node["id"], %{"draining" => false})
        0

      {n, _} ->
        n
    end
  end

  defp poll_node(wf, node, spec, detail? \\ false)

  defp poll_node(wf, node, %Node{} = spec, detail?) do
    cursor = get_in(wf.trigger_state, [node["id"], "cursor"])
    settings = Graph.settings(node, spec)
    ctx = %{workflow_uuid: wf.uuid, node_id: node["id"]}

    case Node.poll(spec, settings, cursor, ctx) do
      {:ok, items, new_cursor} ->
        started = Enum.count(items, &start(wf, node, &1))
        if new_cursor != cursor, do: put_state(wf.uuid, node["id"], %{"cursor" => new_cursor})
        result(detail?, started, if(items == [], do: :empty, else: :more))

      {:error, reason} ->
        Logger.warning(
          "[Automation] trigger #{node["id"]} of #{wf.uuid} failed: #{inspect(reason, limit: 5)}"
        )

        result(detail?, 0, :failed)

      other ->
        Logger.warning("[Automation] trigger #{node["id"]} returned #{inspect(other, limit: 3)}")
        result(detail?, 0, :failed)
    end
  end

  defp result(true, n, why), do: {n, why}
  defp result(false, n, _), do: n

  defp start(wf, node, item) do
    key = to_string(item[:key] || item["key"]) |> String.slice(0, 300)
    data = item[:data] || item["data"] || %{}

    {count, _} =
      Engine.repo().insert_all(
        "phoenix_kit_automation_trigger_inbox",
        [%{workflow_uuid: Ecto.UUID.dump!(wf.uuid), source_key: key}],
        on_conflict: :nothing,
        prefix: prefix()
      )

    if count == 1 do
      case Engine.start_run(wf, data,
             trigger: node["id"],
             title: item[:title] || item["title"],
             dedupe_key: key
           ) do
        {:ok, _run} -> true
        _ -> false
      end
    else
      false
    end
  end

  # Merged into the node's state (cursor, slot, draining), under a row lock.
  defp put_state(uuid, node_id, changes) do
    Engine.repo().transaction(fn ->
      wf = Engine.repo().one(from(w in Workflow, where: w.uuid == ^uuid, lock: "FOR UPDATE"))
      node_state = Map.merge(get_in(wf.trigger_state || %{}, [node_id]) || %{}, changes)
      state = Map.put(wf.trigger_state || %{}, node_id, node_state)
      wf |> Ecto.Changeset.change(trigger_state: state) |> Engine.repo().update!()
    end)
  end

  defp prefix, do: Application.get_env(:phoenix_kit, :prefix)

  @doc "PubSub topics that wake an active workflow: `%{topic => [workflow_uuid]}`."
  def wake_topics do
    reg = Registry.all()

    from(w in Workflow,
      join: v in Version,
      on: v.uuid == w.active_version_uuid,
      where: w.status == "active",
      select: {w.uuid, v.graph}
    )
    |> Engine.repo().all()
    |> Enum.flat_map(fn {uuid, graph} ->
      for n <- Graph.triggers(graph, reg),
          topic = reg[n["type"]].wake,
          is_binary(topic),
          do: {topic, uuid}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end
end
