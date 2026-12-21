defmodule PhoenixKitAutomation.Web.WorkflowsLive do
  @moduledoc "The workflows: list, create, switch on and off, run by hand, duplicate, delete."
  use PhoenixKitWeb, :live_view

  import PhoenixKitAutomation.Web.Helpers

  alias PhoenixKitAutomation.{Engine, Graph, Templates, Workflows}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Engine.subscribe()

    {:ok,
     socket
     |> assign(
       page_title: "Workflows",
       templates: Templates.list(),
       creating: false,
       create_error: nil,
       view_mode: "active"
     )
     |> load()}
  end

  defp load(socket) do
    statuses =
      if socket.assigns.view_mode == "archived",
        do: ["archived"],
        else: ["draft", "active", "paused"]

    workflows = Workflows.list(statuses: statuses)

    assign(socket,
      workflows: workflows,
      archived_count: length(Workflows.list(statuses: ["archived"])),
      stats: Workflows.run_stats(24),
      live: Workflows.live_runs() |> Enum.frequencies_by(& &1.workflow_uuid)
    )
  end

  @impl true
  def handle_info({:automation_run, _, _, _}, socket), do: {:noreply, schedule_reload(socket)}

  def handle_info({:automation_workflow_changed, _}, socket),
    do: {:noreply, schedule_reload(socket)}

  def handle_info(:reload, socket), do: {:noreply, socket |> assign(reload_timer: nil) |> load()}
  def handle_info(_, socket), do: {:noreply, socket}

  defp schedule_reload(socket) do
    if socket.assigns[:reload_timer],
      do: socket,
      else: assign(socket, reload_timer: Process.send_after(self(), :reload, 500))
  end

  @impl true
  def handle_event("open_create", _, socket),
    do: {:noreply, assign(socket, creating: edit?(socket), create_error: nil)}

  def handle_event("close_create", _, socket), do: {:noreply, assign(socket, creating: false)}

  def handle_event("create", %{"name" => name} = params, socket) when is_binary(name) do
    desc = if is_binary(params["description"]), do: params["description"], else: ""

    if edit?(socket) do
      template = params["template"] not in [nil, ""] && Templates.get(params["template"])
      name = if String.trim(name) == "" and template, do: template.name, else: String.trim(name)
      desc = if String.trim(desc || "") == "" and template, do: template.description, else: desc

      with {:ok, wf} <- Workflows.create(%{name: name, description: desc}, actor(socket)),
           {:ok, wf} <- maybe_template(wf, template) do
        {:noreply, push_navigate(socket, to: workflow_path(wf))}
      else
        {:error, cs} -> {:noreply, assign(socket, create_error: first_error(cs))}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("switch_view", %{"tab" => mode}, socket) when mode in ["active", "archived"],
    do: {:noreply, socket |> assign(view_mode: mode) |> load()}

  def handle_event("switch_view", _, socket), do: {:noreply, socket}

  def handle_event("activate", %{"uuid" => uuid}, socket) do
    with true <- edit?(socket), %{} = wf <- Workflows.get(uuid) do
      case Workflows.activate(wf, actor(socket)) do
        {:ok, _} ->
          {:noreply, socket |> put_flash(:info, "#{wf.name} is on.") |> load()}

        {:error, problems} when is_list(problems) ->
          {:noreply,
           put_flash(
             socket,
             :error,
             "#{wf.name} can't be switched on: " <> problems_text(problems)
           )}

        {:error, other} ->
          {:noreply, put_flash(socket, :error, "Couldn't switch it on: #{inspect(other)}")}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("deactivate", %{"uuid" => uuid}, socket) do
    with true <- edit?(socket), %{} = wf <- Workflows.get(uuid) do
      case Workflows.deactivate(wf, actor(socket)) do
        {:ok, _} ->
          {:noreply,
           socket |> put_flash(:info, "#{wf.name} is off. Runs already going carry on.") |> load()}

        {:error, reason} ->
          {:noreply,
           socket |> put_flash(:error, "Couldn't switch it off: #{reason_text(reason)}") |> load()}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("run", %{"uuid" => uuid}, socket) do
    with true <- operate?(socket),
         %{status: status} = wf when status != "archived" <- Workflows.get(uuid) do
      case Workflows.run_now(wf, %{}, actor: actor(socket), draft: wf.status != "active") do
        {:ok, run} ->
          {:noreply, push_navigate(socket, to: run_path(run))}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Couldn't start a run: #{reason_text(reason)}")}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("duplicate", %{"uuid" => uuid}, socket) do
    with true <- edit?(socket),
         %{} = wf <- Workflows.get(uuid),
         {:ok, copy} <- Workflows.duplicate(wf, actor(socket)) do
      {:noreply, push_navigate(socket, to: workflow_path(copy))}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("archive", %{"uuid" => uuid}, socket) do
    with true <- edit?(socket), %{} = wf <- Workflows.get(uuid) do
      result =
        if wf.status == "archived",
          do: Workflows.update(wf, %{status: "draft"}),
          else: Workflows.archive(wf)

      case result do
        {:ok, _} ->
          {:noreply, load(socket)}

        {:error, reason} ->
          {:noreply,
           socket |> put_flash(:error, "That didn't work: #{reason_text(reason)}") |> load()}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("delete", %{"uuid" => uuid}, socket) do
    with true <- edit?(socket), %{} = wf <- Workflows.get(uuid) do
      case Workflows.delete(wf) do
        {:ok, _} -> {:noreply, socket |> put_flash(:info, "Deleted #{wf.name}.") |> load()}
        {:error, _} -> {:noreply, put_flash(socket, :error, "It has runs; archive it instead.")}
      end
    else
      _ -> {:noreply, socket}
    end
  rescue
    _ -> {:noreply, put_flash(socket, :error, "It has runs; archive it instead.")}
  end

  def problems_text(problems) do
    problems |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.take(3) |> Enum.join("; ")
  end

  def reason_text(:no_trigger), do: "the workflow has no trigger"
  def reason_text({:no_trigger, _}), do: "the workflow has no trigger"
  def reason_text(r) when is_atom(r), do: r |> Atom.to_string() |> String.replace("_", " ")
  def reason_text(%Ecto.Changeset{} = cs), do: first_error(cs)
  def reason_text(r), do: inspect(r, limit: 4)

  defp first_error(cs) do
    Enum.map_join(cs.errors, ", ", fn {f, {msg, _}} -> "#{f} #{msg}" end)
  end

  defp count(stats, uuid, status) do
    stats
    |> Map.get(uuid, [])
    |> Enum.filter(&(elem(&1, 0) == status))
    |> Enum.map(&elem(&1, 1))
    |> Enum.sum()
  end

  defp cost(stats, uuid) do
    stats
    |> Map.get(uuid, [])
    |> Enum.reduce(Decimal.new(0), fn {_, _, c}, acc -> Decimal.add(acc, c || 0) end)
  end

  defp trigger_names(wf) do
    reg = PhoenixKitAutomation.Registry.all()

    wf.graph
    |> Graph.nodes()
    |> Enum.filter(&match?(%{kind: :trigger}, reg[&1["type"]]))
    |> Enum.map(&reg[&1["type"]].name)
    |> Enum.uniq()
  end

  defp maybe_template(wf, false), do: {:ok, wf}
  defp maybe_template(wf, nil), do: {:ok, wf}
  defp maybe_template(wf, template), do: Workflows.save_graph(wf, Templates.graph(template.key))

  @impl true
  def render(assigns) do
    assigns = assign(assigns, edit: edit?(assigns), operate: operate?(assigns))

    ~H"""
    <div class="container flex-col mx-auto px-4 py-6">
    <div class="space-y-2 sm:space-y-3">
      <%= if @workflows == [] and @view_mode == "active" and @archived_count == 0 do %>
        <.empty_state
          variant="featured"
          icon="hero-arrows-right-left"
          title="No workflows yet"
          description="A workflow starts from a trigger, has AI and other modules' nodes do the work, and logic nodes route each item."
        >
          <.button :if={@edit} type="button" phx-click="open_create" size="sm">
            <.icon name="hero-plus" class="w-4 h-4 mr-1" /> New workflow
          </.button>
        </.empty_state>
      <% else %>
        <.nav_tabs
          :if={@archived_count > 0 or @view_mode == "archived"}
          variant={:border}
          active_tab={@view_mode}
          on_change="switch_view"
          tabs={[%{id: "active", label: "Workflows"}, %{id: "archived", label: "Archived"}]}
        />

        <%!-- Columns follow the grid's own width (a size container), as on
              Publishing: two from 56rem, three from 84rem. --%>
        <div class="@container">
          <div class="grid gap-3 sm:gap-4 @4xl:grid-cols-2 @[84rem]:grid-cols-3 @4xl:auto-rows-fr">
            <div
              :for={wf <- @workflows}
              id={"wf-" <> wf.uuid}
              class={[
                "card min-w-0 bg-base-100 shadow-sm border transition h-full",
                if(@view_mode == "archived",
                  do: "border-dashed border-base-300 bg-base-200/40",
                  else: "border-base-200 hover:border-primary/60"
                )
              ]}
            >
              <div class="card-body p-3 sm:p-6 space-y-1.5 sm:space-y-4 h-full flex flex-col">
                <div class="min-w-0 space-y-0.5 sm:space-y-1">
                  <div class="flex items-start gap-2">
                    <h3 class="flex-1 min-w-0 text-lg sm:text-xl font-semibold text-base-content wrap-anywhere line-clamp-2" title={wf.name}>
                      <.link navigate={workflow_path(wf)} class="hover:text-primary transition-colors">{wf.name}</.link>
                    </h3>
                    <.run_badge status={wf.status} />
                  </div>
                  <p class="text-xs text-base-content/50 truncate">
                    {Enum.join(trigger_names(wf), ", ")}{if trigger_names(wf) != [], do: " · "}{length(Graph.nodes(wf.graph))} nodes
                  </p>
                  <p :if={wf.description not in [nil, ""]} class="hidden sm:block text-sm text-base-content/70 line-clamp-2" title={wf.description}>
                    {wf.description}
                  </p>
                </div>

                <div class="grid grid-cols-4 gap-1.5 sm:gap-3">
                  <div class={["rounded-lg px-1.5 py-1 sm:px-3 sm:py-2 text-center", if(Map.get(@live, wf.uuid, 0) > 0, do: "bg-info/10", else: "bg-base-200/60")]}>
                    <p class={["text-[10px] sm:text-xs uppercase tracking-wide", if(Map.get(@live, wf.uuid, 0) > 0, do: "text-info", else: "text-base-content/60")]}>Live</p>
                    <p class={["text-sm sm:text-base font-semibold", if(Map.get(@live, wf.uuid, 0) > 0, do: "text-info", else: "text-base-content")]}>{Map.get(@live, wf.uuid, 0)}</p>
                  </div>
                  <div class="rounded-lg bg-success/10 px-1.5 py-1 sm:px-3 sm:py-2 text-center">
                    <p class="text-[10px] sm:text-xs uppercase tracking-wide text-success" title="Finished in the last 24 hours">Done 24h</p>
                    <p class="text-sm sm:text-base font-semibold text-success">{count(@stats, wf.uuid, "succeeded")}</p>
                  </div>
                  <div class={["rounded-lg px-1.5 py-1 sm:px-3 sm:py-2 text-center", if(count(@stats, wf.uuid, "failed") > 0, do: "bg-error/10", else: "bg-base-200/60")]}>
                    <p class={["text-[10px] sm:text-xs uppercase tracking-wide", if(count(@stats, wf.uuid, "failed") > 0, do: "text-error", else: "text-base-content/60")]}>Failed</p>
                    <p class={["text-sm sm:text-base font-semibold", if(count(@stats, wf.uuid, "failed") > 0, do: "text-error", else: "text-base-content")]}>{count(@stats, wf.uuid, "failed")}</p>
                  </div>
                  <div class="rounded-lg bg-base-200/60 px-1.5 py-1 sm:px-3 sm:py-2 text-center">
                    <p class="text-[10px] sm:text-xs uppercase tracking-wide text-base-content/60" title="Cost in the last 24 hours">Cost 24h</p>
                    <p class="text-sm sm:text-base font-semibold text-base-content truncate">{money(cost(@stats, wf.uuid))}</p>
                  </div>
                </div>

                <%!-- One row: Edit filled, the rest outlined, the menu at the
                      far end; below 24rem the buttons show their icons only. --%>
                <div class="@container flex flex-nowrap items-center gap-1.5 mt-auto min-w-0">
                  <%= if @view_mode == "active" do %>
                    <.button navigate={workflow_path(wf)} variant="primary" size="xs" class="shrink min-w-0" aria-label="Edit">
                      <.icon name="hero-pencil-square" class="w-4 h-4 shrink-0" />
                      <span class="hidden @[24rem]:inline truncate">Edit</span>
                    </.button>
                    <.button navigate={runs_path(%{"workflow" => wf.uuid})} variant="outline" size="xs" class="shrink min-w-0" aria-label="Runs">
                      <.icon name="hero-queue-list" class="w-4 h-4 shrink-0" />
                      <span class="hidden @[24rem]:inline truncate">Runs</span>
                    </.button>
                    <.button
                      :if={@operate}
                      type="button"
                      phx-click="run"
                      phx-value-uuid={wf.uuid}
                      variant="outline"
                      size="xs"
                      class="shrink min-w-0"
                      aria-label={if wf.status == "active", do: "Run now", else: "Test run"}
                      title={if wf.status == "active", do: "Run the active version now", else: "Test-run the draft"}
                    >
                      <.icon name="hero-play" class="w-4 h-4 shrink-0" />
                      <span class="hidden @[24rem]:inline truncate">{if wf.status == "active", do: "Run now", else: "Test run"}</span>
                    </.button>
                    <.button
                      :if={@edit and wf.status in ["draft", "paused"]}
                      type="button"
                      phx-click="activate"
                      phx-value-uuid={wf.uuid}
                      variant="success"
                      size="xs"
                      class="shrink min-w-0"
                    >
                      <.icon name="hero-power" class="w-4 h-4 shrink-0" />
                      <span class="hidden @[24rem]:inline truncate">Switch on</span>
                    </.button>
                    <.button
                      :if={@edit and wf.status == "active"}
                      type="button"
                      phx-click="deactivate"
                      phx-value-uuid={wf.uuid}
                      variant="outline"
                      size="xs"
                      class="shrink min-w-0"
                    >
                      <.icon name="hero-power" class="w-4 h-4 shrink-0" />
                      <span class="hidden @[24rem]:inline truncate">Switch off</span>
                    </.button>
                    <div :if={@edit} class="dropdown dropdown-end ml-auto shrink-0">
                      <div tabindex="0" role="button" class="btn btn-xs btn-ghost btn-square" aria-label="More">
                        <.icon name="hero-ellipsis-vertical" class="w-4 h-4" />
                      </div>
                      <ul tabindex="0" class="dropdown-content menu menu-sm bg-base-100 rounded-box shadow z-10 w-40 border border-base-300">
                        <li><button type="button" phx-click="duplicate" phx-value-uuid={wf.uuid}>Duplicate</button></li>
                        <li><button type="button" phx-click="archive" phx-value-uuid={wf.uuid}>Archive</button></li>
                      </ul>
                    </div>
                  <% else %>
                    <.button :if={@edit} type="button" phx-click="archive" phx-value-uuid={wf.uuid} variant="primary" size="xs" class="shrink min-w-0" aria-label="Restore">
                      <.icon name="hero-arrow-uturn-left" class="w-4 h-4 shrink-0" />
                      <span class="hidden @[24rem]:inline truncate">Restore</span>
                    </.button>
                    <.button navigate={runs_path(%{"workflow" => wf.uuid})} variant="outline" size="xs" class="shrink min-w-0" aria-label="Runs">
                      <.icon name="hero-queue-list" class="w-4 h-4 shrink-0" />
                      <span class="hidden @[24rem]:inline truncate">Runs</span>
                    </.button>
                    <%!-- Irreversible: a dialog, set apart at the far end. --%>
                    <.button
                      :if={@edit}
                      type="button"
                      phx-click="delete"
                      phx-value-uuid={wf.uuid}
                      variant="ghost"
                      size="xs"
                      class="ml-auto shrink min-w-0 text-error hover:bg-error/10"
                      data-confirm={"Delete #{wf.name} for good? A workflow that has runs can only stay archived."}
                      aria-label="Delete forever"
                    >
                      <.icon name="hero-trash" class="w-4 h-4 shrink-0" />
                      <span class="hidden @[24rem]:inline truncate">Delete forever</span>
                    </.button>
                  <% end %>
                </div>
              </div>
            </div>

            <%!-- The create action lives in the grid, a ghost card closing the
                  row, as Publishing's "Create Publishing Group". --%>
            <button
              :if={@edit and @view_mode == "active"}
              type="button"
              phx-click="open_create"
              aria-label="New workflow"
              class="card h-full min-h-40 border-2 border-dashed border-base-content/25 bg-base-200/40 shadow-none transition hover:border-primary/70 hover:bg-base-100 group"
            >
              <div class="card-body h-full items-center justify-center gap-2 text-base-content/70 transition-colors group-hover:text-primary">
                <.icon name="hero-plus" class="w-10 h-10" />
                <span class="text-sm font-medium">New workflow</span>
              </div>
            </button>
          </div>
        </div>

        <.empty_state
          :if={@workflows == [] and @view_mode == "archived"}
          icon="hero-archive-box"
          title="Nothing archived"
        />
      <% end %>
    </div>

      <.modal show={@creating} on_close="close_create" id="automation-create">
        <:title>New workflow</:title>
        <form id="automation-create-form" phx-submit="create" class="space-y-3">
          <label class="flex flex-col gap-1">
            <span class="text-sm">Start from</span>
            <select name="template" class="select select-bordered w-full">
              <option value="">An empty workflow</option>
              <option :for={t <- @templates} value={t.key} disabled={!t.available}>
                {t.name}{if !t.available, do: " (needs " <> Enum.join(t.missing, ", ") <> ")"}
              </option>
            </select>
          </label>
          <input type="text" name="name" placeholder="Name (the template's when empty)" class="input input-bordered w-full" autofocus />
          <textarea name="description" rows="2" placeholder="What it does (optional)" class="textarea textarea-bordered w-full"></textarea>
          <p :if={@create_error} class="text-error text-sm">{@create_error}</p>
          <div class="flex justify-end gap-2">
            <button type="button" class="btn btn-ghost" phx-click="close_create">Cancel</button>
            <button type="submit" class="btn btn-primary">Create and edit</button>
          </div>
        </form>
      </.modal>
    </div>
    """
  end
end
