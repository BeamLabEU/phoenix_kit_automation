defmodule PhoenixKitAutomation.Engine do
  @moduledoc """
  Runs workflows. PostgreSQL holds the state; Oban only delivers "run this
  step" (`PhoenixKitAutomation.Workers.Step`, args: the step uuid).

  ## How a run moves

  A run starts `queued` and is admitted while the workflow has fewer than
  `max_concurrency` runs going (`admit/1`, under a per-workflow advisory
  lock); a run that only waits for a person is not counted. Admission writes the trigger's step as done, with the run's input as
  its output, and passes it on.

  Passing on (`emit`) writes one *arrival* per outgoing connection: live
  (with the item) on the ports the node emitted on, dead on the others. A
  node becomes ready when every incoming connection has arrived for its
  occurrence: with at least one live arrival it runs, with none it is
  skipped and passes dead on in turn — so an If's untaken branch, a Filter's
  dropped item or a failure handled elsewhere settles every join below it.
  Arrivals are unique per (connection, occurrence), so a repeated delivery
  changes nothing.

  "For each" gives every element of a list its own occurrence (`"0"`, `"1"`,
  … nested as `"2.0"`); everything inside the loop runs once per element and
  "Collect" waits for all of them (dead ones included) and puts the live
  results back on the item, in order.

  A step is claimed with its run row locked (`FOR UPDATE`, lock order run →
  step): only `ready` steps of a `running` run (or one released by "Step" on
  a paused run). The claim bumps `fence` and sets a lease; completion checks
  the fence, so a worker that lost its lease cannot write. The node runs
  outside any transaction; completion, arrivals, new steps and their Oban
  jobs commit together.

  ## Operating a run

  `pause/2` holds every step that becomes ready (running ones finish);
  `step/2` releases one; `resume/2` releases all. `retry_step/3`,
  `skip_step/3`, `edit_step/3` and `decide/4` act on one step, each written
  to the run's events with who did it. `cancel/2` stops the run.
  """

  import Ecto.Query

  require Logger

  alias PhoenixKitAutomation.{Crash, Graph, Log, Node, Registry, Template}
  alias PhoenixKitAutomation.Schemas.{Event, Run, Step, StoredGraph, Version, Workflow}
  alias PhoenixKitAutomation.Web.Redact

  @topic "phoenix_kit_automation"

  # How many workflows may start one another in a row ("Run a workflow").
  @max_depth 10
  @unexplained "The node failed. The server log says what kind of failure it was."

  # ── public: starting ────────────────────────────────────────────────

  @doc """
  Starts a run. `input` is the item (a map). Options: `:trigger` (the
  trigger node id; default the first trigger), `:title`, `:dedupe_key`
  (a second run with the same key is `{:error, :duplicate}`), `:actor`
  (a user uuid), `:version` (a version uuid; default the active one, else
  the draft frozen now), `:parent` (a run uuid this one re-runs).
  """
  @spec start_run(Workflow.t() | String.t(), map(), keyword()) ::
          {:ok, Run.t()} | {:error, term()}
  def start_run(workflow, input \\ %{}, opts \\ [])

  def start_run(uuid, input, opts) when is_binary(uuid) do
    case repo().get(Workflow, uuid) do
      nil -> {:error, :workflow_not_found}
      wf -> start_run(wf, input, opts)
    end
  end

  def start_run(%Workflow{} = wf, input, opts) do
    with {:ok, version} <- version_for(wf, opts),
         :ok <- readable(version.graph),
         {:ok, trigger} <- trigger_for(version.graph, opts[:trigger]) do
      now = now()

      attrs = %{
        workflow_uuid: wf.uuid,
        version_uuid: version.uuid,
        status: "queued",
        trigger: trigger,
        title: opts[:title] |> to_title(),
        input: run_input(input),
        dedupe_key: opts[:dedupe_key],
        parent_run_uuid: opts[:parent],
        started_by_uuid: opts[:actor],
        deadline_at: deadline(wf.settings),
        breakpoints: breakpoints(version.graph, opts[:breakpoints]),
        inserted_at: now,
        updated_at: now
      }

      with {:ok, run} <- repo().insert(struct(Run, attrs), on_conflict: :nothing),
           %Run{} <- repo().get(Run, run.uuid) || {:error, :duplicate} do
        event(run, nil, "run_created", opts[:actor], %{"trigger" => trigger})
        admit(wf.uuid)
        {:ok, repo().get!(Run, run.uuid)}
      end
    end
  end

  defp readable(graph),
    do: if(StoredGraph.damaged?(graph), do: {:error, :damaged_graph}, else: :ok)

  defp breakpoints(graph, extra) do
    marked = for n <- Graph.nodes(graph), n["breakpoint"] == true, do: n["id"]
    Enum.uniq(marked ++ List.wrap(extra))
  end

  @doc """
  Sets the nodes a run pauses at: when a step of one of them becomes ready
  on a running run, the run pauses before it runs (`step/2` or `resume/2`
  go on from there).
  """
  def set_breakpoints(run, node_ids, actor \\ nil) do
    transition(run, actor, "breakpoints_set", ["queued", "running", "paused"], fn run ->
      update_run!(run, %{breakpoints: Enum.uniq(Enum.map(node_ids, &to_string/1))})
    end)
  end

  # A title of any shape as text its column takes: one with a NUL, bytes that are
  # not text, or no text form at all would otherwise fail the run's insert on
  # every poll of the trigger that offers it.
  defp to_title(nil), do: nil
  defp to_title(t), do: t |> loose_text() |> json_safe() |> clip(300)

  # A run's input is a map: anything else a trigger offers as its item's data is
  # kept under "value" (the way a node's bare answer is), not refused by the column.
  defp run_input(input) do
    case json_safe(input) do
      %{} = map -> map
      nil -> %{}
      other -> %{"value" => other}
    end
  end

  @doc false
  # Text for a value of any shape: its `to_string/1` form where it has one (a
  # date, a decimal, a number, an atom), else `inspect/1`.
  def loose_text(value) when is_binary(value), do: value

  def loose_text(value) do
    if String.Chars.impl_for(value), do: to_string(value), else: inspect(value)
  rescue
    _ -> inspect(value)
  end

  @doc false
  # At most `max` characters as a `varchar(max)` column counts them: code points,
  # not graphemes (one grapheme can be several).
  def clip(text, max), do: text |> String.codepoints() |> Enum.take(max) |> Enum.join()

  @max_key 300

  @doc false
  # A key as its `varchar(max)` column takes it. A longer one is cut and ends in
  # the hash of the whole: cut alone, two keys that start alike (two long
  # addresses) would be one, and the second item would never run, or would
  # replace the first one's record.
  def fit_key(key, max \\ @max_key) do
    if length(String.codepoints(key)) <= max do
      key
    else
      hash = :sha256 |> :crypto.hash(key) |> Base.encode16(case: :lower)
      clip(key, max - 65) <> "#" <> hash
    end
  end

  # Ten years at most: a date past what the column takes would refuse every run.
  @max_deadline_minutes 5_256_000

  defp deadline(settings) do
    case settings["deadline_minutes"] do
      n when is_integer(n) and n > 0 ->
        NaiveDateTime.add(now(), min(n, @max_deadline_minutes) * 60)

      _ ->
        nil
    end
  end

  @doc "The version a run uses: the given one, the active one, or the draft frozen now."
  def version_for(%Workflow{} = wf, opts) do
    cond do
      opts[:version] ->
        fetch_version(wf, opts[:version])

      opts[:draft] != true and wf.active_version_uuid ->
        fetch_version(wf, wf.active_version_uuid)

      true ->
        freeze(wf, opts[:actor], "test run")
    end
  end

  # A version of another workflow would run its graph with this one's
  # settings: refused.
  defp fetch_version(%Workflow{uuid: wf_uuid}, uuid) do
    case repo().get(Version, uuid) do
      %Version{workflow_uuid: ^wf_uuid} = v -> {:ok, v}
      _ -> {:error, :version_not_found}
    end
  end

  @doc """
  Saves the workflow's draft as a numbered version: a new one, or the newest
  when that is the same (graph, settings, note).
  """
  def freeze(%Workflow{} = wf, actor \\ nil, note \\ nil) do
    with :ok <- readable(wf.graph),
         {:ok, _} <- Graph.validate(wf.graph) do
      insert_version(wf.uuid, %Version{
        workflow_uuid: wf.uuid,
        graph: wf.graph,
        settings: wf.settings,
        note: note,
        created_by_uuid: actor
      })
    end
  end

  defp trigger_for(graph, nil) do
    case Graph.triggers(graph) do
      [t | _] -> {:ok, t["id"]}
      [] -> {:error, :no_trigger}
    end
  end

  defp trigger_for(graph, id) do
    if Enum.any?(Graph.triggers(graph), &(&1["id"] == id)),
      do: {:ok, id},
      else: {:error, {:not_a_trigger, id}}
  end

  @doc "Starts queued runs of the workflow while it has room."
  def admit(workflow_uuid) do
    {:ok, started} =
      repo().transaction(fn ->
        lock_workflow(workflow_uuid)
        wf = repo().get(Workflow, workflow_uuid)
        room = if wf, do: room(wf), else: 0

        if room > 0 do
          from(r in Run,
            where: r.workflow_uuid == ^workflow_uuid and r.status == "queued",
            order_by: [asc: r.inserted_at, asc: r.uuid],
            limit: ^room,
            lock: "FOR UPDATE SKIP LOCKED"
          )
          |> admissible(wf)
          |> repo().all()
          |> Enum.map(&begin_run/1)
        else
          []
        end
      end)

    Enum.each(started, &broadcast_run/1)
    length(started)
  end

  # A workflow that is not on holds the runs that start by themselves (from a
  # trigger, or from another workflow): switched off, and still held when it
  # is archived or taken out of the archive after that. One a person starts
  # still runs: the editor's test and the list's Run are offered while it is
  # off. A workflow never switched on has no such runs to hold.
  defp admissible(query, %Workflow{} = wf) do
    if holds_own_runs?(wf),
      do:
        from(r in query,
          where:
            is_nil(r.dedupe_key) and
              (is_nil(r.parent_run_uuid) or not is_nil(r.started_by_uuid))
        ),
      else: query
  end

  defp holds_own_runs?(%Workflow{status: "active"}), do: false
  defp holds_own_runs?(%Workflow{status: "draft", active_version_uuid: nil}), do: false
  defp holds_own_runs?(%Workflow{}), do: true

  @doc """
  Whether a queued run is held because its workflow is not on (and not for
  want of a free slot): the same rule `admit/1` applies.
  """
  def held?(%Run{status: "queued"} = run, %Workflow{} = wf) do
    holds_own_runs?(wf) and
      (run.dedupe_key != nil or (run.parent_run_uuid != nil and run.started_by_uuid == nil))
  end

  def held?(_run, _workflow), do: false

  # How many queued runs may start now. A run that only waits for a person
  # (`waiting_for_person/1`) holds no slot: its review can take days, and
  # the queue would stand still behind it. When someone answers (or a step
  # of it is retried or passed on), it carries on at once, even over
  # max_concurrency, as a person's retry does: it was admitted once and is
  # not queued again, so a run answered while others still work goes over
  # the limit until they finish. With `"max_waiting"` set (opt-in), admission
  # stops while that many runs wait for a person, so at most max_concurrency
  # + max_waiting runs are going. A run at a Wait (a timer) keeps its slot:
  # it goes on by itself, and "Runs at once" still paces a "Wait, then call
  # the API" workflow.
  defp room(%Workflow{} = wf) do
    {going, waiting} = going_and_waiting(wf.uuid)

    case max_waiting(wf.settings) do
      cap when is_integer(cap) and waiting >= cap -> 0
      _ -> max(max_concurrency(wf.settings) - (going - waiting), 0)
    end
  end

  # One statement, so both counts come from the same snapshot: two would
  # each see the runs as they are then, and a run that ends between them
  # would be subtracted from a count that no longer holds it.
  defp going_and_waiting(workflow_uuid) do
    this = from(r in Run, where: r.workflow_uuid == ^workflow_uuid)

    from(r in this,
      left_join: w in subquery(waiting_for_person(this) |> select([r], %{uuid: r.uuid})),
      on: w.uuid == r.uuid,
      where: r.status in ["running", "paused"],
      select: {count(r.uuid), count(w.uuid)}
    )
    |> repo().one()
  end

  @doc """
  Narrows a query of runs to those that only wait for a person: going
  (running or paused), with a step at "Ask a person" and no other step
  open (none ready, running, or at a Wait's timer). Such a run holds no
  slot in `max_concurrency`.
  """
  def waiting_for_person(query) do
    asking =
      from(s in Step, where: s.status == "waiting" and is_nil(s.wake_at), select: s.run_uuid)

    other_open =
      from(s in Step,
        where:
          s.status in ["ready", "running"] or (s.status == "waiting" and not is_nil(s.wake_at)),
        select: s.run_uuid
      )

    from(r in query,
      where:
        r.status in ["running", "paused"] and r.uuid in subquery(asking) and
          r.uuid not in subquery(other_open)
    )
  end

  @doc "Whether the run only waits for a person (see `waiting_for_person/1`)."
  def waiting_for_person?(%Run{uuid: uuid}),
    do: repo().exists?(waiting_for_person(from(r in Run, where: r.uuid == ^uuid)))

  # A typo'd huge number would otherwise be honored: capped at read time,
  # the way the deadline and the retention days are.
  @max_runs 100

  @doc false
  # The most "Runs at once" allows; the editor saves no more than this.
  def max_runs, do: @max_runs

  defp max_concurrency(%{"max_concurrency" => n}) when is_integer(n) and n > 0,
    do: min(n, @max_runs)

  defp max_concurrency(_), do: 4

  @doc false
  # Not capped: it only ever holds runs back, so a large number is no danger,
  # and a lower one than the person set would hold the queue too early.
  def max_waiting(%{"max_waiting" => n}) when is_integer(n) and n > 0, do: n
  def max_waiting(_), do: nil

  # The workflow's lock, held to the end of the transaction: runs are
  # admitted and versions numbered under it.
  defp lock_workflow(uuid),
    do: repo().query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["pk_automation:" <> uuid])

  defp begin_run(%Run{} = run) do
    run = update_run!(run, %{status: "running", started_at: now()})
    version = repo().get!(Version, run.version_uuid)

    # With no nodes to run it would end as succeeded.
    if StoredGraph.damaged?(version.graph),
      do: fail_run(run, %{"node" => run.trigger, "error" => describe_error(:damaged_graph)}),
      else: start_at_trigger(run, version)
  end

  defp start_at_trigger(run, version) do
    ctx = %{run: run, graph: version.graph, registry: Registry.all()}

    {:ok, step} =
      repo().insert(%Step{
        run_uuid: run.uuid,
        node_id: run.trigger,
        occurrence: "",
        status: "succeeded",
        input: run.input,
        output: run.input,
        ports: ["out"],
        started_at: now_usec(),
        finished_at: now_usec(),
        duration_ms: 0
      })

    emit(ctx, step, [{"out", run.input}])
    finish_if_done(ctx)
    run
  end

  # ── public: operating ───────────────────────────────────────────────

  @doc "Holds the run: steps that become ready wait for `resume/2` or `step/2`."
  def pause(run, actor \\ nil) do
    transition(run, actor, "paused", ["running"], fn run ->
      update_run!(run, %{status: "paused"})
    end)
  end

  @doc "Releases a paused run."
  def resume(run, actor \\ nil) do
    transition(run, actor, "resumed", ["paused"], fn run ->
      run = update_run!(run, %{status: "running", stepping: false})
      enqueue_ready(run)
      run
    end)
  end

  @doc "On a paused run: releases the oldest ready (or due waiting) step, only that one."
  def step(run, actor \\ nil) do
    transition(run, actor, "stepped", ["paused"], fn run ->
      run = update_run!(run, %{stepping: true})

      case next_ready(run) do
        nil -> :ok
        step -> enqueue(step, force: true)
      end

      run
    end)
  end

  @doc "Stops the run: waiting and ready steps are cancelled; running ones finish unseen."
  def cancel(run, actor \\ nil) do
    transition(run, actor, "cancelled", ["queued", "running", "paused"], fn run ->
      cancel_open_steps(run)
      update_run!(run, %{status: "cancelled", finished_at: now(), current_nodes: []})
    end)
    |> tap(fn
      {:ok, run} -> admit(run.workflow_uuid)
      _ -> :ok
    end)
  end

  defp transition(run_or_uuid, actor, kind, from_statuses, fun) do
    result =
      repo().transaction(fn ->
        run = lock_run(run_or_uuid)

        cond do
          run == nil -> repo().rollback(:not_found)
          run.status not in from_statuses -> repo().rollback({:not_allowed, run.status})
          true -> :ok
        end

        run = fun.(run)
        event(run, nil, kind, actor, %{})
        run
      end)

    with {:ok, run} <- result do
      broadcast_run(run)
      {:ok, run}
    end
  end

  @doc """
  Runs a step again: a failed one (the run goes back to running), or a
  finished one to see a new answer — that starts a *new run* from this
  step's input (`rerun_from/3`), leaving this run as it was. Options:
  `override:` settings for the retry.
  """
  def retry_step(step_or_uuid, actor \\ nil, opts \\ []) do
    step_action(step_or_uuid, actor, "step_retried", fn run, step ->
      unless step.status in ["failed", "ready", "waiting"],
        do: repo().rollback({:not_allowed, step.status})

      refuse_error_routed(step)

      step =
        update_step!(step, %{
          status: "ready",
          error: nil,
          override: opts[:override] || step.override,
          lease_until: nil,
          # A retried wait keeps no timer: the old wake time (and the job
          # scheduled for it) must not release this step early.
          wake_at: nil,
          # Its first end is no answer: left set, a failure of another branch
          # before it runs again would make it look like one that answered
          # late (`reopen/1`), and its branch would be lost.
          finished_at: nil
        })

      run = reopen(run)
      if run.status == "running", do: enqueue(step)
      {run, step}
    end)
  end

  @doc """
  Skips a step that has not finished. `pass: true` hands the item on
  unchanged on the node's first output (as if it ran and changed nothing);
  otherwise the item stops here (dead on every output).
  """
  def skip_step(step_or_uuid, actor \\ nil, opts \\ []) do
    step_action(step_or_uuid, actor, "step_skipped", fn run, step ->
      unless step.status in ["ready", "waiting", "failed"],
        do: repo().rollback({:not_allowed, step.status})

      refuse_error_routed(step)
      ctx = context(run)
      spec = spec_of(ctx, step.node_id)
      first = spec && List.first(spec.outputs)

      {emissions, ports} =
        if opts[:pass] && first, do: {[{first, step.input}], [first]}, else: {[], []}

      step =
        update_step!(step, %{
          status: "skipped",
          ports: ports,
          output: if(opts[:pass], do: step.input),
          finished_at: now_usec()
        })

      run = reopen(run)
      emit(%{ctx | run: run}, step, emissions)
      finish_if_done(%{ctx | run: run})
      {repo().get!(Run, run.uuid), step}
    end)
  end

  @doc "Whether the step failed and its failure went on along the error output."
  def error_routed?(%Step{status: "failed", ports: ports}), do: "error" in (ports || [])
  def error_routed?(%Step{}), do: false

  # A failure already sent on along its error output has moved the run on:
  # the other outputs were told "nothing comes", so running or skipping it in
  # place would change nothing below it, or leave both branches. Run again
  # from it (a new run) instead.
  defp refuse_error_routed(step) do
    if error_routed?(step), do: repo().rollback({:not_allowed, :error_routed})
  end

  @doc """
  Changes a step that has not run yet (or failed): `override:` (settings
  for this step only, over the node's) and/or `input:` (the item it gets).
  """
  def edit_step(step_or_uuid, changes, actor \\ nil) do
    step_action(step_or_uuid, actor, "step_edited", fn run, step ->
      unless step.status in ["ready", "waiting", "failed"],
        do: repo().rollback({:not_allowed, step.status})

      attrs =
        %{}
        |> put_if(:override, changes[:override] && json_safe(changes[:override]))
        |> put_if(:input, changes[:input] && json_safe(changes[:input]))

      {run, update_step!(step, attrs)}
    end)
  end

  @doc ~s(Answers a step waiting for a person: `port` is `"approved"` or `"rejected"`.)
  def decide(step_or_uuid, port, actor \\ nil, note \\ nil)
      when port in ["approved", "rejected"] do
    step_action(step_or_uuid, actor, "decided", fn run, step ->
      unless step.status == "waiting" and step.wake_at == nil,
        do: repo().rollback({:not_allowed, step.status})

      output =
        Map.put(step.input, "decision", %{
          "answer" => port,
          "note" => json_safe(note),
          "by" => actor
        })

      step =
        update_step!(step, %{
          status: "succeeded",
          output: output,
          ports: [port],
          finished_at: now_usec()
        })

      ctx = context(run)
      emit(ctx, step, [{port, output}])
      finish_if_done(ctx)
      {repo().get!(Run, run.uuid), step}
    end)
  end

  defp step_action(step_or_uuid, actor, kind, fun) do
    step_uuid = if is_binary(step_or_uuid), do: step_or_uuid, else: step_or_uuid.uuid

    result = repo().transaction(fn -> locked_step_action(step_uuid, actor, kind, fun) end)

    with {:ok, {run, step}} <- result do
      broadcast_run(run)
      broadcast_step(step)
      if frees_slot?(run), do: admit(run.workflow_uuid)
      {:ok, step}
    end
  end

  defp locked_step_action(step_uuid, actor, kind, fun) do
    with %Step{} = s <- repo().get(Step, step_uuid),
         %Run{} = run <- lock_run(s.run_uuid),
         %Step{} = step <- lock_step(step_uuid) do
      if run.status in ["cancelled", "succeeded"],
        do: repo().rollback({:not_allowed, run.status})

      # With no graph the item would be sent nowhere and the run would end as
      # a success: the person's action waits until the version is repaired.
      if damaged_version?(run), do: repo().rollback(:damaged_graph)

      {run, step} = fun.(run, step)
      event(run, step, kind, actor, %{"node" => step.node_id})
      {run, step}
    else
      nil -> repo().rollback(:not_found)
    end
  end

  defp damaged_version?(%Run{version_uuid: uuid}) do
    case repo().one(from(v in Version, where: v.uuid == ^uuid, select: %{graph: v.graph})) do
      %{graph: graph} -> StoredGraph.damaged?(graph)
      nil -> false
    end
  end

  @doc """
  Starts a new run that begins at `node_id` with `input` (the item as it
  reached that node, possibly edited), on the run's version or `version:`.
  Nodes before it do not run again. For "what would a different model say":
  `override:` changes that node's settings in the new run.

  Pass `actor:` (the person's uuid) when a person asked for it. A re-run
  without one looks like a run started by another run: while its workflow is
  not on (switched off, back to draft or archived after being on) it is
  held in the queue like those, until the workflow is on again, or until
  the run it was made from is deleted by retention (`parent_run_uuid` is
  then cleared, and a run with no parent is admitted like one a person
  started).
  """
  def rerun_from(%Run{} = run, node_id, opts \\ []) do
    step =
      opts[:input] ||
        repo().one(
          from(s in Step,
            where: s.run_uuid == ^run.uuid and s.node_id == ^node_id,
            order_by: [asc: s.occurrence],
            limit: 1,
            select: s.input
          )
        ) || run.input

    wf = repo().get!(Workflow, run.workflow_uuid)
    base = repo().get(Version, opts[:version] || run.version_uuid)
    # A version of another workflow is no base for a re-run of this one.
    base = if base && base.workflow_uuid == run.workflow_uuid, do: base

    with :ok <- rerun_allowed(base, node_id),
         {:ok, version} <- fork_version(run, node_id, opts) do
      start_run(wf, step,
        version: version.uuid,
        title: run.title,
        parent: run.uuid,
        actor: opts[:actor]
      )
    end
  end

  # A node of the version, not a trigger, and not inside a "For each" (its
  # Collect would wait for items that never come): run again from the
  # For each instead.
  defp rerun_allowed(nil, _node_id), do: {:error, :version_not_found}

  defp rerun_allowed(%Version{graph: graph}, node_id) do
    cond do
      StoredGraph.damaged?(graph) -> {:error, :damaged_graph}
      Graph.node(graph, node_id) == nil -> {:error, :no_such_node}
      Enum.any?(Graph.triggers(graph), &(&1["id"] == node_id)) -> {:error, :is_trigger}
      Graph.inside_loop?(graph, node_id) -> {:error, :inside_loop}
      Graph.node(graph, node_id)["type"] == "automation.collect" -> {:error, :inside_loop}
      true -> :ok
    end
  end

  # A version whose trigger feeds `node_id` directly: the graph from that
  # node on, with a manual trigger in front.
  defp fork_version(run, node_id, opts) do
    base = repo().get!(Version, opts[:version] || run.version_uuid)
    graph = base.graph

    keep = reachable(graph, node_id)

    nodes =
      graph
      |> Graph.nodes()
      |> Enum.filter(&(&1["id"] in keep))
      |> Enum.map(fn n ->
        if n["id"] == node_id and is_map(opts[:override]),
          do: Map.update(n, "settings", opts[:override], &Map.merge(&1 || %{}, opts[:override])),
          else: n
      end)

    edges = Enum.filter(Graph.edges(graph), &(&1["from"] in keep and &1["to"] in keep))
    start_id = Graph.new_id(graph, "rerun")

    start = %{
      "id" => start_id,
      "type" => "automation.manual",
      "name" => "Re-run from #{node_id}",
      "settings" => %{},
      "position" => %{"x" => 0, "y" => 0}
    }

    edge = %{
      "id" => "#{start_id}_e",
      "from" => start_id,
      "from_port" => "out",
      "to" => node_id,
      "to_port" => "in"
    }

    insert_version(run.workflow_uuid, %Version{
      workflow_uuid: run.workflow_uuid,
      graph: %{"nodes" => [start | nodes], "edges" => [edge | edges]},
      settings: base.settings,
      note: "re-run from #{node_id} of run #{run.uuid}"
    })
  end

  # The next number, taken under the workflow's lock so two versions made at
  # once don't collide on the unique index.
  # A version the same as the newest (graph, settings and note: a test run
  # of an unchanged draft, the same re-run fork again) is that version, not
  # a new row: every test run used to add one.
  defp insert_version(workflow_uuid, %Version{} = v) do
    repo().transaction(fn ->
      lock_workflow(workflow_uuid)

      latest =
        repo().one(
          from(x in Version,
            where: x.workflow_uuid == ^workflow_uuid,
            order_by: [desc: x.number],
            limit: 1
          )
        )

      if latest && same_version?(latest, v),
        do: latest,
        else: insert_numbered(v, next_number(latest))
    end)
  end

  defp next_number(nil), do: 1
  defp next_number(%Version{number: n}), do: n + 1

  # The workflow can be deleted under an open editor: its foreign key then
  # refuses the version, which is the workflow being gone.
  defp insert_numbered(v, number) do
    changeset =
      %{v | number: number}
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.foreign_key_constraint(:workflow_uuid,
        name: :phoenix_kit_automation_versions_workflow_uuid_fkey
      )

    case repo().insert(changeset) do
      {:ok, v} -> v
      {:error, %{errors: [workflow_uuid: _]}} -> repo().rollback(:not_found)
      {:error, e} -> repo().rollback(e)
    end
  end

  defp same_version?(%Version{} = a, %Version{} = b),
    do:
      a.graph == json_roundtrip(b.graph) and a.settings == json_roundtrip(b.settings) and
        a.note == b.note

  # What a map reads back as from jsonb (keys as text), so a graph made in
  # code compares with the stored one.
  defp json_roundtrip(nil), do: nil
  defp json_roundtrip(map), do: map |> JSON.encode!() |> JSON.decode!()

  defp reachable(graph, id, seen \\ MapSet.new()) do
    if MapSet.member?(seen, id) do
      seen
    else
      graph
      |> Graph.outgoing(id)
      |> Enum.reduce(MapSet.put(seen, id), &reachable(graph, &1["to"], &2))
    end
  end

  @doc false
  # How many runs in a row started one another by themselves, up from this
  # one ("Run a workflow"; a run a person started begins a new count), and
  # whether that is as deep as it may go.
  def too_deep?(run_uuid, depth \\ 0)
  def too_deep?(_run_uuid, depth) when depth >= @max_depth, do: true
  def too_deep?(nil, _depth), do: false

  def too_deep?(run_uuid, depth) do
    parent =
      repo().one(
        from(r in Run,
          where: r.uuid == ^run_uuid and is_nil(r.started_by_uuid),
          select: r.parent_run_uuid
        )
      )

    parent != nil and too_deep?(parent, depth + 1)
  end

  # ── executing a step (called by the worker) ─────────────────────────

  @doc false
  # Claims and runs one step. `force: true` lets "Step" run it on a paused run.
  def execute(step_uuid, opts \\ []) do
    case claim(step_uuid, opts[:force] == true) do
      {:run, ctx, step, spec} ->
        broadcast_step(step)
        broadcast_run(ctx.run)
        result = call_node(ctx, step, spec)
        complete(step, result)

      {:wake, step} ->
        complete(step, {:ok, :__resume__})

      other ->
        other
    end
  end

  defp claim(step_uuid, force?) do
    repo().transaction(fn -> locked_claim(step_uuid, force?) end)
    |> case do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp locked_claim(step_uuid, force?) do
    with %Step{} = s <- repo().get(Step, step_uuid),
         %Run{} = run <- lock_run(s.run_uuid),
         %Step{} = step <- lock_step(step_uuid) do
      cond do
        not runnable?(run, force?) -> :held
        wake_due?(step) -> {:wake, step}
        step.status != "ready" -> :not_ready
        true -> start_step(run, step)
      end
    else
      nil -> :not_found
    end
  end

  defp runnable?(run, force?), do: run.status == "running" or (run.status == "paused" and force?)

  defp wake_due?(step) do
    step.status == "waiting" and step.wake_at != nil and
      NaiveDateTime.compare(step.wake_at, now()) != :gt
  end

  defp start_step(run, step) do
    ctx = context(run)
    spec = spec_of(ctx, step.node_id)
    timeout = (spec && spec.timeout) || 120_000

    step =
      update_step!(step, %{
        status: "running",
        attempt: step.attempt + 1,
        fence: step.fence + 1,
        lease_until: NaiveDateTime.add(now(), div(timeout, 1000) + 60),
        started_at: now_usec(),
        error: nil
      })

    run = refresh_current(run)
    {:run, %{ctx | run: run}, step, spec}
  end

  defp call_node(ctx, step, spec) do
    node = Graph.node(ctx.graph, step.node_id)

    cond do
      spec == nil ->
        {:error, {:fatal, :unknown_node_type}}

      node["disabled"] == true ->
        {:ok, List.first(spec.outputs), :__passthrough__}

      true ->
        scope = Template.scope(step.input, run_info(ctx.run))

        configured = node |> Graph.settings(spec) |> Map.merge(step.override || %{})
        settings = Graph.resolve(configured, scope)

        node_ctx = %{
          run_uuid: ctx.run.uuid,
          workflow_uuid: ctx.run.workflow_uuid,
          step_uuid: step.uuid,
          node_id: step.node_id,
          attempt: step.attempt,
          occurrence: step.occurrence,
          cost_tag: "automation:" <> ctx.run.uuid,
          # The engine takes a failed step's cost: a node may answer
          # `{:error, reason, %{cost: cost}}` (`PhoenixKitAutomation.Node`).
          error_cost: true,
          budget: budget(ctx.settings),
          budget_left: budget_left(ctx.run, ctx.settings),
          resumed: false,
          scope: scope,
          # The settings as written, before the item filled them in: a node
          # can tell "left empty" from "came out empty".
          configured: configured,
          # The node's own settings as saved, without the fields' defaults:
          # a node can tell a setting never saved from one at its default.
          stored: node["settings"] || %{},
          run_started_at: run_started_at(ctx.run)
        }

        Process.put({__MODULE__, :resolved_settings}, settings)

        Node.isolated(spec, node_ctx, spec.timeout, fn ->
          Node.call(spec, step.input, settings, node_ctx)
        end)
    end
  end

  defp run_started_at(%Run{started_at: %NaiveDateTime{} = at}),
    do: DateTime.from_naive!(NaiveDateTime.truncate(at, :second), "Etc/UTC")

  defp run_started_at(_run), do: nil

  defp complete(%Step{} = claimed, result) do
    resolved = Process.delete({__MODULE__, :resolved_settings})

    tx =
      repo().transaction(fn ->
        with %Run{} = run <- lock_run(claimed.run_uuid),
             %Step{} = step <- lock_step(claimed.uuid) do
          complete_locked(run, step, claimed, result, resolved)
        else
          # The run or the step was deleted while the node ran (retention):
          # there is nothing left to complete.
          _ -> :stale
        end
      end)

    case tx do
      {:ok, {:done, run, step}} ->
        broadcast_step(step)
        broadcast_run(run)
        if frees_slot?(run), do: admit(run.workflow_uuid)
        {:ok, step}

      {:ok, other} ->
        other

      {:error, reason} ->
        Logger.error(
          "[Automation] completing step #{claimed.uuid} failed: #{Log.kind_of(reason)}"
        )

        {:error, reason}
    end
  end

  # The completion under both rows locked: a stale claim writes nothing, a
  # finished run records the late answer, a live one applies it.
  defp complete_locked(run, step, claimed, result, resolved) do
    cond do
      step.fence != claimed.fence -> :stale
      step.status not in ["running", "waiting"] -> :stale
      Run.finished?(run) -> record_late(context(run), step, result, resolved)
      true -> apply_result(context(run), step, result, resolved)
    end
  end

  # A run that ended, or that now only waits for a person (this step, or
  # one on another branch), frees its slot: the queue moves at once rather
  # than at the next tick.
  defp frees_slot?(run), do: Run.finished?(run) or waiting_for_person?(run)

  # A step that answered after its run ended (another branch failed it, or
  # it was cancelled) did its work: it is stored as cancelled with
  # `finished_at` set and its output and port, so a person who carries the
  # run on (`reopen/1`) sends its item on instead of running it again (an
  # HTTP POST, a paid AI call). What it cost is the run's. One that ended
  # without an answer (an error, a wait, a list to split) has nothing to send
  # on: `finished_at` stays empty, so it runs again with the run, as an error
  # would have been tried again. Left stopped, its branch would be lost and
  # the run would still end as succeeded.
  defp record_late(ctx, step, result, resolved) do
    spec = spec_of(ctx, step.node_id)
    node = Graph.node(ctx.graph, step.node_id)

    base = %{status: "cancelled", settings: json_safe(resolved), lease_until: nil}

    case spec && normalize(result, spec) do
      {:emit, port, value, cost} ->
        update_step!(
          step,
          Map.merge(base, %{
            output: json_safe(place(step.input, value, spec, node, resolved)),
            ports: [port],
            cost: add_step_cost(step, cost || Decimal.new(0)),
            finished_at: now_usec()
          })
        )

        add_cost(ctx.run, cost)

      {:error, reason} ->
        update_step!(step, Map.put(base, :error, step_error(ctx, step, reason)))

      {:error, reason, cost} ->
        update_step!(
          step,
          Map.merge(base, %{error: step_error(ctx, step, reason), cost: add_step_cost(step, cost)})
        )

        add_cost(ctx.run, cost)

      _ ->
        update_step!(step, base)
    end

    :late
  end

  defp apply_result(ctx, step, result, resolved) do
    spec = spec_of(ctx, step.node_id)
    node = Graph.node(ctx.graph, step.node_id)
    started = step.started_at || now_usec()
    duration = NaiveDateTime.diff(now_usec(), started, :millisecond)
    base = %{duration_ms: duration}
    # A timer that woke resolved nothing now: what it ran with stays.
    base = if resolved, do: Map.put(base, :settings, json_safe(resolved)), else: base

    case normalize(over_graph(ctx, result), spec) do
      {:emit, port, value, cost} ->
        output = place(step.input, value, spec, node, resolved)

        step =
          update_step!(
            step,
            Map.merge(base, %{
              status: "succeeded",
              output: output,
              ports: [port],
              cost: add_step_cost(step, cost || Decimal.new(0)),
              finished_at: now_usec()
            })
          )

        run = add_cost(ctx.run, cost)
        ctx = %{ctx | run: run}
        emit(ctx, step, [{port, output}])
        after_step(ctx, step)

      {:split, items, dropped} ->
        output = split_output(items, dropped)

        step =
          update_step!(
            step,
            Map.merge(base, %{
              status: "succeeded",
              output: output,
              ports: ["item"],
              finished_at: now_usec()
            })
          )

        emit_split(ctx, step, items, resolved)
        after_step(ctx, step)

      {:wait, until} ->
        step =
          update_step!(
            step,
            Map.merge(base, %{status: "waiting", wake_at: until, lease_until: nil})
          )

        if until, do: enqueue(step, scheduled_at: until)
        after_step(ctx, step)

      error ->
        fail_result(ctx, step, spec, error, base)
    end
  end

  # Elements left out by the node's limit: said on the step, not lost unseen.
  defp split_output(items, 0), do: %{"count" => length(items)}
  defp split_output(items, dropped), do: %{"count" => length(items), "dropped" => dropped}

  defp fail_result(ctx, step, spec, {:error, reason}, base),
    do: fail(ctx, step, spec, reason, base)

  # Failed, and billed all the same (a paid answer the node could not use):
  # the cost is the step's (summed over its attempts) and the run's.
  defp fail_result(ctx, step, spec, {:error, reason, cost}, base) do
    run = add_cost(ctx.run, cost)
    fail(%{ctx | run: run}, step, spec, reason, Map.put(base, :cost, add_step_cost(step, cost)))
  end

  defp add_step_cost(%Step{cost: %Decimal{} = spent}, cost), do: Decimal.add(spent, cost)
  defp add_step_cost(_step, cost), do: cost

  # Over a graph that cannot be read a node has no kind, and nothing to send
  # its answer to.
  defp over_graph(ctx, result),
    do: if(StoredGraph.damaged?(ctx.graph), do: {:error, {:fatal, :damaged_graph}}, else: result)

  defp after_step(ctx, step) do
    run = refresh_current(ctx.run)
    ctx = %{ctx | run: run}
    run = check_budget(ctx) || finish_if_done(ctx) || run
    {:done, run, step}
  end

  defp normalize({:ok, :__resume__}, %Node{outputs: [first | _]}),
    do: {:emit, first, :__resume__, nil}

  defp normalize({:ok, port, :__passthrough__}, _spec), do: {:emit, port, :__passthrough__, nil}
  defp normalize({:ok, value}, %Node{outputs: [first | _]}), do: {:emit, first, value, nil}

  # `{:ok, result, meta}`: meta is a map of atom keys among :cost and :port
  # (a result map on a named port is `{:ok, "port", result}`).
  defp normalize({:ok, value, %{} = meta}, %Node{outputs: [first | _]} = spec)
       when map_size(meta) > 0 and not is_struct(meta) do
    if Enum.all?(Map.keys(meta), &(&1 in [:cost, :port])) do
      port = to_string(meta[:port] || first)

      if port in spec.outputs,
        do: {:emit, port, value, meta[:cost] |> to_decimal() |> finite()},
        else: {:error, {:fatal, {:unknown_port, port}}}
    else
      normalize_port(value, meta, spec)
    end
  end

  defp normalize({:ok, port, value}, %Node{} = spec) when is_binary(port),
    do: normalize_port(port, value, spec)

  defp normalize({:split, items}, _spec) when is_list(items), do: {:split, items, 0}

  defp normalize({:split, items, %{dropped: n}}, _spec) when is_list(items) and is_integer(n),
    do: {:split, items, max(n, 0)}

  defp normalize({:split, items, %{}}, _spec) when is_list(items), do: {:split, items, 0}
  defp normalize({:wait, :decision}, _spec), do: {:wait, nil}

  defp normalize({:wait, %DateTime{} = dt}, _spec),
    do: {:wait, dt |> DateTime.to_naive() |> NaiveDateTime.truncate(:second)}

  defp normalize({:wait, %NaiveDateTime{} = dt}, _spec),
    do: {:wait, NaiveDateTime.truncate(dt, :second)}

  defp normalize({:error, reason}, _spec), do: {:error, reason}

  # A failure that cost money: `{:error, reason, %{cost: cost}}`. A cost
  # nobody knows (nil, as a success may have) leaves a plain failure.
  # Anything else in the map (or a cost that is not a number) is not this
  # contract: a bad return, as any other shape is.
  defp normalize({:error, reason, %{cost: nil} = meta}, _spec) when map_size(meta) == 1,
    do: {:error, reason}

  defp normalize({:error, reason, %{cost: cost} = meta} = result, spec)
       when map_size(meta) == 1 do
    case cost |> to_decimal() |> finite() do
      %Decimal{} = cost -> {:error, reason, cost}
      _ -> normalize({:bad_error_cost, result}, spec)
    end
  end

  # Only the kind of what it answered is kept: it can be an item's contents.
  defp normalize(other, _spec),
    do: {:error, {:fatal, {:bad_return, {__MODULE__, Log.kind_of(other)}}}}

  defp normalize_port(port, value, spec) when is_binary(port) do
    if port in spec.outputs,
      do: {:emit, port, value, nil},
      else: {:error, {:fatal, {:unknown_port, port}}}
  end

  defp normalize_port(port, _value, _spec),
    do: {:error, {:fatal, {:unknown_port, Log.kind_of(port)}}}

  # The item that leaves the node.
  defp place(input, :__resume__, _spec, _node, _settings), do: input
  defp place(input, :__passthrough__, _spec, _node, _settings), do: input
  defp place(_input, value, %Node{output: :replace}, _node, _settings), do: as_item(value)

  defp place(input, value, _spec, node, settings) do
    key =
      case settings && settings["output_key"] do
        k when is_binary(k) and k != "" -> k
        _ -> node["id"]
      end

    Map.put(input, key, json_safe(value))
  end

  defp as_item(%{} = map) when not is_struct(map), do: json_safe(map)
  defp as_item(other), do: %{"value" => json_safe(other)}

  defp fail(ctx, step, spec, reason, base) do
    retry? = attempts_left?(step, spec, reason)
    # A failed attempt can cost, so the budget may be spent before the step is
    # done: another attempt would only spend more.
    over_budget? = over_budget?(ctx)
    error = step_error(ctx, step, reason)

    cond do
      retry? and not over_budget? ->
        step =
          update_step!(step, Map.merge(base, %{status: "ready", error: error, lease_until: nil}))

        if ctx.run.status == "running",
          do: enqueue(step, scheduled_at: NaiveDateTime.add(now(), backoff(step.attempt)))

        {:done, ctx.run, step}

      error_port_wired?(ctx.graph, step.node_id) ->
        payload = Map.put(step.input, "error", error)

        step =
          update_step!(
            step,
            Map.merge(base, %{
              status: "failed",
              error: error,
              ports: ["error"],
              output: payload,
              finished_at: now_usec()
            })
          )

        emit(ctx, step, [{"error", payload}])
        after_step(ctx, step)

      true ->
        step =
          update_step!(
            step,
            Map.merge(base, %{status: "failed", error: error, finished_at: now_usec()})
          )

        {:done, fail_run_at(ctx, step, error, retry?), step}
    end
  end

  # Stopped by the budget with attempts left, the run says so; the step keeps
  # its own reason.
  defp fail_run_at(ctx, _step, _error, true), do: check_budget(ctx)

  defp fail_run_at(ctx, step, error, false),
    do: fail_run(ctx.run, %{"node" => step.node_id, "error" => error})

  defp attempts_left?(_step, _spec, {:fatal, _}), do: false
  defp attempts_left?(step, spec, _reason), do: step.attempt < ((spec && spec.max_attempts) || 1)

  defp backoff(attempt), do: min(5 * attempt * attempt, 300)

  defp error_port_wired?(graph, node_id),
    do: Enum.any?(Graph.outgoing(graph, node_id), &(&1["from_port"] == "error"))

  defp fail_run(run, error) do
    cancel_open_steps(run)
    event(run, nil, "run_failed", nil, error)
    rearm = rearm(run)

    update_run!(
      run,
      Map.merge(%{status: "failed", error: error, finished_at: now(), current_nodes: []}, rearm)
    )
  end

  # "Try failed items again": the item's trigger key is freed (its inbox
  # row deleted, the run's dedupe key cleared), so the trigger can start it
  # again when it offers the item next — up to `@max_item_failures` failed
  # runs of one item. An item that fails the same way every time (an input
  # no model takes, more than the run's budget) would otherwise start, pay
  # for its first steps and fail again on every poll of a trigger that
  # offers it again. The failed runs are counted while they are kept: a
  # failed run deleted by "Keep finished runs for" no longer counts, so an
  # item failing less often than that keeps being tried (the settings say so).
  @max_item_failures 3

  defp rearm(%Run{dedupe_key: key, workflow_uuid: wf_uuid} = run) when is_binary(key) do
    settings = workflow_settings(run)

    if is_map(settings) and settings["retry_failed_items"] == true and
         earlier_failures(run, key) < @max_item_failures - 1 do
      repo().delete_all(
        from(i in "phoenix_kit_automation_trigger_inbox",
          where: i.workflow_uuid == type(^wf_uuid, Ecto.UUID) and i.source_key == ^key
        ),
        prefix: Application.get_env(:phoenix_kit, :prefix)
      )

      # The key is kept, marked, so a person's retry of this run can take
      # it back (and is refused if the item started again meanwhile).
      %{dedupe_key: "failed:" <> run_tag(run) <> ":" <> key}
    else
      %{}
    end
  end

  defp rearm(_run), do: %{}

  # Failed runs of the item before this one: their keys were marked
  # `failed:<12 characters of the run>:<key>` when they were freed.
  defp earlier_failures(%Run{workflow_uuid: wf_uuid, uuid: uuid}, key) do
    pattern = "failed:" <> String.duplicate("_", 12) <> ":" <> like_escape(key)

    repo().aggregate(
      from(r in Run,
        where:
          r.workflow_uuid == ^wf_uuid and r.uuid != ^uuid and
            fragment("? LIKE ? ESCAPE '\\'", r.dedupe_key, ^pattern)
      ),
      :count
    )
  end

  defp like_escape(text), do: String.replace(text, ~r/[\\%_]/, "\\\\\\0")

  # The random end of the UUIDv7. Its start is the time, the same for every
  # run made within about a minute, and the marked key must be unique.
  defp run_tag(%Run{uuid: uuid}), do: String.slice(uuid, -12, 12)

  # A run whose item was freed for the trigger ("Try failed items again")
  # takes its key back before it goes on; if the trigger already started
  # the item again, the retry is refused (the newer run is the item's).
  # Only this run's own mark (`failed:<run_tag>:`) is taken off: an item's own
  # key may start with "failed:" too, and splitting that would crash the retry
  # or hand the run another item's key.
  defp reclaim_key(%Run{dedupe_key: key} = run) do
    mark = "failed:" <> run_tag(run) <> ":"

    if is_binary(key) and String.starts_with?(key, mark),
      do: reclaim_marked_key(run, String.replace_prefix(key, mark, "")),
      else: run
  end

  defp reclaim_marked_key(run, key) do
    inbox =
      repo().insert_all(
        "phoenix_kit_automation_trigger_inbox",
        [%{workflow_uuid: Ecto.UUID.dump!(run.workflow_uuid), source_key: key}],
        on_conflict: :nothing,
        prefix: Application.get_env(:phoenix_kit, :prefix)
      )

    taken? =
      repo().exists?(
        from(r in Run,
          where:
            r.workflow_uuid == ^run.workflow_uuid and r.dedupe_key == ^key and r.uuid != ^run.uuid
        )
      )

    case inbox do
      {1, _} when not taken? -> update_run!(run, %{dedupe_key: key})
      _ -> repo().rollback({:not_allowed, :item_started_again})
    end
  end

  # A failed run that a person carries on (retry, skip): back to running, and
  # the steps its failure cancelled without an answer are ready again, so no
  # branch is lost. (In a failed run every cancelled step was cancelled by
  # the failure: a cancelled run can't be carried on.) A step that was
  # running then and answered late (`finished_at` set) is never run again:
  # its stored answer goes on along its port, once; one stored without its
  # port (before ports were kept) stays stopped, and the run's log says so. A
  # person's retry is admitted at once, even over the workflow's
  # max_concurrency.
  defp reopen(%Run{status: "failed"} = run) do
    run = reclaim_key(run)

    {_, revived} =
      from(s in Step,
        where: s.run_uuid == ^run.uuid and s.status == "cancelled" and is_nil(s.finished_at),
        select: s
      )
      |> repo().update_all(set: [status: "ready", updated_at: now_usec()])

    run =
      update_run!(run, %{
        status: "running",
        error: nil,
        finished_at: nil,
        deadline_at: renewed_deadline(run)
      })

    Enum.each(revived, &enqueue/1)
    carry_late_steps(run)
    run
  end

  defp reopen(run), do: run

  defp carry_late_step(ctx, run, %Step{ports: [port], output: %{} = output} = step) do
    step = update_step!(step, %{status: "succeeded"})
    event(run, step, "late_result_carried", nil, %{"node" => step.node_id, "port" => port})
    emit(ctx, step, [{port, output}])
  end

  # Told once: a run carried on again does not log it again.
  defp carry_late_step(_ctx, run, step) do
    told? =
      repo().exists?(
        from(e in Event, where: e.step_uuid == ^step.uuid and e.kind == "late_result_left")
      )

    unless told?, do: event(run, step, "late_result_left", nil, %{"node" => step.node_id})
  end

  defp carry_late_steps(run) do
    late =
      repo().all(
        from(s in Step,
          where:
            s.run_uuid == ^run.uuid and s.status == "cancelled" and not is_nil(s.finished_at),
          order_by: [asc: s.finished_at]
        )
      )

    if late != [] do
      ctx = context(run)
      Enum.each(late, &carry_late_step(ctx, run, &1))
    end
  end

  # A deadline that passed while the run lay failed starts over; otherwise
  # the next tick would fail the run a person just carried on.
  defp renewed_deadline(%Run{deadline_at: %NaiveDateTime{} = at} = run) do
    if NaiveDateTime.compare(at, now()) == :gt,
      do: at,
      else: deadline(workflow_settings(run) || %{})
  end

  defp renewed_deadline(_run), do: nil

  defp cancel_open_steps(run) do
    from(s in Step, where: s.run_uuid == ^run.uuid and s.status in ["ready", "waiting"])
    |> repo().update_all(set: [status: "cancelled", updated_at: now_usec()])
  end

  # What the step stores; a reason with no words of its own goes to the log,
  # and so does the kind of an answer that was no result.
  defp step_error(ctx, step, reason) do
    error = describe_error(reason)

    case reason do
      {:fatal, {:bad_return, {__MODULE__, returned}}} ->
        Log.failure("#{step_place(ctx, step)}, which returned #{returned},", reason)

      _ ->
        if error["message"] == @unexplained, do: Log.failure(step_place(ctx, step), reason)
    end

    error
  end

  defp step_place(ctx, step) do
    node = Graph.node(ctx.graph, step.node_id)

    "step #{step.uuid} of run #{step.run_uuid} of workflow " <>
      "#{ctx.run.workflow_uuid} (node type #{node["type"]})"
  end

  @doc false
  # The words of a reason, for a log, on one line; nil when it has none, or they
  # would be an item's value.
  def log_words(reason) do
    case describe_error(reason)["message"] do
      @unexplained -> nil
      "Not a list: " <> _ -> nil
      words -> words |> masked() |> String.replace(~r/[[:cntrl:]\s]+/u, " ")
    end
  end

  # `error_message/1` cuts most texts at 500 already, so one that long may end
  # inside an address.
  defp masked(words) do
    if String.length(words) >= 500,
      do: words |> String.slice(0, 500) |> Redact.cut_text(),
      else: Redact.settings(words)
  end

  @doc false
  # What a step stores for a reason that has no words of its own.
  def unexplained, do: @unexplained

  @doc false
  def describe_error({:fatal, reason}), do: describe_error(reason)
  def describe_error(:timeout), do: %{"kind" => "timeout", "message" => "The node took too long"}

  def describe_error({:raised, text}) when is_binary(text),
    do: %{"kind" => "raised", "message" => Crash.clean(text)}

  # The texts come from nodes and may be anything. One the database refuses would
  # leave the step running, and the node would be called again for nothing.
  def describe_error(reason) do
    %{
      "kind" => reason |> error_kind() |> to_string(),
      "message" => reason |> error_message() |> Crash.clean()
    }
  end

  defp error_kind(a) when is_atom(a), do: a
  defp error_kind({a, _}) when is_atom(a), do: a
  defp error_kind(_), do: :error

  defp error_message({:fatal, reason}), do: error_message(reason)

  defp error_message({:url_refused, why}) do
    case why do
      :internal_address ->
        "The address points into this server's own network, which the HTTP node may not call"

      :unresolved_host ->
        "The address's host name does not resolve"

      :unsupported_scheme ->
        "Only http and https addresses can be called"

      _ ->
        "The address is missing or not valid"
    end
  end

  # The engine's and the built-in nodes' own reasons, in words (they would
  # otherwise reach the AI module's catalogue, or `inspect/1`).
  defp error_message({:stopped, text}) when is_binary(text) and text != "", do: text
  defp error_message({:stopped, _}), do: "Stopped by a Fail node"
  defp error_message(:lease_expired), do: "The step stopped answering (its worker was lost)"
  defp error_message(:workflow_not_found), do: "The workflow to run does not exist"
  defp error_message(:duplicate), do: "This item already has a run"
  defp error_message(:no_trigger), do: "The workflow has no trigger"
  defp error_message(:no_run), do: "This node only starts runs; it has nothing to run"
  defp error_message(:no_record_key), do: "The record's key came out empty"
  defp error_message(:no_record_collection), do: "The record's collection came out empty"

  defp error_message(:workflow_not_on),
    do: "The workflow to run has never been switched on (or is archived)"

  defp error_message(:too_deep),
    do: "Workflows started each other more than #{@max_depth} deep; is one starting itself?"

  defp error_message(:version_not_found), do: "The workflow's version is gone"
  defp error_message(:damaged_graph), do: "The workflow's saved graph is damaged"
  defp error_message(:unknown_node_type), do: "This kind of node is not installed"

  defp error_message({:unknown_port, port}) when is_binary(port),
    do: "The node answered on an output it does not have: #{port}"

  defp error_message({:not_a_list, value}) when is_binary(value),
    do: "Not a list: " <> String.slice(value, 0, 500)

  defp error_message({:not_a_list, value}),
    do: "Not a list: " <> String.slice(inspect(value, limit: 10), 0, 500)

  defp error_message({:exit, text}) when is_binary(text), do: "The node crashed: " <> text
  defp error_message({:throw, text}) when is_binary(text), do: "The node threw: " <> text

  defp error_message({:http_status, status}) when is_integer(status),
    do: "The address answered with HTTP #{status}"

  defp error_message(:too_many_redirects), do: "The address redirected more than three times"

  defp error_message(:redirect_downgrade),
    do: "The address redirected from https to plain http, which is not followed"

  defp error_message({:http_error, text}) when is_binary(text), do: "The call failed: " <> text

  defp error_message({:not_a_trigger, _}), do: "The workflow's version has no such trigger"

  defp error_message({:bad_return, _}), do: "The node returned something that is not a result"

  # A provider's own sentence. Bytes that are no text, or a NUL the database
  # refuses, are not one.
  defp error_message(text) when is_binary(text) do
    if text != "" and String.valid?(text) and not String.contains?(text, <<0>>),
      do: String.slice(text, 0, 500),
      else: @unexplained
  end

  defp error_message(reason) do
    errors = Module.concat(["PhoenixKitAI", "Errors"])

    if Code.ensure_loaded?(errors) and function_exported?(errors, :message, 1) do
      ai_error_message(errors, reason)
    else
      @unexplained
    end
  end

  # The AI module's catalogue answers a reason it does not know with the term
  # itself.
  defp ai_error_message(errors, reason) do
    message = errors.message(reason)

    if is_binary(message) and not String.contains?(message, inspect(reason)),
      do: message,
      else: @unexplained
  rescue
    _ -> @unexplained
  end

  # ── passing items on ────────────────────────────────────────────────

  # `emissions`: [{port, item}] — live on those ports, dead on the others.
  defp emit(ctx, step, emissions) do
    live = Map.new(emissions)

    targets =
      ctx.graph
      |> Graph.outgoing(step.node_id)
      |> Enum.flat_map(&emit_edge(ctx, step, live, &1))

    targets |> Enum.uniq() |> Enum.each(fn {node_id, occ} -> check_ready(ctx, node_id, occ) end)
  end

  defp emit_edge(ctx, step, live, edge) do
    port = edge["from_port"] || "out"

    if split_item_edge?(ctx, edge) do
      # A "For each" that did not split (skipped) goes straight to its Collect.
      skip_scope(ctx, step)
    else
      target_occ = target_occurrence(ctx, edge, step.occurrence)

      case Map.fetch(live, port) do
        {:ok, item} -> arrive(ctx, edge, target_occ, step.occurrence, true, item)
        :error -> arrive(ctx, edge, target_occ, step.occurrence, false, nil)
      end
    end
  end

  defp emit_split(ctx, step, items, resolved) do
    node = Graph.node(ctx.graph, step.node_id)

    # The element's field name as the run resolved it (templates filled, a
    # person's override included), not as the graph stores it.
    as = field_name((resolved || %{})["as"] || get_in(node, ["settings", "as"]), "element")

    edges = Graph.outgoing(ctx.graph, step.node_id)

    fired =
      if items == [] do
        skip_scope(ctx, step, false)
      else
        items
        |> Enum.with_index()
        |> Enum.flat_map(fn {element, i} -> emit_element(ctx, step, edges, as, element, i) end)
      end

    # Its other outputs (error) did not fire: told so once, so a step
    # waiting on them is not left waiting (with an empty list too).
    targets = fired ++ emit_unfired(ctx, step, edges)

    targets |> Enum.uniq() |> Enum.each(fn {node_id, occ} -> check_ready(ctx, node_id, occ) end)
  end

  defp emit_unfired(ctx, step, edges) do
    Enum.flat_map(edges, fn edge ->
      if (edge["from_port"] || "out") == "item",
        do: [],
        else: arrive(ctx, edge, step.occurrence, step.occurrence, false, nil)
    end)
  end

  defp emit_element(ctx, step, edges, as, element, i) do
    occ = child(step.occurrence, i)
    child_item = step.input |> Map.put(as, json_safe(element)) |> Map.put("index", i)

    Enum.flat_map(edges, fn edge ->
      if (edge["from_port"] || "out") == "item",
        do: arrive(ctx, edge, occ, occ, true, child_item),
        else: []
    end)
  end

  # The name a value is put under, which a template can fill from the item. An
  # object or a list is no name: as a key it fails the insert, quoted whole.
  defp field_name(v, _default) when is_binary(v) and v != "", do: v
  defp field_name(v, _default) when is_number(v) or is_boolean(v), do: to_string(v)
  defp field_name(_v, default), do: default

  # The Collects closing this For each, told "no items" (`live? = false`:
  # skipped) or "zero items" (`true`: fire with an empty list).
  defp skip_scope(ctx, split_step, skipped? \\ true) do
    ctx.graph
    |> Graph.scopes()
    |> Enum.filter(fn {_collect, split} -> split == split_step.node_id end)
    |> Enum.flat_map(fn {collect, _} ->
      [edge] = Graph.incoming(ctx.graph, collect)
      marker = %{edge | "id" => "__scope__" <> split_step.node_id}
      arrive(ctx, marker, split_step.occurrence, "*", not skipped?, nil)
    end)
  end

  defp split_item_edge?(ctx, edge) do
    source = Graph.node(ctx.graph, edge["from"])
    source["type"] == Graph.split_type() and (edge["from_port"] || "out") == "item"
  end

  defp target_occurrence(ctx, edge, occ) do
    target = Graph.node(ctx.graph, edge["to"])
    if target["type"] == Graph.collect_type(), do: parent(occ), else: occ
  end

  defp child("", i), do: Integer.to_string(i)
  defp child(occ, i), do: occ <> "." <> Integer.to_string(i)

  defp parent(occ) do
    case String.split(occ, ".") do
      [_] -> ""
      parts -> parts |> Enum.drop(-1) |> Enum.join(".")
    end
  end

  defp arrive(ctx, edge, target_occ, source_occ, live?, payload) do
    repo().query!(
      """
      INSERT INTO #{table("phoenix_kit_automation_arrivals")}
        (run_uuid, edge_id, target_node, target_occurrence, source_occurrence, live, payload)
      VALUES ($1, $2, $3, $4, $5, $6, $7)
      ON CONFLICT (run_uuid, edge_id, target_occurrence, source_occurrence) DO NOTHING
      """,
      [
        dump_uuid(ctx.run.uuid),
        edge["id"],
        edge["to"],
        target_occ,
        source_occ,
        live?,
        payload
      ]
    )

    [{edge["to"], target_occ}]
  end

  defp check_ready(ctx, node_id, occ) do
    exists? =
      repo().exists?(
        from(s in Step,
          where: s.run_uuid == ^ctx.run.uuid and s.node_id == ^node_id and s.occurrence == ^occ
        )
      )

    unless exists? do
      node = Graph.node(ctx.graph, node_id)

      if node["type"] == Graph.collect_type(),
        do: check_collect(ctx, node, occ),
        else: check_join(ctx, node, occ)
    end
  end

  defp arrivals(ctx, node_id, occ) do
    repo().query!(
      """
      SELECT edge_id, source_occurrence, live, payload
      FROM #{table("phoenix_kit_automation_arrivals")}
      WHERE run_uuid = $1 AND target_node = $2 AND target_occurrence = $3
      """,
      [dump_uuid(ctx.run.uuid), node_id, occ]
    ).rows
  end

  defp check_join(ctx, node, occ) do
    incoming = Graph.incoming(ctx.graph, node["id"])
    rows = arrivals(ctx, node["id"], occ)
    by_edge = Map.new(rows, fn [edge, _so, live, payload] -> {edge, {live, payload}} end)

    if Enum.all?(incoming, &Map.has_key?(by_edge, &1["id"])) do
      join_arrived(ctx, node, occ, incoming, by_edge)
    end
  end

  defp join_arrived(ctx, node, occ, incoming, by_edge) do
    live = for e <- incoming, {true, p} <- [by_edge[e["id"]]], do: p

    cond do
      live == [] ->
        skip(ctx, node, occ)

      node["type"] == "automation.merge" ->
        inputs = Enum.map(incoming, fn e -> elem(by_edge[e["id"]], 1) end)
        ready(ctx, node, occ, merge_input(inputs))

      true ->
        ready(ctx, node, occ, Enum.reduce(live, %{}, &Map.merge(&2, &1 || %{})))
    end
  end

  # What a Merge gets: its sources' items in the order of its connections.
  # A lone source that hands over exactly such a list is taken as it is: that
  # is a Merge run again from its stored input ("Run again from here"), which
  # would otherwise be wrapped a second time.
  defp merge_input([%{"inputs" => list} = only]) when is_list(list) and map_size(only) == 1,
    do: only

  defp merge_input(inputs), do: %{"inputs" => inputs}

  # Called on every element's arrival: it counts the arrivals and reads only
  # the scope's markers (no payloads), and reads the elements' items once,
  # when all have arrived. Reading every payload on every arrival made a
  # loop of n elements read n² items.
  defp check_collect(ctx, node, occ) do
    split_id = Graph.scopes(ctx.graph)[node["id"]]
    marks = arrival_marks(ctx, node["id"], occ)

    split_step =
      repo().one(
        from(s in Step,
          where: s.run_uuid == ^ctx.run.uuid and s.node_id == ^split_id and s.occurrence == ^occ
        )
      )

    cond do
      scope_skipped?(marks) ->
        skip(ctx, node, occ)

      not split_succeeded?(split_step) ->
        :wait

      element_arrivals(ctx, node["id"], occ) == (split_step.output["count"] || 0) ->
        item_rows =
          ctx |> arrivals(node["id"], occ) |> Enum.reject(fn [_, so, _, _] -> so == "*" end)

        # The Collect's settings as the run would resolve them: templates
        # filled from the item the loop started with. No Collect step exists
        # yet, so there is no per-step override to honor here.
        settings = collect_settings(ctx, node, split_step)
        field = field_name(settings["field"], "items")
        results = collect_results(item_rows, split_step, settings)
        ready(ctx, node, occ, Map.put(split_step.input, field, results))

      true ->
        :wait
    end
  end

  # The scope's markers (`source_occurrence = '*'`), without payloads.
  defp arrival_marks(ctx, node_id, occ) do
    repo().query!(
      """
      SELECT edge_id, source_occurrence, live, NULL
      FROM #{table("phoenix_kit_automation_arrivals")}
      WHERE run_uuid = $1 AND target_node = $2 AND target_occurrence = $3
        AND source_occurrence = '*'
      """,
      [dump_uuid(ctx.run.uuid), node_id, occ]
    ).rows
  end

  defp element_arrivals(ctx, node_id, occ) do
    [[n]] =
      repo().query!(
        """
        SELECT count(*)
        FROM #{table("phoenix_kit_automation_arrivals")}
        WHERE run_uuid = $1 AND target_node = $2 AND target_occurrence = $3
          AND source_occurrence <> '*'
        """,
        [dump_uuid(ctx.run.uuid), node_id, occ]
      ).rows

    n
  end

  defp scope_skipped?(rows) do
    marker =
      Enum.find(rows, fn [edge, so, _, _] ->
        so == "*" and String.starts_with?(edge, "__scope__")
      end)

    marker != nil and Enum.at(marker, 2) == false
  end

  defp split_succeeded?(split_step),
    do: split_step != nil and split_step.status == "succeeded"

  # A Collect's settings resolved against the item its "For each" started
  # with (the item the collected list is put on).
  defp collect_settings(ctx, node, split_step) do
    case ctx.registry[node["type"]] do
      nil ->
        Graph.node_settings(node)

      spec ->
        scope = Template.scope(split_step.input, run_info(ctx.run))
        node |> Graph.settings(spec) |> Graph.resolve(scope)
    end
  end

  defp collect_results(item_rows, split_step, settings) do
    item_rows
    |> Enum.filter(fn [_, _, live, _] -> live end)
    |> Enum.sort_by(fn [_, so, _, _] ->
      so |> String.split(".") |> List.last() |> String.to_integer()
    end)
    |> Enum.map(fn [_, _, _, payload] -> collected(payload, split_step, settings) end)
  end

  # What Collect keeps of each element's item: the field named by `pick`
  # (default: the item without the parent's fields).
  defp collected(payload, split_step, settings) do
    case settings["pick"] do
      p when is_binary(p) and p != "" ->
        Template.get(payload, p)

      _ ->
        parent_keys = Map.keys(split_step.input)
        Map.drop(payload, parent_keys)
    end
  end

  defp ready(ctx, node, occ, input) do
    {:ok, step} =
      repo().insert(
        %Step{
          run_uuid: ctx.run.uuid,
          node_id: node["id"],
          occurrence: occ,
          status: "ready",
          input: input
        },
        on_conflict: :nothing
      )

    # A paused run never queues by itself: "Step" or "Resume" does. A
    # breakpoint pauses a running run before the step runs. The run's row is
    # read again: an earlier step of this same transaction may have paused it.
    if step.uuid && ctx.run.status == "running" do
      current = lock_run(ctx.run.uuid)

      cond do
        current.status != "running" ->
          :held

        node["id"] in (current.breakpoints || []) ->
          run = update_run!(current, %{status: "paused"})
          event(run, step, "breakpoint", nil, %{"node" => node["id"]})

        true ->
          enqueue(step)
      end
    end

    step
  end

  defp skip(ctx, node, occ) do
    {:ok, step} =
      repo().insert(
        %Step{
          run_uuid: ctx.run.uuid,
          node_id: node["id"],
          occurrence: occ,
          status: "skipped",
          input: %{},
          finished_at: now_usec()
        },
        on_conflict: :nothing
      )

    if step.uuid, do: emit(ctx, step, [])
  end

  # ── finishing ───────────────────────────────────────────────────────

  defp finish_if_done(ctx) do
    run = repo().get!(Run, ctx.run.uuid)

    open? =
      repo().exists?(
        from(s in Step,
          where: s.run_uuid == ^run.uuid and s.status in ["ready", "running", "waiting"]
        )
      )

    if run.status in ["running", "paused"] and not open? do
      event(run, nil, "run_succeeded", nil, %{})

      update_run!(run, %{
        status: "succeeded",
        finished_at: now(),
        current_nodes: [],
        stepping: false
      })
    end
  end

  defp check_budget(ctx) do
    if over_budget?(ctx),
      do:
        fail_run(ctx.run, %{
          "error" => %{
            "kind" => "budget",
            "message" => "The run spent more than its budget of $#{budget(ctx.settings)}"
          }
        })
  end

  defp over_budget?(ctx) do
    limit = budget(ctx.settings)
    limit != nil and Decimal.compare(ctx.run.cost, limit) == :gt
  end

  defp budget(settings) do
    case settings["budget"] do
      nil -> nil
      "" -> nil
      v -> v |> to_decimal() |> finite()
    end
  end

  # "NaN" and "Infinity" parse as decimals, but nothing compares with the first
  # and the database stores neither.
  defp finite(%Decimal{coef: coef} = d) when is_integer(coef), do: d
  defp finite(_), do: nil

  defp budget_left(run, settings) do
    case budget(settings) do
      nil -> nil
      limit -> Decimal.sub(limit, run.cost)
    end
  end

  defp add_cost(run, nil), do: run
  defp add_cost(run, cost), do: update_run!(run, %{cost: Decimal.add(run.cost, cost)})

  # ── the minute tick ─────────────────────────────────────────────────

  @doc false
  # Leases that ran out, waiting steps that are due, ready steps whose job
  # was lost, run deadlines, and queued runs that can start. Triggers are `PhoenixKitAutomation.Triggers`.
  def tick do
    now = now()

    expired =
      repo().all(
        from(s in Step, where: s.status == "running" and s.lease_until < ^now, select: s.uuid)
      )

    Enum.each(expired, &isolated(fn -> expire_lease(&1) end, "expire_lease"))

    from(s in Step,
      join: r in Run,
      on: r.uuid == s.run_uuid,
      where:
        s.status == "waiting" and not is_nil(s.wake_at) and s.wake_at <= ^now and
          r.status == "running"
    )
    |> repo().all()
    |> Enum.each(&enqueue_once/1)

    requeue_lost(now)

    from(r in Run,
      where:
        r.status in ["queued", "running", "paused"] and not is_nil(r.deadline_at) and
          r.deadline_at < ^now,
      select: r.uuid
    )
    |> repo().all()
    |> Enum.each(&isolated(fn -> expire_deadline(&1) end, "expire_deadline"))

    from(r in Run, where: r.status == "queued", distinct: true, select: r.workflow_uuid)
    |> repo().all()
    |> Enum.each(&isolated(fn -> admit(&1) end, "admit"))

    :ok
  end

  # A ready step normally has a job, or a retry's backoff of at most five
  # minutes. One still ready after this long may have lost it (the job was
  # discarded, or its node died before claiming the step). `unique` keeps a
  # job that is only waiting in a long queue from being doubled; an
  # `executing` one is not counted, since that is what a dead node leaves.
  @lost_after 15 * 60
  @requeue_limit 500

  defp requeue_lost(now) do
    before = NaiveDateTime.add(now, -@lost_after)

    from(s in Step,
      join: r in Run,
      on: r.uuid == s.run_uuid,
      where: s.status == "ready" and s.updated_at < ^before and r.status == "running",
      order_by: [asc: s.updated_at],
      limit: @requeue_limit
    )
    |> repo().all()
    |> Enum.each(&enqueue_once/1)
  end

  # Queued again only when no job of the step is waiting to run.
  defp enqueue_once(step) do
    enqueue(step,
      unique: [
        period: :infinity,
        keys: [:step],
        states: [:available, :scheduled, :retryable]
      ]
    )
  end

  defp expire_deadline(uuid) do
    {:ok, run} =
      repo().transaction(fn ->
        run = lock_run(uuid)

        if run && run.status in Run.live_statuses(),
          do:
            fail_run(run, %{
              "error" => %{"kind" => "deadline", "message" => "The run passed its deadline"}
            })
      end)

    broadcast_run(run)
  end

  defp expire_lease(step_uuid) do
    {:ok, expired} = repo().transaction(fn -> locked_expire_lease(step_uuid) end)

    # The open pages see it, and a run that failed here frees its slot, now
    # rather than at the next tick.
    with {%Run{} = run, %Step{} = step} <- expired do
      broadcast_step(step)
      broadcast_run(run)
      admit(run.workflow_uuid)
    end
  end

  defp locked_expire_lease(step_uuid) do
    now = now()

    # Checked again under the locks: another tick may have expired it
    # already and a worker started a new attempt with a fresh lease.
    with %Step{} = s <- repo().get(Step, step_uuid),
         %Run{} = run <- lock_run(s.run_uuid),
         %Step{status: "running", lease_until: %NaiveDateTime{} = until} = step <-
           lock_step(step_uuid),
         true <- NaiveDateTime.compare(until, now) == :lt do
      expire_running_step(run, step)
      {repo().get!(Run, run.uuid), repo().get!(Step, step.uuid)}
    else
      _ -> nil
    end
  end

  defp expire_running_step(run, step) do
    if run.status in ["running", "paused"] do
      ctx = context(run)
      spec = spec_of(ctx, step.node_id)
      fail(ctx, step, spec, :lease_expired, %{})
    else
      # The run ended meanwhile: the orphan is cancelled too. It never
      # answered, so `finished_at` stays empty and it runs again if a person
      # carries the run on (`reopen/1`).
      update_step!(step, %{status: "cancelled", lease_until: nil})
    end
  end

  # One bad run or workflow must not stop the tick for all the others.
  defp isolated(fun, what) do
    fun.()
  rescue
    e ->
      Logger.error("[PhoenixKitAutomation.Engine] tick #{what} failed: #{inspect(e.__struct__)}")
  end

  # ── queueing ────────────────────────────────────────────────────────

  @doc false
  def enqueue(%Step{} = step, opts \\ []) do
    args = %{"step" => step.uuid}
    args = if opts[:force], do: Map.put(args, "force", true), else: args

    job_opts =
      case opts[:scheduled_at] do
        nil -> []
        %NaiveDateTime{} = at -> [scheduled_at: DateTime.from_naive!(at, "Etc/UTC")]
      end

    job_opts = if opts[:unique], do: [unique: opts[:unique]] ++ job_opts, else: job_opts

    PhoenixKitAutomation.Workers.Step.new(args, job_opts) |> oban_insert()
  end

  defp enqueue_ready(run) do
    now = now()

    from(s in Step,
      where:
        s.run_uuid == ^run.uuid and
          (s.status == "ready" or
             (s.status == "waiting" and not is_nil(s.wake_at) and s.wake_at <= ^now))
    )
    |> repo().all()
    |> Enum.each(&enqueue/1)
  end

  defp next_ready(run) do
    now = now()

    repo().one(
      from(s in Step,
        where:
          s.run_uuid == ^run.uuid and
            (s.status == "ready" or
               (s.status == "waiting" and not is_nil(s.wake_at) and s.wake_at <= ^now)),
        order_by: [asc: s.inserted_at],
        limit: 1
      )
    )
  end

  defp oban_insert(changeset) do
    name = Application.get_env(:phoenix_kit_automation, :oban_name, Oban)
    {:ok, job} = Oban.insert(name, changeset)
    job
  end

  # ── helpers ─────────────────────────────────────────────────────────

  defp context(run) do
    version = repo().get!(Version, run.version_uuid)

    # The graph is the version's; the settings are the workflow's as they are
    # now, like its concurrency and deadline: a budget lowered while the
    # workflow is on holds from the next step, not from the next publish.
    settings = workflow_settings(run) || version.settings || %{}
    %{run: run, graph: version.graph, settings: settings, registry: Registry.all()}
  end

  defp workflow_settings(run),
    do: repo().one(from(w in Workflow, where: w.uuid == ^run.workflow_uuid, select: w.settings))

  defp spec_of(ctx, node_id) do
    case Graph.node(ctx.graph, node_id) do
      nil -> nil
      node -> ctx.registry[node["type"]]
    end
  end

  defp run_info(run),
    do: %{
      "uuid" => run.uuid,
      "title" => run.title,
      "input" => run.input,
      "trigger" => run.trigger
    }

  defp lock_run(%Run{uuid: uuid}), do: lock_run(uuid)

  defp lock_run(uuid) when is_binary(uuid),
    do: repo().one(from(r in Run, where: r.uuid == ^uuid, lock: "FOR UPDATE"))

  defp lock_step(uuid),
    do: repo().one(from(s in Step, where: s.uuid == ^uuid, lock: "FOR UPDATE"))

  defp update_run!(run, attrs) do
    run
    |> Ecto.Changeset.change(Map.put(attrs, :updated_at, now()))
    |> repo().update!()
  end

  defp update_step!(step, attrs) do
    step
    |> Ecto.Changeset.change(Map.put(attrs, :updated_at, now_usec()))
    |> repo().update!()
  end

  defp refresh_current(run) do
    nodes =
      repo().all(
        from(s in Step,
          where: s.run_uuid == ^run.uuid and s.status in ["running", "ready", "waiting"],
          distinct: true,
          select: s.node_id
        )
      )

    counts =
      from(s in Step,
        where: s.run_uuid == ^run.uuid,
        group_by: s.status,
        select: {s.status, count(s.uuid)}
      )
      |> repo().all()
      |> Map.new()

    update_run!(run, %{current_nodes: nodes, counts: counts})
  end

  defp event(run, step, kind, actor, data) do
    repo().insert!(%Event{
      run_uuid: run && run.uuid,
      workflow_uuid: run && run.workflow_uuid,
      step_uuid: step && step.uuid,
      kind: kind,
      actor_uuid: actor,
      data: json_safe(data)
    })
  end

  defp put_if(map, _key, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)

  defp to_decimal(nil), do: nil
  defp to_decimal(%Decimal{} = d), do: d
  defp to_decimal(n) when is_integer(n), do: Decimal.new(n)
  defp to_decimal(n) when is_float(n), do: Decimal.from_float(n)

  defp to_decimal(s) when is_binary(s) do
    case Decimal.parse(s) do
      {d, ""} -> d
      _ -> nil
    end
  end

  defp to_decimal(_), do: nil

  @doc """
  A value as JSON can store it: atoms and tuples become strings and lists,
  structs become maps (dates as ISO 8601, decimals as strings), bytes that
  are not text become a placeholder with their size.
  """
  def json_safe(%Decimal{} = d), do: Decimal.to_string(d, :normal)
  def json_safe(%DateTime{} = d), do: DateTime.to_iso8601(d)
  def json_safe(%NaiveDateTime{} = d), do: NaiveDateTime.to_iso8601(d)
  def json_safe(%Date{} = d), do: Date.to_iso8601(d)
  def json_safe(%_{} = struct), do: struct |> Map.from_struct() |> json_safe()

  # A key that is no text (a tuple, a map) or not UTF-8 would raise or fail the
  # insert; it is written the way a value would be.
  def json_safe(%{} = map),
    do: Map.new(map, fn {k, v} -> {json_key(k), json_safe(v)} end)

  def json_safe(list) when is_list(list), do: Enum.map(list, &json_safe/1)
  def json_safe(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> json_safe()
  def json_safe(nil), do: nil
  def json_safe(b) when is_boolean(b), do: b
  def json_safe(a) when is_atom(a), do: Atom.to_string(a)

  def json_safe(bin) when is_binary(bin) do
    if String.valid?(bin),
      do: String.replace(bin, "\u0000", ""),
      else: "<#{byte_size(bin)} bytes>"
  end

  # A bitstring that is not whole bytes (`<<1::1>>`) is no binary and JSON
  # cannot carry it: it would fail the run's insert, every poll, holding the
  # trigger's cursor.
  def json_safe(bits) when is_bitstring(bits), do: "<#{bit_size(bits)} bits>"
  def json_safe(f) when is_function(f), do: "<function>"
  def json_safe(pid) when is_pid(pid), do: "<process>"
  def json_safe(ref) when is_reference(ref), do: "<reference>"
  def json_safe(port) when is_port(port), do: "<port>"
  def json_safe(other), do: other

  # A key keeps the text form it has (a date, a decimal: `to_string/1`), and bytes
  # that are not text are written in hex, so two such keys stay two keys.
  defp json_key(k) when is_binary(k) do
    if String.valid?(k), do: json_safe(k), else: "0x" <> Base.encode16(k, case: :lower)
  end

  defp json_key(k), do: k |> loose_text() |> json_key()

  # ── PubSub ──────────────────────────────────────────────────────────

  @doc "Topic of every run's changes: `{:automation_run, run_uuid, workflow_uuid, status}`."
  def topic, do: @topic

  @doc "Topic of one run's steps: `{:automation_step, run_uuid, step_uuid, node_id, status}`."
  def run_topic(run_uuid), do: @topic <> ":run:" <> run_uuid

  def subscribe, do: PhoenixKit.PubSubHelper.subscribe(@topic)
  def subscribe_run(run_uuid), do: PhoenixKit.PubSubHelper.subscribe(run_topic(run_uuid))

  defp broadcast_run(%Run{} = run) do
    PhoenixKit.PubSubHelper.broadcast(
      @topic,
      {:automation_run, run.uuid, run.workflow_uuid, run.status}
    )

    PhoenixKit.PubSubHelper.broadcast(
      run_topic(run.uuid),
      {:automation_run, run.uuid, run.workflow_uuid, run.status}
    )
  rescue
    _ -> :ok
  end

  defp broadcast_run(_), do: :ok

  defp broadcast_step(%Step{} = s) do
    PhoenixKit.PubSubHelper.broadcast(
      run_topic(s.run_uuid),
      {:automation_step, s.run_uuid, s.uuid, s.node_id, s.status}
    )
  rescue
    _ -> :ok
  end

  # ── plumbing ────────────────────────────────────────────────────────

  @doc false
  def repo, do: PhoenixKit.RepoHelper.repo()

  defp table(name) do
    case Application.get_env(:phoenix_kit, :prefix) do
      p when p in [nil, "public"] -> name
      p -> ~s("#{p}".#{name})
    end
  end

  defp dump_uuid(uuid), do: Ecto.UUID.dump!(uuid)

  defp now, do: NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
  defp now_usec, do: NaiveDateTime.utc_now()
end
