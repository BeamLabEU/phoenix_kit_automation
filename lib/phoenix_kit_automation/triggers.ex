defmodule PhoenixKitAutomation.Triggers do
  @moduledoc """
  Starts runs from trigger nodes that poll (a schedule, new Instagram media,
  new files). Every active workflow's polling triggers are asked each minute
  (`Workers.Tick`) and, for triggers that name a `wake:` topic, as soon as
  anything is broadcast there (`Triggers.Listener` → `Workers.Poll`).

  Each new item's key goes into the trigger inbox (unique per workflow), so
  a key starts at most one run however often it is seen (unless the workflow tries
  failed items again: then up to three failed runs); the cursor a poll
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

  alias PhoenixKitAutomation.{Cron, Engine, Graph, Log, Node, Registry}
  alias PhoenixKitAutomation.Schemas.{StoredGraph, Version, Workflow}

  @doc "Polls every active workflow (the minute tick)."
  def poll_all do
    Engine.repo().all(from(w in Workflow, where: w.status == "active", select: w.uuid))
    |> Enum.each(&poll_isolated/1)
  end

  # One trigger offering something unusable must not stop the others.
  defp poll_isolated(uuid) do
    poll(uuid, :tick)
  rescue
    e ->
      Logger.error("[Automation] polling workflow #{uuid} failed: #{inspect(e.__struct__)}")
      0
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
      # Nothing is known of its triggers, so their holds are left as they are.
      if StoredGraph.damaged?(graph) do
        StoredGraph.report(wf.uuid)
        0
      else
        poll_graph(wf, graph, source)
      end
    else
      _ -> 0
    end
  end

  defp poll_graph(wf, graph, source) do
    reg = Registry.all()

    polled =
      graph
      |> Graph.triggers(reg)
      |> Enum.filter(fn n -> reg[n["type"]].poll != nil and n["disabled"] != true end)

    drop_orphan_holds(wf, Enum.map(polled, & &1["id"]))

    polled
    |> Enum.map(fn node -> poll_when(wf, node, reg[node["type"]], source) end)
    |> Enum.sum()
  end

  # A hold is cleared by a later poll of its trigger. A trigger that was switched
  # off or removed since is never polled again, so its hold goes here.
  defp drop_orphan_holds(%Workflow{trigger_state: state} = wf, polled_ids) do
    orphans =
      for {node_id, %{"stuck" => _}} <- state || %{}, node_id not in polled_ids, do: node_id

    Enum.each(orphans, fn node_id ->
      update_node_state(wf.uuid, node_id, &Map.delete(&1, "stuck"))
    end)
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
        case claim_slot(wf.uuid, node["id"], cron) do
          {:drain, gen} ->
            drain(wf, node, spec, gen)

          :baseline ->
            # "Only what arrives from now on": the trigger's starting point
            # is taken when it is switched on, not at its first batch, so
            # what arrives before the first scheduled minute is in it.
            poll_node(wf, node, spec)

          :idle ->
            0
        end
    end
  end

  # Under the workflow's row lock: decides whether this tick drains, and
  # claims a new batch when a minute of the schedule passed since the last
  # look (a late tick still catches a missed minute). Each batch has a
  # generation; only its own drain may close it.
  defp claim_slot(uuid, node_id, cron) do
    {:ok, answer} =
      Engine.repo().transaction(fn ->
        wf = Engine.repo().one(from(w in Workflow, where: w.uuid == ^uuid, lock: "FOR UPDATE"))
        state = get_in(wf.trigger_state || %{}, [node_id]) || %{}
        now = Cron.slot()
        due = Cron.due_slots(cron, state["checked"] || state["slot"])

        node = graph_node(wf, node_id)
        start = node && get_in(node, ["settings", "start"])

        {changes, answer} = slot_decision(state, due, start, now)

        node_state = Map.merge(state, changes)
        new = Map.put(wf.trigger_state || %{}, node_id, node_state)
        wf |> Ecto.Changeset.change(trigger_state: new) |> Engine.repo().update!()
        answer
      end)

    answer
  end

  defp slot_decision(state, due, start, now) do
    cond do
      due != [] ->
        gen = (state["gen"] || 0) + 1

        {%{"slot" => now, "checked" => now, "draining" => true, "gen" => gen, "fails" => 0},
         {:drain, gen}}

      state["draining"] == true ->
        {%{"checked" => now}, {:drain, state["gen"] || 0}}

      not Map.has_key?(state, "cursor") and start == "new" ->
        {%{"checked" => now}, :baseline}

      true ->
        {%{"checked" => now}, :idle}
    end
  end

  defp graph_node(%Workflow{active_version_uuid: v}, node_id) when is_binary(v) do
    case Engine.repo().get(Version, v) do
      %Version{graph: graph} -> Enum.find(Graph.nodes(graph), &(&1["id"] == node_id))
      _ -> nil
    end
  end

  defp graph_node(_, _), do: nil

  @max_failed_polls 10

  defp drain(wf, node, spec, gen) do
    wf = Engine.repo().get(Workflow, wf.uuid)

    case poll_node(wf, node, spec, true) do
      {0, why} when why in [:empty, :stuck] ->
        close_batch(wf.uuid, node["id"], gen, %{})
        0

      {0, :failed} ->
        fails = (get_in(wf.trigger_state, [node["id"], "fails"]) || 0) + 1

        if fails >= @max_failed_polls,
          do: close_batch(wf.uuid, node["id"], gen, %{"fails" => fails}),
          else: put_state(wf.uuid, node["id"], %{"fails" => fails})

        0

      {n, _} ->
        n
    end
  end

  defp close_batch(uuid, node_id, gen, extra) do
    Engine.repo().transaction(fn ->
      wf = Engine.repo().one(from(w in Workflow, where: w.uuid == ^uuid, lock: "FOR UPDATE"))
      state = get_in(wf.trigger_state || %{}, [node_id]) || %{}

      if (state["gen"] || 0) == gen do
        new =
          Map.put(
            wf.trigger_state || %{},
            node_id,
            Map.merge(state, Map.put(extra, "draining", false))
          )

        wf |> Ecto.Changeset.change(trigger_state: new) |> Engine.repo().update!()
      end
    end)
  end

  defp poll_node(wf, node, spec, detail? \\ false)

  defp poll_node(wf, node, %Node{} = spec, detail?) do
    cursor = get_in(wf.trigger_state, [node["id"], "cursor"])
    settings = Graph.settings(node, spec)
    ctx = %{workflow_uuid: wf.uuid, node_id: node["id"]}

    case Node.poll(spec, settings, cursor, ctx) do
      {:ok, items, new_cursor} ->
        outcomes = Enum.map(items, &start(wf, node, &1))
        started = Enum.count(outcomes, &(&1 == :started))
        failure = Enum.find(outcomes, &match?({:failed, _, _}, &1))
        failed? = failure != nil

        # An item whose run could not be started is offered again: the
        # cursor stays where this poll read it, and the items that did
        # start are skipped next time by their inbox keys. Strict on
        # purpose (skipping it would drop every item during an outage), so
        # the hold is recorded where the editor shows it (`stuck/1`).
        unless failed?, do: put_cursor(wf, node["id"], cursor, new_cursor)
        note_stuck(wf, node["id"], failure)

        result(detail?, started, why(items, started, failed?, cursor == new_cursor))

      {:error, reason} ->
        log_poll_failure("trigger #{node["id"]} of #{wf.uuid}", reason)

        result(detail?, 0, :failed)

      other ->
        Logger.warning("[Automation] trigger #{node["id"]} returned #{Log.kind_of(other)}")
        result(detail?, 0, :failed)
    end
  end

  # Nothing else shows why a poll failed: a reason with words is written in
  # them, of any other its kind.
  defp log_poll_failure(what, reason) do
    case Engine.log_words(reason) do
      nil -> Log.failure(what, reason)
      words -> Logger.warning("[Automation] #{what} failed: #{words}")
    end
  end

  defp why([], _started, _failed?, _same_cursor?), do: :empty
  defp why(_items, 0, true, _same_cursor?), do: :failed
  defp why(_items, _started, true, _same_cursor?), do: :more
  defp why(_items, 0, false, true), do: :stuck
  defp why(_items, _started, _failed?, _same_cursor?), do: :more

  defp result(true, n, why), do: {n, why}
  defp result(false, n, _), do: n

  defp start(wf, node, item) when is_map(item) do
    case item[:key] || item["key"] do
      key when key in [nil, ""] ->
        Logger.warning(
          "[Automation] trigger #{node["id"]} of #{wf.uuid} offered an item without a key; skipped"
        )

        :skipped

      key ->
        start_keyed(wf, node, item, key |> key_text() |> Engine.fit_key())
    end
  end

  defp start(_wf, _node, _item), do: :skipped

  # An item's key as text the run's `source_key` column takes: a NUL or bytes that
  # are not UTF-8 would fail the insert on every poll and hold the trigger for ever.
  # Bytes that are not text keep their identity, written out in hex. A key that is
  # no text but has a text form (a date, a decimal, a number) keeps that form, so
  # it is the key it always was; anything else is written as `inspect/1` shows it.
  @doc false
  def key_text(key) when is_binary(key) do
    if String.valid?(key),
      do: String.replace(key, "\u0000", ""),
      else: "0x" <> Base.encode16(key, case: :lower)
  end

  def key_text(key), do: key |> Engine.loose_text() |> key_text()

  # The inbox key and the run are one transaction: a crash between them
  # leaves neither, so the item is offered again. `:started`, `:seen` (the
  # key started a run before), or `{:failed, key, tag}` (no run could be made: the
  # poll keeps its cursor so the item comes back).
  defp start_keyed(wf, node, item, key) do
    case start_transaction(wf, node, item, key) do
      {:ok, outcome} ->
        outcome

      {:error, :seen} ->
        :seen

      {:error, reason} ->
        # `{:not_started, reason}`, a rollback from inside the start, or what it raised
        # (logged by its kind alone: its message can carry the item's values).
        Logger.warning(
          "[Automation] trigger #{node["id"]} of #{wf.uuid} could not start a run: #{loggable(not_started(reason))}"
        )

        {:failed, key, reason_tag(not_started(reason))}
    end
  end

  # A start that raises (an insert the database refuses, the database away) is a
  # start that failed: it is recorded as a hold like any other, and the workflow's
  # other triggers are still polled.
  defp start_transaction(wf, node, item, key) do
    data = item[:data] || item["data"] || %{}

    Engine.repo().transaction(fn ->
      {count, _} =
        Engine.repo().insert_all(
          "phoenix_kit_automation_trigger_inbox",
          [%{workflow_uuid: Ecto.UUID.dump!(wf.uuid), source_key: key}],
          on_conflict: :nothing,
          prefix: prefix()
        )

      with 1 <- count,
           {:ok, _run} <-
             Engine.start_run(wf, data,
               trigger: node["id"],
               title: item[:title] || item["title"],
               dedupe_key: key
             ) do
        :started
      else
        0 -> :seen
        # A run already holds the key: the item has its run.
        {:error, :duplicate} -> Engine.repo().rollback(:seen)
        {:error, reason} -> Engine.repo().rollback({:not_started, reason})
      end
    end)
  rescue
    e -> {:error, e}
  end

  defp loggable(%{__exception__: true, __struct__: module}), do: inspect(module)
  defp loggable(reason), do: Log.kind_of(reason)

  defp not_started({:not_started, reason}), do: reason
  defp not_started(reason), do: reason

  # A tag for the editor, never the reason itself (it can carry item values).
  defp reason_tag(reason) when is_atom(reason), do: to_string(reason)
  defp reason_tag({tag, _}) when is_atom(tag), do: to_string(tag)
  defp reason_tag(%{__struct__: module}), do: inspect(module)
  defp reason_tag(_), do: "failed"

  @doc """
  Where a polling trigger is held back, per trigger node id: `%{node_id =>
  %{"key" => key, "reason" => tag, "since" => iso8601}}`. A run that could
  not be started keeps the trigger's cursor where it was (the item is offered
  again, so nothing is lost during an outage), and every later item waits
  behind it; the editor shows this so someone can look. Empty when nothing is
  held. Cleared by the first poll whose items all start, and empty while the
  workflow is not active (nothing is polled then, so nothing is held).
  """
  @spec stuck(Workflow.t()) :: %{String.t() => map()}
  def stuck(%Workflow{status: "active", trigger_state: state}) do
    for {node_id, %{"stuck" => %{} = stuck}} <- state || %{}, into: %{}, do: {node_id, stuck}
  end

  def stuck(%Workflow{}), do: %{}

  defp note_stuck(wf, node_id, failure) do
    held = get_in(wf.trigger_state || %{}, [node_id, "stuck"])

    case {failure, held} do
      {nil, nil} ->
        :ok

      # Only the hold this poll read: a concurrent poll may have recorded a newer one.
      {nil, _} ->
        update_node_state(wf.uuid, node_id, &clear_hold(&1, held))

      {{:failed, key, tag}, %{"key" => key, "reason" => tag}} ->
        :ok

      {{:failed, key, tag}, _} ->
        since =
          case held do
            %{"key" => ^key, "since" => since} -> since
            _ -> DateTime.utc_now() |> DateTime.to_iso8601()
          end

        stuck = %{"key" => key, "reason" => tag, "since" => since}
        update_node_state(wf.uuid, node_id, &Map.put(&1, "stuck", stuck))
    end
  end

  defp clear_hold(%{"stuck" => held} = state, held), do: Map.delete(state, "stuck")
  defp clear_hold(state, _held), do: state

  defp update_node_state(uuid, node_id, fun) do
    Engine.repo().transaction(fn ->
      wf = Engine.repo().one(from(w in Workflow, where: w.uuid == ^uuid, lock: "FOR UPDATE"))
      node_state = fun.(get_in(wf.trigger_state || %{}, [node_id]) || %{})
      state = Map.put(wf.trigger_state || %{}, node_id, node_state)
      wf |> Ecto.Changeset.change(trigger_state: state) |> Engine.repo().update!()
    end)
  end

  # The cursor moves only forward from what this poll read: a slower poll
  # that read an older cursor does not overwrite a newer one.
  defp put_cursor(_wf, _node_id, same, same), do: :ok

  defp put_cursor(wf, node_id, read, new) do
    Engine.repo().transaction(fn ->
      wf = Engine.repo().one(from(w in Workflow, where: w.uuid == ^wf.uuid, lock: "FOR UPDATE"))
      state = get_in(wf.trigger_state || %{}, [node_id]) || %{}

      if Map.get(state, "cursor") == read do
        new_state = Map.put(wf.trigger_state || %{}, node_id, Map.put(state, "cursor", new))
        wf |> Ecto.Changeset.change(trigger_state: new_state) |> Engine.repo().update!()
      end
    end)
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
      if StoredGraph.damaged?(graph), do: StoredGraph.report(uuid)

      # The same triggers `poll/2` polls: a disabled one or one without a
      # poll wakes nothing, so its topic is not subscribed either.
      for n <- Graph.triggers(graph, reg),
          reg[n["type"]].poll != nil,
          n["disabled"] != true,
          topic = reg[n["type"]].wake,
          is_binary(topic),
          do: {topic, uuid}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end
end
