defmodule PhoenixKitAutomation.Web.WorkflowsLive do
  @moduledoc "The workflows: list, create, switch on and off, run by hand, duplicate, delete."
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitAutomation.Gettext

  import PhoenixKitAutomation.Web.Helpers

  alias PhoenixKitAutomation.{Engine, Graph, Log, NodeWords, Templates, Workflows}
  alias PhoenixKitAutomation.Paths
  alias PhoenixKitAutomation.Schemas.Workflow

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Engine.subscribe()

    {:ok,
     socket
     |> assign(
       page_title: gettext("Workflows"),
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
      live: Workflows.live_counts(),
      breakdown: Workflows.live_breakdown()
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
        {:noreply, push_navigate(socket, to: Paths.workflow(wf))}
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

  # A workflow never switched on asks how its trigger should run first, in
  # the editor; one switched off before goes back on as it was: with the
  # version it ran, not the draft (that is published from the editor).
  def handle_event("activate", %{"uuid" => uuid}, socket) do
    with true <- edit?(socket), %{} = wf <- Workflows.get(uuid) do
      case wf.active_version_uuid && Workflows.reactivate(wf, actor(socket)) do
        nil ->
          {:noreply, push_navigate(socket, to: Paths.workflow(wf) <> "?switch_on=1")}

        {:ok, _} ->
          {:noreply,
           socket
           |> put_flash(
             :info,
             gettext("%{name} is on, with the version it ran before.", name: wf.name)
           )
           |> load()}

        {:error, problems} when is_list(problems) ->
          {:noreply,
           put_flash(
             socket,
             :error,
             gettext("%{name} can't be switched on: %{problems}",
               name: wf.name,
               problems: problems_text(problems)
             )
           )}

        {:error, :changed} ->
          {:noreply,
           socket
           |> put_flash(
             :error,
             gettext("%{name} was published meanwhile: nothing was changed.", name: wf.name)
           )
           |> load()}

        {:error, other} ->
          {:noreply, put_flash(socket, :error, switch_on_error(other, wf.uuid))}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("deactivate", %{"uuid" => uuid}, socket) do
    with true <- edit?(socket), %{} = wf <- Workflows.get(uuid) do
      case Workflows.deactivate(wf, actor(socket)) do
        {:ok, _} ->
          text = gettext("%{name} is off. Runs already going carry on.", name: wf.name)
          {:noreply, socket |> put_flash(:info, text) |> load()}

        {:error, reason} ->
          {:noreply,
           socket
           |> put_flash(
             :error,
             gettext("Couldn't switch it off: %{reason}",
               reason: reason_text(reason, "switching off #{wf.uuid}")
             )
           )
           |> load()}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("run", %{"uuid" => uuid}, socket) do
    with true <- operate?(socket),
         %{status: status} = wf when status != "archived" <- Workflows.get(uuid) do
      # The version it runs (or ran, while it is off); the draft only for a
      # workflow never switched on, which has no other.
      case Workflows.run_now(wf, %{}, actor: actor(socket), draft: is_nil(wf.active_version_uuid)) do
        {:ok, run} ->
          {:noreply, push_navigate(socket, to: Paths.run(run))}

        {:error, reason} ->
          text = reason_text(reason, "starting a run of #{wf.uuid}")

          {:noreply,
           put_flash(socket, :error, gettext("Couldn't start a run: %{reason}", reason: text))}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("duplicate", %{"uuid" => uuid}, socket) do
    with true <- edit?(socket),
         %{} = wf <- Workflows.get(uuid),
         {:ok, copy} <- Workflows.duplicate(wf, actor(socket)) do
      {:noreply, push_navigate(socket, to: Paths.workflow(copy))}
    else
      {:error, :damaged_graph = reason} ->
        text = reason_text(reason, "copying a workflow")
        {:noreply, put_flash(socket, :error, failed_text(text))}

      _ ->
        {:noreply, socket}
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
          text = reason_text(reason, "archiving or restoring #{wf.uuid}")
          {:noreply, socket |> put_flash(:error, failed_text(text)) |> load()}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("delete", %{"uuid" => uuid}, socket) do
    with true <- edit?(socket), %{} = wf <- Workflows.get(uuid) do
      case Workflows.delete(wf) do
        {:ok, _} ->
          {:noreply,
           socket |> put_flash(:info, gettext("Deleted %{name}.", name: wf.name)) |> load()}

        {:error, :has_runs} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             gettext(
               "%{name} has runs, so it stays archived. To remove its runs, restore it, tick Delete finished runs automatically in its settings and set the days to keep them (at least 1). Finished runs older than that go within the hour, newer ones once they reach that age; when none is left it can be deleted.",
               name: wf.name
             )
           )}

        {:error, reason} ->
          text = reason_text(reason, "deleting #{wf.uuid}")
          {:noreply, put_flash(socket, :error, failed_text(text))}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  def problems_text(problems) do
    problems |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.take(3) |> Enum.join("; ")
  end

  @doc "Why an operation on a workflow failed; `what` names it in the log."
  def reason_text(:no_trigger, _what), do: gettext("the workflow has no trigger")
  def reason_text({:no_trigger, _}, _what), do: gettext("the workflow has no trigger")
  def reason_text(:not_found, _what), do: gettext("the workflow no longer exists")
  def reason_text(:version_not_found, _what), do: gettext("the version it runs is gone")
  def reason_text(:damaged_graph, _what), do: gettext("its saved graph is damaged")

  def reason_text({:not_a_trigger, _}, _what),
    do: gettext("its trigger is not in that version")

  def reason_text(problems, _what) when is_list(problems), do: problems_text(problems)

  def reason_text(%Ecto.Changeset{} = cs, what),
    do: if(gone?(cs), do: reason_text(:not_found, what), else: first_error(cs))

  def reason_text(reason, what) do
    Log.failure(what, reason)
    gettext("the server log says what kind of failure it was")
  end

  defp failed_text(reason), do: gettext("That didn't work: %{reason}", reason: reason)

  # The runs going, in the three parts the engine tells apart: working
  # (holding a slot), waiting for a person (no slot) and queued.
  defp breakdown_text(%{working: w, waiting: a, queued: q}) do
    [
      {w, ngettext("%{count} running", "%{count} running", w)},
      {a, ngettext("%{count} waiting for a person", "%{count} waiting for a person", a)},
      {q, ngettext("%{count} queued", "%{count} queued", q)}
    ]
    |> Enum.filter(fn {n, _} -> n > 0 end)
    |> Enum.map_join(" · ", &elem(&1, 1))
  end

  # The opt-in cap ("Runs waiting for a person, at most") is reached and
  # runs are queued behind it.
  defp capped_text(%Workflow{} = wf, %{waiting: a, queued: q}) when q > 0 do
    case Engine.max_waiting(wf.settings) do
      cap when is_integer(cap) and a >= cap ->
        ngettext(
          "No new run starts while %{count} waits for a person: the limit is %{cap} (Settings in the editor).",
          "No new run starts while %{count} wait for a person: the limit is %{cap} (Settings in the editor).",
          a,
          cap: cap
        )

      _ ->
        nil
    end
  end

  defp capped_text(_wf, _counts), do: nil

  defp first_error(cs) do
    Enum.map_join(cs.errors, ", ", fn {f, {msg, opts}} ->
      "#{field_word(f)} #{error_word(msg, opts)}"
    end)
  end

  defp field_word(:name), do: pgettext("field", "name")
  defp field_word(:description), do: pgettext("field", "description")
  defp field_word(field), do: to_string(field)

  # Ecto's own messages are in core's "errors" catalogue.
  defp error_word(msg, opts) do
    case opts[:count] do
      nil -> Gettext.dgettext(PhoenixKitWeb.Gettext, "errors", msg, opts)
      count -> Gettext.dngettext(PhoenixKitWeb.Gettext, "errors", msg, msg, count, opts)
    end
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

  # "New Instagram media (every day at 03:00)" for a trigger on a schedule.
  defp trigger_names(wf) do
    reg = PhoenixKitAutomation.Registry.all()

    wf.graph
    |> Graph.nodes()
    |> Enum.filter(&match?(%{kind: :trigger}, reg[&1["type"]]))
    |> Enum.map(fn node ->
      name = NodeWords.translate(reg[node["type"]]).name

      case {node["type"], PhoenixKitAutomation.Triggers.run_mode(node)} do
        {"automation.schedule", {_, cron}} ->
          PhoenixKitAutomation.Cron.describe(cron)

        {_, {:schedule, cron}} ->
          gettext("%{name} (%{schedule})",
            name: name,
            schedule: String.downcase(PhoenixKitAutomation.Cron.describe(cron))
          )

        _ ->
          name
      end
    end)
    |> Enum.uniq()
  end

  defp maybe_template(wf, false), do: {:ok, wf}
  defp maybe_template(wf, nil), do: {:ok, wf}
  defp maybe_template(wf, template), do: Workflows.save_graph(wf, Templates.graph(template.key))

  attr(:wf, :map, required: true)
  attr(:id_prefix, :string, required: true)

  # On and Off, Projects' status menu items: a dot in the status's colour,
  # the current one checked and not clickable. A draft that was never
  # switched on shows "Draft" as its current state above the two.
  defp status_items(assigns) do
    ~H"""
    <li :if={@wf.status == "draft"} role="none">
      <span class={[menu_item_class(), "cursor-default hover:bg-transparent"]}>
        <span class="inline-block w-2.5 h-2.5 rounded-full shrink-0 bg-base-content/30"></span>
        <span class="flex-1">{gettext("Draft")}</span>
        <.icon name="hero-check" class="w-4 h-4 text-primary" />
      </span>
    </li>
    <li :for={{status, label, hint, event, dot} <- status_choices()} role="none">
      <button
        type="button"
        id={"wf-status-#{@id_prefix}-#{@wf.uuid}-#{status}"}
        role="menuitemradio"
        aria-checked={to_string(@wf.status == status)}
        disabled={@wf.status == status}
        phx-click={event}
        phx-value-uuid={@wf.uuid}
        title={hint}
        class={[menu_item_class(), "disabled:cursor-default disabled:hover:bg-transparent"]}
      >
        <span class={["inline-block w-2.5 h-2.5 rounded-full shrink-0", dot]}></span>
        <span class="flex-1">{label}</span>
        <.icon :if={@wf.status == status} name="hero-check" class="w-4 h-4 text-primary" />
      </button>
    </li>
    """
  end

  defp status_choices do
    [
      {"active", gettext("On"), gettext("Runs whenever its trigger fires"), "activate",
       "bg-success"},
      {"paused", gettext("Off"), gettext("Stops starting new runs; runs already going carry on"),
       "deactivate", "bg-warning"}
    ]
  end

  # Archiving takes a workflow off the list at once; one that is on also stops.
  defp archive_confirm(%{status: "active"} = wf),
    do:
      gettext(
        "Archive %{name}? It is on: it stops starting runs (runs already going carry on) and moves to Archived. Restoring it brings it back as a draft, switched off.",
        name: wf.name
      )

  defp archive_confirm(wf),
    do:
      gettext("Archive %{name}? It moves to Archived, where it can be restored as a draft.",
        name: wf.name
      )

  # "needs the Instagram module", "needs the Instagram and AI modules".
  defp needs_text(names) do
    ngettext(
      "needs the %{modules} module",
      "needs the %{modules} modules",
      length(names),
      modules: names_text(names)
    )
  end

  defp names_text([one]), do: one

  defp names_text(names) do
    {init, [last]} = Enum.split(names, -1)
    gettext("%{list} and %{last}", list: Enum.join(init, ", "), last: last)
  end

  defp menu_item_class,
    do:
      "flex items-center gap-2 px-3 py-2 rounded-lg text-sm w-full text-left hover:bg-base-200 transition-colors cursor-pointer"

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
          title={gettext("No workflows yet")}
          description={gettext("A workflow starts from a trigger, has AI and other modules' nodes do the work, and logic nodes route each item.")}
        >
          <.button :if={@edit} type="button" phx-click="open_create" size="sm">
            <.icon name="hero-plus" class="w-4 h-4 mr-1" /> {gettext("New workflow")}
          </.button>
        </.empty_state>
      <% else %>
        <.nav_tabs
          :if={@archived_count > 0 or @view_mode == "archived"}
          variant={:border}
          active_tab={@view_mode}
          on_change="switch_view"
          tabs={[%{id: "active", label: gettext("Workflows")}, %{id: "archived", label: gettext("Archived")}]}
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
                      <.link navigate={Paths.workflow(wf)} class="hover:text-primary transition-colors">{wf.name}</.link>
                    </h3>
                    <%!-- The status is its own menu, as on Projects' tasks:
                          the choices with a dot, the current one checked. --%>
                    <div :if={@edit and wf.status != "archived"} class="dropdown dropdown-end shrink-0">
                      <div tabindex="0" role="button" title={gettext("Change status")} class="cursor-pointer">
                        <.workflow_badge status={wf.status} />
                      </div>
                      <ul tabindex="0" role="menu" class="dropdown-content z-30 mt-1 min-w-[13rem] rounded-box bg-base-100 border border-base-200 shadow-xl p-1">
                        <.status_items wf={wf} id_prefix="badge" />
                      </ul>
                    </div>
                    <.workflow_badge :if={!@edit or wf.status == "archived"} status={wf.status} />
                  </div>
                  <p class="text-xs text-base-content/60 truncate">
                    <%= case trigger_names(wf) do %>
                      <% [] -> %>{gettext("No trigger yet")}
                      <% names -> %>{gettext("Starts on: %{triggers}", triggers: Enum.join(names, ", "))}
                    <% end %>
                    · {ngettext("%{count} step", "%{count} steps", length(Graph.nodes(wf.graph)))}
                  </p>
                  <p :if={wf.description not in [nil, ""]} class="hidden sm:block text-sm text-base-content/70 line-clamp-2" title={wf.description}>
                    {wf.description}
                  </p>
                </div>

                <div class="grid grid-cols-4 gap-1.5 sm:gap-3">
                  <div class={["rounded-lg px-1.5 py-1 sm:px-3 sm:py-2 text-center", if(Map.get(@live, wf.uuid, 0) > 0, do: "bg-info/10", else: "bg-base-200/60")]}>
                    <p class={["text-[10px] sm:text-xs uppercase tracking-wide", if(Map.get(@live, wf.uuid, 0) > 0, do: "text-info", else: "text-base-content/60")]}>{gettext("Live")}</p>
                    <p class={["text-sm sm:text-base font-semibold", if(Map.get(@live, wf.uuid, 0) > 0, do: "text-info", else: "text-base-content")]}>{Map.get(@live, wf.uuid, 0)}</p>
                  </div>
                  <div class="rounded-lg bg-success/10 px-1.5 py-1 sm:px-3 sm:py-2 text-center">
                    <p class="text-[10px] sm:text-xs uppercase tracking-wide text-success" title={gettext("Finished in the last 24 hours")}>{gettext("Done 24h")}</p>
                    <p class="text-sm sm:text-base font-semibold text-success">{count(@stats, wf.uuid, "succeeded")}</p>
                  </div>
                  <div class={["rounded-lg px-1.5 py-1 sm:px-3 sm:py-2 text-center", if(count(@stats, wf.uuid, "failed") > 0, do: "bg-error/10", else: "bg-base-200/60")]}>
                    <p class={["text-[10px] sm:text-xs uppercase tracking-wide", if(count(@stats, wf.uuid, "failed") > 0, do: "text-error", else: "text-base-content/60")]}>{pgettext("tile", "Failed")}</p>
                    <p class={["text-sm sm:text-base font-semibold", if(count(@stats, wf.uuid, "failed") > 0, do: "text-error", else: "text-base-content")]}>{count(@stats, wf.uuid, "failed")}</p>
                  </div>
                  <div class="rounded-lg bg-base-200/60 px-1.5 py-1 sm:px-3 sm:py-2 text-center">
                    <p class="text-[10px] sm:text-xs uppercase tracking-wide text-base-content/60" title={gettext("Cost in the last 24 hours")}>{gettext("Cost 24h")}</p>
                    <p class="text-sm sm:text-base font-semibold text-base-content truncate">{money(cost(@stats, wf.uuid))}</p>
                  </div>
                </div>

                <p :if={@breakdown[wf.uuid]} id={"wf-live-" <> wf.uuid} class="text-xs text-base-content/70">
                  {breakdown_text(@breakdown[wf.uuid])}
                </p>
                <p :if={@breakdown[wf.uuid] && capped_text(wf, @breakdown[wf.uuid])} id={"wf-held-up-" <> wf.uuid} class="text-xs text-warning">
                  {capped_text(wf, @breakdown[wf.uuid])}
                </p>

                <%!-- One row: Edit filled, the rest outlined, the menu at the
                      far end; below 24rem the buttons show their icons only. --%>
                <div class="@container flex flex-nowrap items-center gap-1.5 mt-auto min-w-0">
                  <%= if @view_mode == "active" do %>
                    <.button navigate={Paths.workflow(wf)} variant="primary" size="xs" class="shrink min-w-0" aria-label={gettext("Edit")}>
                      <.icon name="hero-pencil-square" class="w-4 h-4 shrink-0" />
                      <span class="hidden @[24rem]:inline truncate">{gettext("Edit")}</span>
                    </.button>
                    <.button navigate={Paths.runs(%{"workflow" => wf.uuid})} variant="outline" size="xs" class="shrink min-w-0" aria-label={gettext("Runs")}>
                      <.icon name="hero-queue-list" class="w-4 h-4 shrink-0" />
                      <span class="hidden @[24rem]:inline truncate">{gettext("Runs")}</span>
                    </.button>
                    <%!-- A run started by hand: on the running version, or
                          the draft while it is not on (as Run test). --%>
                    <.button
                      :if={@operate}
                      type="button"
                      id={"wf-run-" <> wf.uuid}
                      phx-click="run"
                      phx-value-uuid={wf.uuid}
                      variant="outline"
                      size="xs"
                      class="shrink min-w-0"
                      aria-label={pgettext("verb", "Run")}
                      title={if wf.active_version_uuid, do: gettext("Start a run of the version it runs now, with an empty item"), else: gettext("Start a run of the draft now, with an empty item (it was never switched on)")}
                    >
                      <.icon name="hero-play" class="w-4 h-4 shrink-0" />
                      <span class="hidden @[24rem]:inline truncate">{pgettext("verb", "Run")}</span>
                    </.button>
                    <div :if={@edit} class="dropdown dropdown-end ml-auto shrink-0">
                      <div tabindex="0" role="button" class="btn btn-xs btn-ghost btn-square" aria-label={gettext("More")}>
                        <.icon name="hero-ellipsis-vertical" class="w-4 h-4" />
                      </div>
                      <ul tabindex="0" role="menu" class="dropdown-content z-30 mt-1 min-w-[13rem] rounded-box bg-base-100 border border-base-200 shadow-xl p-1">
                        <li role="none" class="px-3 pt-1 pb-0.5 text-xs uppercase tracking-wide text-base-content/50">{gettext("Status")}</li>
                        <.status_items wf={wf} id_prefix="menu" />
                        <li role="none" class="my-1 border-t border-base-200"></li>
                        <li role="none">
                          <button type="button" role="menuitem" phx-click="duplicate" phx-value-uuid={wf.uuid} class={menu_item_class()}>
                            <.icon name="hero-document-duplicate" class="w-4 h-4 opacity-70" /> {gettext("Duplicate")}
                          </button>
                        </li>
                        <li role="none">
                          <button type="button" role="menuitem" id={"wf-archive-" <> wf.uuid} phx-click="archive" phx-value-uuid={wf.uuid} class={menu_item_class()}
                            data-confirm={archive_confirm(wf)}>
                            <.icon name="hero-archive-box" class="w-4 h-4 opacity-70" /> {pgettext("verb", "Archive")}
                          </button>
                        </li>
                      </ul>
                    </div>
                  <% else %>
                    <.button :if={@edit} type="button" phx-click="archive" phx-value-uuid={wf.uuid} variant="primary" size="xs" class="shrink min-w-0" aria-label={gettext("Restore")}>
                      <.icon name="hero-arrow-uturn-left" class="w-4 h-4 shrink-0" />
                      <span class="hidden @[24rem]:inline truncate">{gettext("Restore")}</span>
                    </.button>
                    <.button navigate={Paths.runs(%{"workflow" => wf.uuid})} variant="outline" size="xs" class="shrink min-w-0" aria-label={gettext("Runs")}>
                      <.icon name="hero-queue-list" class="w-4 h-4 shrink-0" />
                      <span class="hidden @[24rem]:inline truncate">{gettext("Runs")}</span>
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
                      data-confirm={gettext("Delete %{name} for good? A workflow that has runs stays archived until they are gone.", name: wf.name)}
                      aria-label={gettext("Delete forever")}
                    >
                      <.icon name="hero-trash" class="w-4 h-4 shrink-0" />
                      <span class="hidden @[24rem]:inline truncate">{gettext("Delete forever")}</span>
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
              aria-label={gettext("New workflow")}
              class="card h-full min-h-40 border-2 border-dashed border-base-content/25 bg-base-200/40 shadow-none transition hover:border-primary/70 hover:bg-base-100 group"
            >
              <div class="card-body h-full items-center justify-center gap-2 text-base-content/70 transition-colors group-hover:text-primary">
                <.icon name="hero-plus" class="w-10 h-10" />
                <span class="text-sm font-medium">{gettext("New workflow")}</span>
              </div>
            </button>
          </div>
        </div>

        <.empty_state
          :if={@workflows == [] and @view_mode == "archived"}
          icon="hero-archive-box"
          title={gettext("Nothing archived")}
        />
      <% end %>
    </div>

      <.modal show={@creating} on_close="close_create" id="automation-create">
        <:title>{gettext("New workflow")}</:title>
        <form id="automation-create-form" phx-submit="create" class="space-y-3">
          <label class="flex flex-col gap-1">
            <span class="text-sm">{gettext("Start from")}</span>
            <span class="select w-full">
              <select name="template">
                <option value="">{gettext("An empty workflow")}</option>
                <option :for={t <- @templates} value={t.key} disabled={!t.available}>
                  {t.name}{if !t.available, do: " (" <> needs_text(t.missing_modules) <> ")"}
                </option>
              </select>
            </span>
          </label>
          <input type="text" name="name" placeholder={gettext("Name (the template's when empty)")} class="input w-full" autofocus />
          <textarea name="description" rows="2" placeholder={gettext("What it does (optional)")} class="textarea w-full"></textarea>
          <p :if={@create_error} class="text-error text-sm">{@create_error}</p>
          <div class="flex flex-wrap justify-end gap-2">
            <button type="button" class="btn btn-ghost" phx-click="close_create">{gettext("Cancel")}</button>
            <button type="submit" class="btn btn-primary">{gettext("Create and edit")}</button>
          </div>
        </form>
      </.modal>
    </div>
    """
  end
end
