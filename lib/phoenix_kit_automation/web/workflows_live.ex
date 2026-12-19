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
       show_archived: false
     )
     |> load()}
  end

  defp load(socket) do
    statuses =
      if socket.assigns.show_archived,
        do: ["draft", "active", "paused", "archived"],
        else: ["draft", "active", "paused"]

    workflows = Workflows.list(statuses: statuses)

    assign(socket,
      workflows: workflows,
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

  def handle_event("toggle_archived", _, socket),
    do: {:noreply, socket |> assign(show_archived: !socket.assigns.show_archived) |> load()}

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
    <div class="container mx-auto px-4 py-6 space-y-4">
      <div class="flex flex-wrap items-center gap-2">
        <p class="flex-1 text-sm text-base-content/70">
          Workflows run nodes in order: a trigger starts them, AI and other modules' nodes do the work, logic nodes route it.
        </p>
        <label class="label cursor-pointer gap-2 text-sm">
          <input type="checkbox" class="toggle toggle-xs" checked={@show_archived} phx-click="toggle_archived" /> Archived
        </label>
        <.link navigate={live_path()} class="btn btn-ghost btn-sm">
          <.icon name="hero-signal" class="w-4 h-4" /> Live threads
        </.link>
        <button :if={@edit} type="button" phx-click="open_create" class="btn btn-primary btn-sm">
          <.icon name="hero-plus" class="w-4 h-4" /> New workflow
        </button>
      </div>

      <div :if={@workflows == []} class="card bg-base-100 border border-base-300">
        <div class="card-body items-center text-center py-12">
          <.icon name="hero-arrows-right-left" class="w-10 h-10 opacity-40" />
          <p class="font-medium">No workflows yet</p>
          <p class="text-sm text-base-content/60">Create one and draw it on the canvas.</p>
        </div>
      </div>

      <div class="grid gap-3 md:grid-cols-2 xl:grid-cols-3">
        <div :for={wf <- @workflows} class="card bg-base-100 border border-base-300" id={"wf-" <> wf.uuid}>
          <div class="card-body p-4 gap-2">
            <div class="flex items-start gap-2">
              <.link navigate={workflow_path(wf)} class="link link-hover font-semibold flex-1 min-w-0 truncate">
                {wf.name}
              </.link>
              <.run_badge status={wf.status} />
            </div>
            <p :if={wf.description not in [nil, ""]} class="text-sm text-base-content/70 line-clamp-2">{wf.description}</p>
            <div class="flex flex-wrap gap-1 text-xs">
              <span :for={t <- trigger_names(wf)} class="badge badge-sm badge-outline">{t}</span>
              <span class="badge badge-sm badge-ghost">{length(Graph.nodes(wf.graph))} nodes</span>
            </div>
            <div class="grid grid-cols-4 gap-1 text-center text-xs mt-1">
              <div class="rounded bg-base-200 py-1">
                <div class="font-semibold">{Map.get(@live, wf.uuid, 0)}</div>
                <div class="opacity-60">live</div>
              </div>
              <div class="rounded bg-base-200 py-1">
                <div class="font-semibold text-success">{count(@stats, wf.uuid, "succeeded")}</div>
                <div class="opacity-60">done 24h</div>
              </div>
              <div class="rounded bg-base-200 py-1">
                <div class="font-semibold text-error">{count(@stats, wf.uuid, "failed")}</div>
                <div class="opacity-60">failed</div>
              </div>
              <div class="rounded bg-base-200 py-1">
                <div class="font-semibold">{money(cost(@stats, wf.uuid))}</div>
                <div class="opacity-60">cost</div>
              </div>
            </div>
            <div class="flex flex-wrap gap-1 mt-1">
              <.link navigate={workflow_path(wf)} class="btn btn-xs btn-ghost">
                <.icon name="hero-pencil-square" class="w-3.5 h-3.5" /> Edit
              </.link>
              <.link navigate={runs_path(%{"workflow" => wf.uuid})} class="btn btn-xs btn-ghost">Runs</.link>
              <button :if={@operate and wf.status != "archived"} type="button" class="btn btn-xs btn-ghost" phx-click="run" phx-value-uuid={wf.uuid}
                title={if wf.status == "active", do: "Run the active version now", else: "Test-run the draft"}>
                <.icon name="hero-play" class="w-3.5 h-3.5" /> {if wf.status == "active", do: "Run", else: "Test run"}
              </button>
              <div class="flex-1"></div>
              <button :if={@edit and wf.status in ["draft", "paused"]} type="button" class="btn btn-xs btn-success btn-outline" phx-click="activate" phx-value-uuid={wf.uuid}>
                Switch on
              </button>
              <button :if={@edit and wf.status == "active"} type="button" class="btn btn-xs btn-outline" phx-click="deactivate" phx-value-uuid={wf.uuid}>
                Switch off
              </button>
              <div :if={@edit} class="dropdown dropdown-end">
                <div tabindex="0" role="button" class="btn btn-xs btn-ghost btn-square" aria-label="More">
                  <.icon name="hero-ellipsis-vertical" class="w-4 h-4" />
                </div>
                <ul tabindex="0" class="dropdown-content menu menu-sm bg-base-100 rounded-box shadow z-10 w-40 border border-base-300">
                  <li><button type="button" phx-click="duplicate" phx-value-uuid={wf.uuid}>Duplicate</button></li>
                  <li>
                    <button type="button" phx-click="archive" phx-value-uuid={wf.uuid}>
                      {if wf.status == "archived", do: "Restore", else: "Archive"}
                    </button>
                  </li>
                  <li>
                    <button type="button" class="text-error" phx-click="delete" phx-value-uuid={wf.uuid}
                      data-confirm={"Delete #{wf.name}? Workflows with runs can only be archived."}>
                      Delete
                    </button>
                  </li>
                </ul>
              </div>
            </div>
          </div>
        </div>
      </div>

      <.modal show={@creating} on_close="close_create" id="automation-create">
        <:title>New workflow</:title>
        <form id="automation-create-form" phx-submit="create" class="space-y-3">
          <label class="form-control">
            <span class="label-text text-sm">Start from</span>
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
