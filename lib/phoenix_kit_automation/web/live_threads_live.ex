defmodule PhoenixKitAutomation.Web.LiveThreadsLive do
  @moduledoc """
  Every run going right now, across workflows: which node each is at, how
  far along it is, its cost, and pause / step / resume / cancel from here —
  one at a time or all of a workflow's at once. Updates live.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitAutomation.Gettext

  import PhoenixKitAutomation.Web.Helpers

  alias PhoenixKitAutomation.{Engine, Graph, Registry, Workflows}
  alias PhoenixKitAutomation.Paths
  alias PhoenixKitAutomation.Schemas.Workflow
  alias PhoenixKitAutomation.Web.StoredWords

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Engine.subscribe()
      :timer.send_interval(5_000, :tick)
    end

    {:ok,
     socket |> assign(page_title: gettext("Live threads"), filter: nil, recent_hours: 1) |> load()}
  end

  defp load(socket) do
    runs = Workflows.live_runs(workflow: socket.assigns.filter)

    workflows =
      Workflows.list(statuses: ["draft", "active", "paused", "archived"])
      |> Map.new(&{&1.uuid, &1})

    versions =
      runs
      |> Enum.map(& &1.version_uuid)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Map.new(&{&1, Workflows.get_version(&1)})

    recent =
      Workflows.runs(
        statuses: ["succeeded", "failed", "cancelled"],
        limit: 12,
        workflow: socket.assigns.filter
      )

    breakdown = Workflows.live_breakdown(workflow: socket.assigns.filter)

    assign(socket,
      runs: runs,
      workflows: workflows,
      versions: versions,
      recent: recent,
      registry: Registry.all(),
      by_status: Enum.frequencies_by(runs, & &1.status),
      breakdown: breakdown,
      queue_moves?:
        Enum.any?(
          runs,
          &(&1.status == "queued" and held_text(&1, workflows[&1.workflow_uuid], breakdown) == nil)
        )
    )
  end

  defp queued_text(run, workflow, breakdown),
    do: held_text(run, workflow, breakdown) || gettext("Waiting for a free slot")

  # Why a queued run would not start even with a slot free: its workflow is
  # not on (the engine holds the runs that start by themselves until it is),
  # or the workflow's opt-in limit of runs waiting for a person is reached.
  # nil when it only waits for a slot.
  defp held_text(run, %Workflow{} = wf, breakdown) do
    waiting = get_in(breakdown, [wf.uuid, :waiting]) || 0
    cap = Engine.max_waiting(wf.settings)

    cond do
      Engine.held?(run, wf) and wf.status == "archived" ->
        gettext("Held: the workflow is archived")

      Engine.held?(run, wf) ->
        gettext("Held: the workflow is switched off")

      cap && waiting >= cap ->
        ngettext(
          "Held: %{count} waiting for a person, the limit is %{cap}",
          "Held: %{count} waiting for a person, the limit is %{cap}",
          waiting,
          cap: cap
        )

      true ->
        nil
    end
  end

  defp held_text(_run, _workflow, _breakdown), do: nil

  @impl true
  def handle_info({:automation_run, _, _, _}, socket), do: {:noreply, schedule(socket)}
  def handle_info({:automation_workflow_changed, _}, socket), do: {:noreply, schedule(socket)}
  def handle_info(:tick, socket), do: {:noreply, schedule(socket)}
  def handle_info(:reload, socket), do: {:noreply, socket |> assign(reload_timer: nil) |> load()}
  def handle_info(_, socket), do: {:noreply, socket}

  defp schedule(socket) do
    if socket.assigns[:reload_timer],
      do: socket,
      else: assign(socket, reload_timer: Process.send_after(self(), :reload, 300))
  end

  @impl true
  def handle_event("filter", %{"workflow" => w}, socket) when is_binary(w),
    do: {:noreply, socket |> assign(filter: if(w == "", do: nil, else: w)) |> load()}

  def handle_event("control", %{"uuid" => uuid, "action" => action}, socket)
      when is_binary(uuid) and is_binary(action) do
    if operate?(socket) do
      with %{} = run <- Workflows.get_run(uuid), do: control(run, action, actor(socket))
      {:noreply, load(socket)}
    else
      {:noreply, socket}
    end
  end

  # Pause or resume everything shown, as it is now (not as last drawn).
  def handle_event("control_all", %{"action" => action}, socket)
      when action in ["pause", "resume"] do
    if operate?(socket) do
      Workflows.live_runs(workflow: socket.assigns.filter)
      |> Enum.each(&control(&1, action, actor(socket)))

      {:noreply, load(socket)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("control_all", _, socket), do: {:noreply, socket}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # Only running runs pause (the engine admits queued ones in order); to
  # hold the queue too, switch the workflow off.
  defp control(run, "pause", actor), do: run.status == "running" && Engine.pause(run, actor)
  defp control(run, "resume", actor), do: run.status == "paused" && Engine.resume(run, actor)
  defp control(run, "step", actor), do: run.status == "paused" && Engine.step(run, actor)
  defp control(run, "cancel", actor), do: Engine.cancel(run, actor)
  defp control(_, _, _), do: nil

  defp node_label(versions, registry, run, id) do
    node = (versions[run.version_uuid] && Graph.node(versions[run.version_uuid].graph, id)) || %{}
    spec = registry[node["type"]]
    {StoredWords.node_name(node) || id, (spec && spec.icon) || "hero-cube"}
  end

  # Progress: finished steps over every step so far (loops add steps as they go).
  defp progress(run) do
    c = run.counts || %{}
    done = Enum.sum(for k <- ["succeeded", "skipped", "failed", "cancelled"], do: c[k] || 0)
    total = c |> Map.values() |> Enum.filter(&is_integer/1) |> Enum.sum()
    {done, max(total, 1)}
  end

  defp node_count(versions, run) do
    case versions[run.version_uuid] do
      nil -> 0
      v -> length(Graph.nodes(v.graph))
    end
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, operate: operate?(assigns))

    ~H"""
    <div class="container mx-auto px-4 py-6 space-y-4">
      <div class="flex flex-wrap items-center gap-2">
        <%!-- Tiles as on Publishing's cards: coloured while there is something to count. --%>
        <div class="grid grid-cols-3 gap-2 sm:gap-3 w-full sm:w-auto">
          <div class={["rounded-lg px-1 sm:px-4 py-2 text-center min-w-0 sm:min-w-24", if(Map.get(@by_status, "running", 0) > 0, do: "bg-info/10", else: "bg-base-200/60")]}>
            <p class={["text-[10px] sm:text-xs uppercase sm:tracking-wide", if(Map.get(@by_status, "running", 0) > 0, do: "text-info", else: "text-base-content/60")]}>{gettext("Running")}</p>
            <p class={["text-base font-semibold", if(Map.get(@by_status, "running", 0) > 0, do: "text-info", else: "text-base-content")]}>{Map.get(@by_status, "running", 0)}</p>
          </div>
          <div class={["rounded-lg px-1 sm:px-4 py-2 text-center min-w-0 sm:min-w-24", if(Map.get(@by_status, "paused", 0) > 0, do: "bg-warning/10", else: "bg-base-200/60")]}>
            <p class={["text-[10px] sm:text-xs uppercase sm:tracking-wide", if(Map.get(@by_status, "paused", 0) > 0, do: "text-warning", else: "text-base-content/60")]}>{gettext("Paused")}</p>
            <p class={["text-base font-semibold", if(Map.get(@by_status, "paused", 0) > 0, do: "text-warning", else: "text-base-content")]}>{Map.get(@by_status, "paused", 0)}</p>
          </div>
          <div class="rounded-lg bg-base-200/60 px-1 sm:px-4 py-2 text-center min-w-0 sm:min-w-24">
            <p class="text-[10px] sm:text-xs uppercase sm:tracking-wide text-base-content/60">{gettext("Queued")}</p>
            <p class="text-base font-semibold text-base-content">{Map.get(@by_status, "queued", 0)}</p>
          </div>
        </div>
        <form id="threads-filter" phx-change="filter" class="ml-2">
          <label class="select select-sm w-64">
            <select name="workflow" aria-label={gettext("Workflow")}>
              <option value="">{gettext("All workflows")}</option>
              <option :for={{uuid, wf} <- Enum.sort_by(@workflows, &elem(&1, 1).name)} value={uuid} selected={@filter == uuid}>{wf.name}</option>
            </select>
          </label>
        </form>
        <div class="flex-1"></div>
        <div :if={@operate and @runs != []} class="join join-vertical sm:join-horizontal ml-auto">
          <button type="button" id="threads-pause-all" class="btn btn-sm join-item" phx-click="control_all" phx-value-action="pause"
            title={gettext("Pauses the runs going now. Queued runs still start as slots free up. Switching a workflow off holds those a trigger started.")}>
            <.icon name="hero-pause" class="w-4 h-4" /> {gettext("Pause running")}
          </button>
          <button type="button" class="btn btn-sm join-item" phx-click="control_all" phx-value-action="resume">
            <.icon name="hero-play" class="w-4 h-4" /> {gettext("Resume all")}
          </button>
        </div>
      </div>
      <p :if={@operate and @queue_moves?} id="threads-queued-note" class="text-xs opacity-70 -mt-2 text-right">
        {gettext("Pause running leaves queued runs alone: they start as slots free up. Switching their workflow off holds those a trigger started; one started by hand starts all the same.")}
      </p>

      <.empty_state
        :if={@runs == []}
        variant="card"
        icon="hero-signal-slash"
        title={gettext("Nothing is running right now")}
        description={gettext("Runs appear here the moment a trigger starts one.")}
      />

      <div class="grid gap-3 md:grid-cols-2 2xl:grid-cols-3">
        <div :for={run <- @runs} id={"thread-" <> run.uuid} class={["card bg-base-100 border", run.status == "paused" && "border-warning", run.status != "paused" && "border-base-300"]}>
          <div class="card-body p-4 gap-2">
            <div class="flex items-start gap-2">
              <div class="flex-1 min-w-0">
                <.link navigate={Paths.run(run)} class="link link-hover font-semibold block truncate">
                  {StoredWords.run_title(run.title) || gettext("Run %{id}", id: String.slice(run.uuid, -6, 6))}
                </.link>
                <p class="text-xs opacity-60 truncate">
                  {(@workflows[run.workflow_uuid] || %{name: "?"}).name} · {ago(run.started_at || run.inserted_at)} · {money(run.cost)}
                </p>
              </div>
              <.run_badge status={run.status} />
            </div>

            <% {done, total} = progress(run) %>
            <progress class={["progress w-full", run.status == "paused" && "progress-warning", run.status == "running" && "progress-info"]} value={done} max={total}></progress>
            <p class="text-xs opacity-60">{ngettext("%{done} of %{count} step so far", "%{done} of %{count} steps so far", total, done: done)} · {ngettext("%{count} node", "%{count} nodes", node_count(@versions, run))}</p>

            <div class="flex flex-wrap gap-1 min-h-6">
              <span :if={run.current_nodes == [] and run.status == "queued"} class="text-xs opacity-60">{queued_text(run, @workflows[run.workflow_uuid], @breakdown)}</span>
              <span :for={id <- run.current_nodes} class="badge badge-sm gap-1 badge-outline">
                <% {label, icon} = node_label(@versions, @registry, run, id) %>
                <.icon name={icon} class="w-3 h-3" /> {label}
              </span>
            </div>

            <div class="flex flex-wrap gap-1">
              <.link navigate={Paths.run(run)} class="btn btn-xs btn-ghost">
                <.icon name="hero-magnifying-glass" class="w-3.5 h-3.5" /> {gettext("Inspect")}
              </.link>
              <div class="flex-1"></div>
              <button :if={@operate and run.status == "running"} type="button" class="btn btn-xs" phx-click="control" phx-value-uuid={run.uuid} phx-value-action="pause">
                <.icon name="hero-pause" class="w-3.5 h-3.5" /> {gettext("Pause")}
              </button>
              <button :if={@operate and run.status == "paused"} type="button" class="btn btn-xs btn-primary" phx-click="control" phx-value-uuid={run.uuid} phx-value-action="step">
                <.icon name="hero-forward" class="w-3.5 h-3.5" /> {gettext("Step")}
              </button>
              <button :if={@operate and run.status == "paused"} type="button" class="btn btn-xs" phx-click="control" phx-value-uuid={run.uuid} phx-value-action="resume">
                <.icon name="hero-play" class="w-3.5 h-3.5" /> {gettext("Resume")}
              </button>
              <button :if={@operate} type="button" class="btn btn-xs btn-ghost text-error" phx-click="control" phx-value-uuid={run.uuid} phx-value-action="cancel"
                data-confirm={gettext("Cancel this run? Steps still waiting are dropped.")} title={gettext("Cancel this run")} aria-label={gettext("Cancel this run")}>
                <.icon name="hero-stop" class="w-3.5 h-3.5" /> {pgettext("run", "Cancel")}
              </button>
            </div>
          </div>
        </div>
      </div>

      <div :if={@recent != []} class="space-y-2">
        <p class="text-sm font-semibold opacity-70">{gettext("Just finished")}</p>
        <div class="flex flex-wrap gap-2">
          <.link :for={r <- @recent} navigate={Paths.run(r)} class="badge badge-lg gap-2 hover:badge-outline">
            <span class={["w-2 h-2 rounded-full", r.status == "succeeded" && "bg-success", r.status == "failed" && "bg-error", r.status == "cancelled" && "bg-neutral"]}></span>
            <span class="text-sm truncate max-w-48">{StoredWords.run_title(r.title) || (@workflows[r.workflow_uuid] || %{name: gettext("Run")}).name}</span>
            <span class="text-xs opacity-60">{ago(r.finished_at)}</span>
          </.link>
        </div>
      </div>
    </div>
    """
  end
end
