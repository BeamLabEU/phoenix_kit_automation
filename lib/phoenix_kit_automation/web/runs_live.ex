defmodule PhoenixKitAutomation.Web.RunsLive do
  @moduledoc "Every run, newest first, filtered by workflow and status."
  use PhoenixKitWeb, :live_view

  import PhoenixKitAutomation.Web.Helpers

  alias PhoenixKitAutomation.{Engine, Workflows}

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
     |> assign(params: Map.take(params, ~w(workflow status)), shown: @page)
     |> load()}
  end

  # The newest `shown` runs, one more read to know whether older ones exist.
  # Load older shows another page; a reload (a run changed) keeps as many.
  defp load(socket) do
    p = socket.assigns.params
    shown = socket.assigns.shown

    runs =
      Workflows.runs(
        workflow: blank(p["workflow"]),
        statuses: if(blank(p["status"]), do: [p["status"]]),
        limit: shown + 1
      )

    assign(socket,
      runs: Enum.take(runs, shown),
      more?: length(runs) > shown,
      names: Map.new(socket.assigns.workflows, &{&1.uuid, &1.name})
    )
  end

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
    clean =
      params
      |> Map.take(~w(workflow status))
      |> Enum.reject(fn {_, v} -> v in [nil, ""] end)
      |> Map.new()

    {:noreply, push_patch(socket, to: runs_path(clean))}
  end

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
        </select>
      </form>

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
              <.link navigate={run_path(r)} class="link link-hover font-medium block truncate max-w-xs">
                {r.title || "Run " <> String.slice(r.uuid, -6, 6)}
              </.link>
              <span class="text-xs opacity-60">{r.trigger}</span>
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
