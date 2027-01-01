defmodule PhoenixKitAutomation.Web.RecordsLive do
  @moduledoc "What \"Save record\" nodes kept, by collection: the results workflows produce."
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitAutomation.Gettext

  import PhoenixKitAutomation.Web.Helpers

  alias PhoenixKitAutomation.Paths
  alias PhoenixKitAutomation.Workflows

  @page 200

  @impl true
  def mount(_params, _session, socket),
    do: {:ok, assign(socket, page_title: gettext("Records"), open: nil)}

  @impl true
  def handle_params(params, _url, socket) do
    {:noreply, socket |> assign(current: params["c"], shown: @page) |> load()}
  end

  # The newest `shown` records of the collection; "Load older" shows another
  # page, and the count beside it says how many there are in all, so it is
  # read again with them. No collection asked for is the first one.
  defp load(socket) do
    shown = socket.assigns.shown
    collections = Workflows.collections()
    current = socket.assigns.current || (List.first(collections) && elem(hd(collections), 0))
    records = if current, do: Workflows.records(current, limit: shown), else: []
    total = Enum.find_value(collections, 0, fn {c, n} -> c == current && n end)

    assign(socket,
      collections: collections,
      current: current,
      records: records,
      total: total,
      columns: columns(records)
    )
  end

  @impl true
  def handle_event("open", %{"uuid" => uuid}, socket),
    do: {:noreply, assign(socket, open: if(socket.assigns.open == uuid, do: nil, else: uuid))}

  def handle_event("load_older", _, socket),
    do: {:noreply, socket |> assign(shown: socket.assigns.shown + @page) |> load()}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # The record fields worth a column: scalar values present in most records.
  defp columns(records) do
    records
    |> Enum.flat_map(fn r -> for {k, v} <- r.data, scalar?(v), do: k end)
    |> Enum.frequencies()
    |> Enum.sort_by(fn {k, n} -> {-n, k} end)
    |> Enum.take(6)
    |> Enum.map(&elem(&1, 0))
  end

  defp scalar?(v), do: is_binary(v) or is_number(v) or is_boolean(v)

  defp cell(v) when is_binary(v), do: String.slice(v, 0, 80)
  defp cell(nil), do: "—"
  defp cell(v) when is_number(v) or is_boolean(v), do: to_string(v)
  defp cell(v), do: v |> JSON.encode!() |> String.slice(0, 80)

  @impl true
  def render(assigns) do
    ~H"""
    <div class="container mx-auto px-4 py-6 space-y-4">
      <.empty_state
        :if={@collections == []}
        variant="featured"
        icon="hero-archive-box"
        title={gettext("No records yet")}
        description={gettext("A workflow's \"Save record\" node keeps its results here, under a collection name.")}
      />
      <.nav_tabs
        :if={@collections != []}
        variant={:border}
        active_tab={@current}
        tabs={for {c, n} <- @collections, do: %{id: c, label: c, badge: n, patch: Paths.records(c)}}
      />
      <div :if={@records != []} class="overflow-x-auto rounded-box border border-base-300 bg-base-100">
        <table class="table table-sm">
          <thead>
            <tr>
              <th></th>
              <th>{gettext("Key")}</th>
              <th :for={c <- @columns}>{c}</th>
              <th>{gettext("Updated")}</th>
            </tr>
          </thead>
          <tbody>
            <%= for r <- @records do %>
              <tr class="hover:bg-base-200 cursor-pointer" phx-click="open" phx-value-uuid={r.uuid}>
                <td class="w-16">
                  <img :for={u <- Enum.take(file_uuids(r.data), 1)} :if={thumb_url(u)} src={thumb_url(u)} class="h-10 w-10 rounded object-cover" alt="" loading="lazy" />
                </td>
                <td class="font-mono text-xs max-w-40 truncate">{r.key}</td>
                <td :for={c <- @columns} class="text-sm max-w-56 truncate">{cell(r.data[c])}</td>
                <td class="text-xs opacity-60 whitespace-nowrap">{ago(r.updated_at)}</td>
              </tr>
              <tr :if={@open == r.uuid}>
                <td colspan={length(@columns) + 3} class="bg-base-200/50">
                  <.json_block label={gettext("Record")} value={r.data} />
                  <.link :if={r.run_uuid} navigate={Paths.run(r.run_uuid)} class="link text-xs">{gettext("The run that wrote it")}</.link>
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>
      <div :if={@total > length(@records)} class="flex flex-col items-center gap-1 py-2">
        <p id="records-shown" class="text-xs opacity-60">{ngettext("Showing the newest %{shown} of %{count} record.", "Showing the newest %{shown} of %{count} records.", @total, shown: length(@records))}</p>
        <button type="button" id="records-load-older" class="btn btn-sm btn-outline" phx-click="load_older">
          {gettext("Load older")}
        </button>
      </div>
    </div>
    """
  end
end
