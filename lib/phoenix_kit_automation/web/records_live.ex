defmodule PhoenixKitAutomation.Web.RecordsLive do
  @moduledoc "What \"Save record\" nodes kept, by collection: the results workflows produce."
  use PhoenixKitWeb, :live_view

  import PhoenixKitAutomation.Web.Helpers

  alias PhoenixKitAutomation.Workflows

  @impl true
  def mount(_params, _session, socket),
    do: {:ok, assign(socket, page_title: "Records", open: nil)}

  @impl true
  def handle_params(params, _url, socket) do
    collections = Workflows.collections()
    current = params["c"] || (List.first(collections) && elem(List.first(collections), 0))
    records = if current, do: Workflows.records(current, limit: 200), else: []

    {:noreply,
     assign(socket,
       collections: collections,
       current: current,
       records: records,
       columns: columns(records)
     )}
  end

  @impl true
  def handle_event("open", %{"uuid" => uuid}, socket),
    do: {:noreply, assign(socket, open: if(socket.assigns.open == uuid, do: nil, else: uuid))}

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
  defp cell(v), do: v |> Jason.encode!() |> String.slice(0, 80)

  @impl true
  def render(assigns) do
    ~H"""
    <div class="container mx-auto px-4 py-6 space-y-4">
      <div :if={@collections == []} class="card bg-base-100 border border-base-300">
        <div class="card-body items-center text-center py-10">
          <.icon name="hero-archive-box" class="w-10 h-10 opacity-40" />
          <p class="font-medium">No records yet</p>
          <p class="text-sm opacity-60">A workflow's "Save record" node keeps its results here, under a collection name.</p>
        </div>
      </div>
      <div :if={@collections != []} class="flex flex-wrap gap-1">
        <.link :for={{c, n} <- @collections} patch={records_path(c)} class={["btn btn-sm", c == @current && "btn-primary", c != @current && "btn-ghost"]}>
          {c} <span class="badge badge-sm">{n}</span>
        </.link>
      </div>
      <div :if={@records != []} class="overflow-x-auto rounded-box border border-base-300 bg-base-100">
        <table class="table table-sm">
          <thead>
            <tr>
              <th></th>
              <th>Key</th>
              <th :for={c <- @columns}>{c}</th>
              <th>Updated</th>
            </tr>
          </thead>
          <tbody>
            <%= for r <- @records do %>
              <tr class="hover cursor-pointer" phx-click="open" phx-value-uuid={r.uuid}>
                <td class="w-16">
                  <img :for={u <- Enum.take(file_uuids(r.data), 1)} :if={thumb_url(u)} src={thumb_url(u)} class="h-10 w-10 rounded object-cover" alt="" loading="lazy" />
                </td>
                <td class="font-mono text-xs max-w-40 truncate">{r.key}</td>
                <td :for={c <- @columns} class="text-sm max-w-56 truncate">{cell(r.data[c])}</td>
                <td class="text-xs opacity-60 whitespace-nowrap">{ago(r.updated_at)}</td>
              </tr>
              <tr :if={@open == r.uuid}>
                <td colspan={length(@columns) + 3} class="bg-base-200/50">
                  <.json_block label="Record" value={r.data} />
                  <.link :if={r.run_uuid} navigate={run_path(r.run_uuid)} class="link text-xs">The run that wrote it</.link>
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>
    </div>
    """
  end
end
