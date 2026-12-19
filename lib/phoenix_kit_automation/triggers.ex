defmodule PhoenixKitAutomation.Triggers do
  @moduledoc """
  Starts runs from trigger nodes that poll (a schedule, new Instagram media,
  new files). Every active workflow's polling triggers are asked each minute
  (`Workers.Tick`) and, for triggers that name a `wake:` topic, as soon as
  anything is broadcast there (`Triggers.Listener` → `Workers.Poll`).

  Each new item's key goes into the trigger inbox (unique per workflow), so
  a key starts at most one run however often it is seen; the cursor a poll
  returns is kept in the workflow's `trigger_state` under the node id.
  """

  import Ecto.Query
  require Logger

  alias PhoenixKitAutomation.{Engine, Graph, Node, Registry}
  alias PhoenixKitAutomation.Schemas.{Version, Workflow}

  @doc "Polls every active workflow."
  def poll_all do
    Engine.repo().all(from(w in Workflow, where: w.status == "active", select: w.uuid))
    |> Enum.each(&poll/1)
  end

  @doc "Polls one workflow's triggers; returns how many runs started."
  def poll(workflow_uuid) do
    with %Workflow{status: "active", active_version_uuid: v} = wf when not is_nil(v) <-
           Engine.repo().get(Workflow, workflow_uuid),
         %Version{graph: graph} <- Engine.repo().get(Version, v) do
      reg = Registry.all()

      graph
      |> Graph.triggers(reg)
      |> Enum.filter(fn n -> reg[n["type"]].poll != nil and n["disabled"] != true end)
      |> Enum.map(fn node -> poll_node(wf, node, reg[node["type"]]) end)
      |> Enum.sum()
    else
      _ -> 0
    end
  end

  defp poll_node(wf, node, %Node{} = spec) do
    cursor = get_in(wf.trigger_state, [node["id"], "cursor"])
    settings = Graph.settings(node, spec)
    ctx = %{workflow_uuid: wf.uuid, node_id: node["id"]}

    case Node.poll(spec, settings, cursor, ctx) do
      {:ok, items, new_cursor} ->
        started = Enum.count(items, &start(wf, node, &1))
        if new_cursor != cursor, do: save_cursor(wf.uuid, node["id"], new_cursor)
        started

      {:error, reason} ->
        Logger.warning(
          "[Automation] trigger #{node["id"]} of #{wf.uuid} failed: #{inspect(reason, limit: 5)}"
        )

        0

      other ->
        Logger.warning("[Automation] trigger #{node["id"]} returned #{inspect(other, limit: 3)}")
        0
    end
  end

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

  defp save_cursor(uuid, node_id, cursor) do
    Engine.repo().transaction(fn ->
      wf = Engine.repo().one(from(w in Workflow, where: w.uuid == ^uuid, lock: "FOR UPDATE"))
      state = Map.put(wf.trigger_state || %{}, node_id, %{"cursor" => cursor})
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
