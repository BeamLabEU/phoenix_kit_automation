defmodule PhoenixKitAutomation.Web.RunsLive do
  @moduledoc "Every run, newest first, filtered by workflow and status."
  use PhoenixKitWeb, :live_view

  import PhoenixKitAutomation.Web.Helpers

  alias PhoenixKitAutomation.{Engine, Graph, Registry, Workflows}
  alias PhoenixKitAutomation.Paths

  @statuses ~w(queued running paused succeeded failed cancelled)
  @page 100

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Engine.subscribe()

    {:ok,
     assign(socket,
       page_title: "Runs",
       workflows: Workflows.list(statuses: ~w(draft active paused archived))
     )}
  end

  @impl true
  def handle_params(params, _url, socket) do
    {:noreply,
     socket
     |> assign(params: filters(params), shown: @page)
     |> load()}
  end

  # The address is the client's: `?status[x]=1` is a map, which filters by
  # nothing and which a select cannot show.
  defp filters(params) do
    for {key, value} <- Map.take(params, ~w(workflow status)),
        is_binary(value) and value != "",
        into: %{},
        do: {key, value}
  end

  # The newest `shown` runs, one more read to know whether older ones exist.
  # Load older shows another page; a reload (a run changed) keeps as many.
  defp load(socket) do
    p = socket.assigns.params
    shown = socket.assigns.shown

    # "waiting" is not a run status: it is the running and paused runs that
    # only wait for a person, which hold no slot in "Runs at once".
    {statuses, waiting?} =
      case blank(p["status"]) do
        "waiting" -> {nil, true}
        nil -> {nil, false}
        status -> {[status], false}
      end

    runs =
      Workflows.runs(
        workflow: blank(p["workflow"]),
        statuses: statuses,
        waiting_for_person: waiting?,
        limit: shown + 1
      )

    counts =
      Workflows.live_breakdown(workflow: blank(p["workflow"]))
      |> Map.values()
      |> Enum.reduce(%{working: 0, waiting: 0, queued: 0}, fn c, acc ->
        Map.merge(acc, c, fn _, a, b -> a + b end)
      end)

    page = Enum.take(runs, shown)

    assign(socket,
      counts: counts,
      runs: page,
      triggers: trigger_names(page),
      more?: length(runs) > shown,
      names: Map.new(socket.assigns.workflows, &{&1.uuid, &1.name})
    )
  end

  # What started each run, by the trigger node's name in the run's version
  # (else what the node is, "Schedule"), not its id ("schedule1"). One read
  # for all the versions shown: the page reloads as runs move.
  defp trigger_names(runs) do
    registry = Registry.all()
    graphs = runs |> Enum.map(& &1.version_uuid) |> Enum.uniq() |> Workflows.version_graphs()

    for r <- runs, is_binary(r.trigger), into: %{} do
      node = Graph.node(graphs[r.version_uuid], r.trigger)
      {r.uuid, trigger_name(node, registry, r.trigger)}
    end
  end

  defp trigger_name(%{"name" => name}, _registry, _id) when is_binary(name) and name != "",
    do: name

  defp trigger_name(%{"type" => type}, registry, id) do
    case registry[type] do
      %{name: name} -> name
      _ -> id
    end
  end

  defp trigger_name(_node, _registry, id), do: id

  defp blank(nil), do: nil
  defp blank(""), do: nil
  defp blank(v), do: v

  @impl true
  def handle_info({:automation_run, _, _, _}, socket) do
    if socket.assigns[:reload_timer],
      do: {:noreply, socket},
      else: {:noreply, assign(socket, reload_timer: Process.send_after(self(), :reload, 700))}
  end

  def handle_info(:reload, socket), do: {:noreply, socket |> assign(reload_timer: nil) |> load()}
  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_event("load_older", _, socket),
    do: {:noreply, socket |> assign(shown: socket.assigns.shown + @page) |> load()}

  def handle_event("filter", params, socket) do
    {:noreply, push_patch(socket, to: Paths.runs(filters(params)))}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    assigns = assign(assigns, statuses: @statuses)

    ~H"""
    <div class="container mx-auto px-4 py-6 space-y-4">
      <form id="runs-filter" phx-change="filter" class="flex flex-wrap gap-2">
        <select name="workflow" class="select select-sm">
          <option value="">All workflows</option>
          <option :for={wf <- @workflows} value={wf.uuid} selected={@params["workflow"] == wf.uuid}>{wf.name}</option>
        </select>
        <select name="status" class="select select-sm">
          <option value="">Any status</option>
          <option :for={s <- @statuses} value={s} selected={@params["status"] == s}>{status_label(s)}</option>
          <option value="waiting" selected={@params["status"] == "waiting"}>Waiting for a person</option>
        </select>
      </form>

      <p id="runs-live-counts" class="text-sm opacity-70">
        Now: {@counts.working} running · {@counts.waiting} waiting for a person · {@counts.queued} queued
      </p>

      <.table_default id="automation-runs" size="sm" fit>
        <.table_default_header>
          <.table_default_row>
            <.table_default_header_cell lead>Run</.table_default_header_cell>
            <.table_default_header_cell priority={2}>Workflow</.table_default_header_cell>
            <.table_default_header_cell priority={1}>Status</.table_default_header_cell>
            <.table_default_header_cell priority={4}>Started</.table_default_header_cell>
            <.table_default_header_cell priority={3}>Took</.table_default_header_cell>
            <.table_default_header_cell priority={3}>Cost</.table_default_header_cell>
          </.table_default_row>
        </.table_default_header>
        <.table_default_body>
          <.table_default_row :for={r <- @runs}>
            <.table_default_cell lead>
              <.link navigate={Paths.run(r)} class="link link-hover font-medium block truncate max-w-xs">
                {r.title || "Run " <> String.slice(r.uuid, -6, 6)}
              </.link>
              <span :if={@triggers[r.uuid]} class="text-xs opacity-60">{@triggers[r.uuid]}</span>
            </.table_default_cell>
            <.table_default_cell class="text-sm">{Map.get(@names, r.workflow_uuid, "—")}</.table_default_cell>
            <.table_default_cell><.run_badge status={r.status} /></.table_default_cell>
            <.table_default_cell class="text-sm">{ago(r.started_at || r.inserted_at)}</.table_default_cell>
            <.table_default_cell class="text-sm">{duration(r.started_at, r.finished_at)}</.table_default_cell>
            <.table_default_cell class="text-sm">{money(r.cost)}</.table_default_cell>
          </.table_default_row>
        </.table_default_body>
      </.table_default>
      <p :if={@runs == []} class="text-sm opacity-60 text-center py-6">No runs match.</p>
      <div :if={@more?} class="flex flex-col items-center gap-1 py-2">
        <p class="text-xs opacity-60">Showing the newest {length(@runs)} runs.</p>
        <button type="button" id="runs-load-older" class="btn btn-sm btn-outline" phx-click="load_older">
          Load older
        </button>
      </div>
    </div>
    """
  end
end
