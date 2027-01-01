defmodule PhoenixKitAutomation.Web.RunLive do
  @moduledoc """
  One run, live: the workflow drawn with each node's state, run controls
  (pause, step, resume, cancel, breakpoints), and the inspector — for the
  selected node every step it took (one per loop element), each with its
  input, settings, output and error, and what can be done with it: retry,
  skip, pass on unchanged, edit the input or settings and retry, approve or
  reject, run again from here as a new run.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitAutomation.Gettext

  import PhoenixKitAutomation.Web.Helpers

  alias PhoenixKitAutomation.{Engine, Graph, NodeWords, Registry, Workflows}
  alias PhoenixKitAutomation.{Json, Log}
  alias PhoenixKitAutomation.Paths
  alias PhoenixKitAutomation.Web.{Display, EditorLive, Redact, StoredWords}

  @impl true
  def mount(%{"uuid" => uuid}, _session, socket) do
    case Workflows.get_run(uuid) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, gettext("That run doesn't exist."))
         |> push_navigate(to: Paths.runs())}

      run ->
        if connected?(socket) do
          Engine.subscribe_run(run.uuid)
          Engine.subscribe()
        end

        version = Workflows.run_version(run)
        graph = (version && version.graph) || Graph.empty()

        {:ok,
         socket
         |> assign(
           page_title: StoredWords.run_title(run.title) || gettext("Run"),
           run: run,
           wf: Workflows.get(run.workflow_uuid),
           version: version,
           graph: graph,
           registry: NodeWords.registry(Registry.all()),
           selected: nil,
           step_uuid: nil,
           editing: nil,
           edit_error: nil,
           tab: :steps
         )
         |> assign(display: display_graph(socket, graph))
         |> load()}
    end
  end

  # Who may only look sees no credentials, on the canvas or in the blocks
  # below: the same rule the editor applies. Editors see them; operators
  # see them when they edit a step, in the edit form.
  defp display_graph(socket, graph) do
    graph = if edit?(socket), do: graph, else: Redact.graph(graph)
    Display.graph(graph)
  end

  defp load(socket) do
    case Workflows.get_run(socket.assigns.run.uuid) do
      nil ->
        socket
        |> put_flash(:error, gettext("That run was deleted."))
        |> push_navigate(to: Paths.runs())

      run ->
        load(socket, run)
    end
  end

  # Every step without its data (the drawing and the step list need only the
  # states), and the selected node's steps in full for the inspector: a run
  # of thousands of steps reloads on every change without reading them all.
  defp load(socket, run) do
    steps = Workflows.step_states(run)

    selected =
      socket.assigns.selected ||
        Enum.find_value(steps, fn s -> s.status in ["failed", "waiting"] && s.node_id end) ||
        (List.last(steps) && List.last(steps).node_id)

    socket
    |> assign(run: run, steps: steps, events: Workflows.events(run), selected: selected)
    |> assign(node_steps: Workflows.steps(run, selected))
    |> assign(overlay: Display.overlay(socket.assigns.graph, steps))
  end

  defp select_node(socket, id) do
    socket
    |> assign(selected: id, step_uuid: nil, editing: nil, tab: :steps)
    |> assign(node_steps: Workflows.steps(socket.assigns.run, id))
  end

  @impl true
  def handle_info({:automation_step, _, _, _, _}, socket), do: {:noreply, schedule(socket)}

  def handle_info({:automation_run, uuid, _, _}, socket) do
    if uuid == socket.assigns.run.uuid, do: {:noreply, schedule(socket)}, else: {:noreply, socket}
  end

  def handle_info(:reload, socket), do: {:noreply, socket |> assign(reload_timer: nil) |> load()}
  def handle_info(_, socket), do: {:noreply, socket}

  defp schedule(socket) do
    if socket.assigns[:reload_timer],
      do: socket,
      else: assign(socket, reload_timer: Process.send_after(self(), :reload, 200))
  end

  # ── events ───────────────────────────────────────────────────────────

  @impl true
  def handle_event("flow:select", %{"nodes" => [id | _]}, socket),
    do: {:noreply, select_node(socket, id)}

  def handle_event("flow:open", %{"id" => id}, socket),
    do: {:noreply, select_node(socket, id)}

  def handle_event("flow:" <> _, _, socket), do: {:noreply, socket}

  def handle_event("select_node", %{"node" => id}, socket) do
    {:noreply,
     socket
     |> select_node(id)
     |> push_event("flow:focus", %{id: id})}
  end

  def handle_event("select_step", %{"uuid" => uuid}, socket) when is_binary(uuid),
    do: {:noreply, assign(socket, step_uuid: uuid, editing: nil)}

  @tabs %{"steps" => :steps, "item" => :item, "log" => :log}

  def handle_event("tab", %{"tab" => tab}, socket),
    do: {:noreply, assign(socket, tab: Map.get(@tabs, tab, :steps))}

  def handle_event("control", %{"action" => action}, socket) do
    act(socket, &EditorLive.control(action, socket.assigns.run, &1))
  end

  def handle_event("breakpoint", %{"node" => id}, socket) when is_binary(id) do
    bps = socket.assigns.run.breakpoints || []
    bps = if id in bps, do: List.delete(bps, id), else: bps ++ [id]
    act(socket, fn actor -> Engine.set_breakpoints(socket.assigns.run, bps, actor) end)
  end

  def handle_event("retry", %{"uuid" => uuid}, socket),
    do: act_on_step(socket, uuid, &Engine.retry_step(uuid, &1))

  def handle_event("skip", %{"uuid" => uuid}, socket),
    do: act_on_step(socket, uuid, &Engine.skip_step(uuid, &1))

  def handle_event("pass", %{"uuid" => uuid}, socket),
    do: act_on_step(socket, uuid, &Engine.skip_step(uuid, &1, pass: true))

  def handle_event("decide", %{"uuid" => uuid, "answer" => answer} = p, socket)
      when answer in ["approved", "rejected"] do
    note = if is_binary(p["note"]), do: blank(p["note"])
    act_on_step(socket, uuid, &Engine.decide(uuid, answer, &1, note))
  end

  def handle_event("decide", _, socket), do: {:noreply, socket}

  def handle_event("edit", %{"uuid" => uuid}, socket) do
    case operate?(socket) && own_step(socket, uuid) do
      false ->
        {:noreply, socket}

      nil ->
        {:noreply, socket |> put_flash(:error, gettext("That step no longer exists.")) |> load()}

      step ->
        {:noreply, start_edit(socket, uuid, step)}
    end
  end

  def handle_event("cancel_edit", _, socket), do: {:noreply, assign(socket, editing: nil)}

  def handle_event("save_edit", _params, %{assigns: %{editing: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("save_edit", %{"input" => input, "override" => override} = params, socket)
      when is_binary(input) and is_binary(override) do
    save_edit_event(socket, input, override, params["then"] || "save")
  end

  def handle_event("save_edit", _params, socket), do: {:noreply, socket}

  def handle_event("rerun_from", %{"node" => node}, socket) do
    act(socket, fn actor ->
      with {:ok, run} <- Engine.rerun_from(socket.assigns.run, node, actor: actor),
           do: {:navigate, run}
    end)
  end

  def handle_event("rerun", _, %{assigns: %{wf: nil}} = socket),
    do: {:noreply, put_flash(socket, :error, gettext("The workflow no longer exists."))}

  def handle_event("rerun", _, socket) do
    act(socket, fn actor ->
      run = socket.assigns.run

      with {:ok, new} <-
             Engine.start_run(socket.assigns.wf, run.input,
               version: run.version_uuid,
               trigger: run.trigger,
               actor: actor,
               parent: run.uuid,
               title: run.title
             ),
           do: {:navigate, new}
    end)
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp save_edit(run, uuid, "rerun", _opened_on, input, override, actor) do
    case Workflows.get_step(uuid) do
      nil ->
        {:error, :not_found}

      step ->
        with {:ok, new} <-
               Engine.rerun_from(run, step.node_id,
                 input: input,
                 override: override,
                 actor: actor
               ),
             do: {:navigate, new}
    end
  end

  # "Save and retry" was offered because the step had failed: it saves and
  # retries only if the step is still as it was. A step that changed state
  # meanwhile is not overwritten.
  defp save_edit(_run, uuid, _then, opened_on, input, override, actor) do
    case Workflows.get_step(uuid) do
      nil ->
        {:error, :not_found}

      %{status: ^opened_on} ->
        edit_and_retry(uuid, opened_on, input, override, actor)

      %{status: now} ->
        {:error,
         gettext("The step changed meanwhile (it is %{status}); nothing was saved.",
           status: status_label(now) |> String.downcase()
         )}
    end
  end

  defp edit_and_retry(uuid, opened_on, input, override, actor) do
    with {:ok, _} <- Engine.edit_step(uuid, %{input: input, override: override}, actor) do
      if opened_on == "failed", do: Engine.retry_step(uuid, actor), else: {:ok, nil}
    end
  end

  defp act(socket, fun) do
    if operate?(socket) do
      case fun.(actor(socket)) do
        {:navigate, run} ->
          {:noreply, push_navigate(socket, to: Paths.run(run))}

        {:ok, _} ->
          {:noreply, load(socket)}

        {:error, reason} ->
          {:noreply, socket |> put_flash(:error, failure_text(reason, socket)) |> load()}

        _ ->
          {:noreply, load(socket)}
      end
    else
      {:noreply, put_flash(socket, :error, watch_only())}
    end
  end

  defp watch_only, do: gettext("You can watch runs but not operate them.")

  # A reason with no words of its own goes to the log.
  defp failure_text(reason, socket) do
    with nil <- error_text(reason) do
      run = socket.assigns.run
      Log.failure("an action on run #{run.uuid} of workflow #{run.workflow_uuid}", reason)
      gettext("That didn't work. The server log says what kind of failure it was.")
    end
  end

  defp error_text({:not_allowed, :error_routed}),
    do:
      gettext(
        "Its failure already went on along the error output. Run again from here as a new run instead."
      )

  defp error_text({:not_allowed, :item_started_again}),
    do: gettext("The trigger has already started this item again, in a newer run.")

  defp error_text({:not_allowed, status}),
    do:
      gettext("Not possible while it is %{status}.",
        status: status_label(status) |> String.downcase()
      )

  defp error_text(:not_found), do: gettext("It no longer exists.")

  defp error_text(:inside_loop),
    do:
      gettext(
        "This node runs once per item of a \"For each\": run again from the For each instead."
      )

  defp error_text(:is_trigger),
    do: gettext("This is where the run starts: use Run again, at the top, for the whole run.")

  defp error_text(:no_such_node), do: gettext("That node isn't in this run's version.")
  defp error_text(:version_not_found), do: gettext("The version it ran is gone.")

  defp error_text(:damaged_graph),
    do: gettext("The saved graph is damaged and cannot be run.")

  defp error_text({:not_a_trigger, _}),
    do: gettext("The trigger this run started from is not in that version.")

  defp error_text(_), do: nil

  defp blank(nil), do: nil
  defp blank(s), do: if(String.trim(s) == "", do: nil, else: s)

  # Settings as this viewer may see them: masked for whoever may only look
  # (the same rule as the canvas above and the editor's panel).
  defp seen_settings(true, settings), do: settings
  defp seen_settings(false, settings), do: Redact.settings(settings)

  # ── view helpers ─────────────────────────────────────────────────────

  # A port is shown by its name in the graph, as the canvas draws it.
  defp port_names(ports), do: Enum.join(ports, ", ")

  defp current_step(assigns, node_steps) do
    Enum.find(node_steps, &(&1.uuid == assigns.step_uuid)) ||
      Enum.find(node_steps, &(&1.status in ["failed", "waiting", "running", "ready"])) ||
      List.last(node_steps)
  end

  defp occurrence_label(""), do: "—"

  defp occurrence_label(occ),
    do:
      "#" <>
        (occ
         |> String.split(".")
         |> Enum.map_join(".", &((String.to_integer(&1) + 1) |> to_string())))

  defp event_words("run_created"), do: gettext("Run created")
  defp event_words("run_started"), do: gettext("Started")
  defp event_words("run_succeeded"), do: gettext("Finished")
  defp event_words("run_failed"), do: gettext("Failed")
  defp event_words("paused"), do: gettext("Paused")
  defp event_words("resumed"), do: gettext("Resumed")
  defp event_words("stepped"), do: gettext("Stepped one node")
  defp event_words("cancelled"), do: gettext("Cancelled")
  defp event_words("breakpoint"), do: gettext("Paused at a breakpoint")
  defp event_words("breakpoints_set"), do: gettext("Breakpoints changed")
  defp event_words("step_retried"), do: gettext("Retried")
  defp event_words("step_skipped"), do: gettext("Skipped")
  defp event_words("step_edited"), do: gettext("Edited")
  defp event_words("decided"), do: gettext("Decided")

  defp event_words("late_result_carried"),
    do: gettext("Finished after the run had stopped: its answer went on, not run again")

  defp event_words("late_result_left"),
    do:
      gettext(
        "Finished after the run had stopped with no single output to go on along: left stopped, not run again"
      )

  defp event_words(kind), do: String.replace(kind, "_", " ")

  defp event_text(e) do
    base = event_words(e.kind)
    if node = e.data["node"], do: "#{base} · #{node}", else: base
  end

  defp start_edit(socket, uuid, step) do
    assign(socket,
      editing: %{
        uuid: uuid,
        input: Json.encode_pretty!(step.input || %{}),
        override: Json.encode_pretty!(configured(socket, step)),
        status: step.status
      },
      edit_error: nil
    )
  end

  # The settings as written, placeholders and all, with this step's changes.
  # Not `step.settings`, which the old item already filled in: saved as the
  # override, those would hide any change made to the input.
  defp configured(socket, step) do
    node = Graph.node(socket.assigns.graph, step.node_id)
    spec = node && socket.assigns.registry[node["type"]]
    settings = if spec, do: Graph.settings(node, spec), else: Graph.node_settings(node)
    Map.merge(settings, step.override || %{})
  end

  # The form stays open, with what was typed, when the change is refused.
  defp save_edit_event(socket, raw_input, raw_override, then) do
    %{uuid: uuid, status: opened_on} = socket.assigns.editing
    # What was typed stays in the form whatever happens next.
    socket = update(socket, :editing, &%{&1 | input: raw_input, override: raw_override})

    with {:ok, %{} = input} <- Json.decode(raw_input),
         {:ok, %{} = override} <- Json.decode(raw_override),
         true <- operate?(socket) || {:error, :not_operator} do
      case save_edit(socket.assigns.run, uuid, then, opened_on, input, override, actor(socket)) do
        {:navigate, run} ->
          {:noreply, push_navigate(socket, to: Paths.run(run))}

        {:error, reason} ->
          {:noreply, socket |> assign(edit_error: edit_error(reason, socket)) |> load()}

        _ ->
          {:noreply, socket |> assign(editing: nil, edit_error: nil) |> load()}
      end
    else
      {:error, :not_operator} ->
        {:noreply, put_flash(socket, :error, watch_only())}

      _ ->
        {:noreply, assign(socket, edit_error: gettext("Both boxes must hold a JSON object."))}
    end
  end

  defp edit_error(reason, _socket) when is_binary(reason), do: reason
  defp edit_error(reason, socket), do: failure_text(reason, socket)

  # A step of this run, or nil.
  defp own_step(socket, uuid) do
    case Workflows.get_step(uuid) do
      %{run_uuid: run} = step when run == socket.assigns.run.uuid -> step
      _ -> nil
    end
  end

  defp act_on_step(socket, uuid, fun) do
    if own_step(socket, uuid), do: act(socket, fun), else: {:noreply, load(socket)}
  end

  @impl true
  def render(assigns) do
    node_steps = assigns.node_steps

    assigns =
      assign(assigns,
        operate: operate?(assigns),
        edit: edit?(assigns),
        node: assigns.selected && Graph.node(assigns.graph, assigns.selected),
        node_steps: node_steps,
        step: current_step(assigns, node_steps),
        live?: assigns.run.status in ["queued", "running", "paused"]
      )

    ~H"""
    <div class="px-4 py-4 space-y-3">
      <div class="flex flex-wrap items-center gap-2">
        <.link navigate={Paths.runs(if(@wf, do: %{"workflow" => @wf.uuid}, else: %{}))} class="btn btn-ghost btn-sm btn-square" aria-label={gettext("Back to runs")}>
          <.icon name="hero-arrow-left" class="w-4 h-4" />
        </.link>
        <div class="min-w-0">
          <h1 class="text-lg font-semibold truncate">{StoredWords.run_title(@run.title) || (@wf && @wf.name) || gettext("Run")}</h1>
          <p class="text-xs opacity-60">
            <.link :if={@wf} navigate={Paths.workflow(@wf)} class="link link-hover">{@wf.name}</.link>
            <span :if={@version}> · v{@version.number}</span>
            · {gettext("started %{time}", time: ago(@run.started_at || @run.inserted_at))} · {duration(@run.started_at, @run.finished_at)}
            · {money(@run.cost)}
            <.link :if={@run.parent_run_uuid} navigate={Paths.run(@run.parent_run_uuid)} class="link">· {gettext("re-run of an earlier run")}</.link>
          </p>
        </div>
        <.run_badge status={@run.status} class="ml-1" />
        <span :if={@run.stepping and @run.status == "paused"} class="badge badge-sm badge-outline">{gettext("stepping")}</span>
        <div class="flex-1"></div>
        <div :if={@operate and @live?} class="join">
          <button :if={@run.status != "paused"} type="button" class="btn btn-sm join-item" phx-click="control" phx-value-action="pause">
            <.icon name="hero-pause" class="w-4 h-4" /> {gettext("Pause")}
          </button>
          <button :if={@run.status == "paused"} type="button" class="btn btn-sm join-item btn-primary" phx-click="control" phx-value-action="step" title={gettext("Run the next ready node only")}>
            <.icon name="hero-forward" class="w-4 h-4" /> {gettext("Step")}
          </button>
          <button :if={@run.status == "paused"} type="button" class="btn btn-sm join-item" phx-click="control" phx-value-action="resume">
            <.icon name="hero-play" class="w-4 h-4" /> {gettext("Resume")}
          </button>
          <button type="button" class="btn btn-sm join-item" phx-click="control" phx-value-action="cancel" data-confirm={gettext("Cancel this run? Steps still waiting are dropped.")}>
            <.icon name="hero-stop" class="w-4 h-4" /> {pgettext("run", "Cancel")}
          </button>
        </div>
        <button :if={@operate and !@live? and @wf} type="button" class="btn btn-sm" phx-click="rerun" phx-disable-with={gettext("Starting…")} title={gettext("Start a new run with the same input and version")}>
          <.icon name="hero-arrow-path" class="w-4 h-4" /> {gettext("Run again")}
        </button>
      </div>

      <div :if={@run.error} class="alert alert-error text-sm">
        <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
        <span>
          <span :if={@run.error["node"]} class="font-mono">{@run.error["node"]}: </span>
          {error_words(@run.error)}
        </span>
      </div>

      <div class="grid gap-3 xl:grid-cols-[minmax(0,1fr)_440px]">
        <div class="min-w-0 space-y-2">
          <PhoenixLiveFlow.canvas
            id={"run-flow-" <> @run.uuid}
            graph={@display}
            status={@overlay.status}
            edge_status={@overlay.edges}
            badges={@overlay.badges}
            selected={%{nodes: List.wrap(@selected), edges: []}}
            readonly={true}
            class="h-[55vh] xl:h-[calc(100vh-12rem)]"
          />
          <p class="text-xs opacity-60">{gettext("Click a node to inspect it. Green connections carried an item, dashed ones were not taken.")}</p>
        </div>

        <aside class="card bg-base-100 border border-base-300 xl:h-[calc(100vh-12rem)] overflow-y-auto">
          <div class="card-body p-4 gap-3">
            <.nav_tabs
              size={:sm}
              active_tab={Atom.to_string(@tab)}
              on_change="tab"
              tabs={[
                %{id: "steps", label: gettext("Inspector")},
                %{id: "item", label: gettext("Run input")},
                %{id: "log", label: gettext("Log (%{count})", count: length(@events))}
              ]}
            />

            <%= case @tab do %>
              <% :item -> %>
                <.json_block label={gettext("The item the run started with")} value={@run.input} />
              <% :log -> %>
                <ul class="text-sm space-y-1">
                  <li :for={e <- Enum.reverse(@events)} class="flex gap-2">
                    <span class="text-xs opacity-60 w-20 shrink-0">{clock(e.inserted_at, @phoenix_kit_current_scope)}</span>
                    <span>{event_text(e)}</span>
                  </li>
                </ul>
              <% _ -> %>
                {inspector(assigns)}
            <% end %>
          </div>
        </aside>
      </div>
    </div>
    """
  end

  defp inspector(assigns) do
    spec = assigns.node && assigns.registry[assigns.node["type"]]
    step = assigns.step

    # Steps a person may still act on in place.
    open? =
      step != nil and step.status in ["ready", "waiting", "failed"] and
        not Engine.error_routed?(step)

    # A finished step can start a new run from its node; the run's own start
    # cannot (that is "Run again", at the top).
    from_here? =
      step != nil and step.status in ["succeeded", "failed", "skipped"] and assigns.wf != nil and
        not (spec != nil and spec.kind == :trigger)

    assigns = assign(assigns, spec: spec, open?: open?, from_here?: from_here?)

    ~H"""
    <p :if={!@node} class="text-sm opacity-60">{gettext("Click a node on the canvas.")}</p>
    <div :if={@node} class="space-y-3">
      <div class="flex items-start gap-2">
        <.icon name={(@spec && @spec.icon) || "hero-cube"} class="w-5 h-5 mt-0.5" />
        <div class="flex-1 min-w-0">
          <p class="font-semibold leading-tight">{StoredWords.node_name(@node) || @node["id"]}</p>
          <p class="text-xs opacity-60">{@spec && @spec.name} · <code>{@node["id"]}</code></p>
        </div>
        <label :if={@operate and @live?} class="label cursor-pointer gap-1 py-0" title={gettext("Pause the run when an item reaches this node")}>
          <input type="checkbox" class="checkbox checkbox-xs checkbox-error" checked={@node["id"] in (@run.breakpoints || [])}
            phx-click="breakpoint" phx-value-node={@node["id"]} />
          <span class="text-xs">{gettext("Breakpoint")}</span>
        </label>
      </div>

      <p :if={@node_steps == []} class="text-sm opacity-60">
        {if @live?,
          do: gettext("No item has reached this node yet."),
          else: gettext("No item reached this node in this run.")}
      </p>

      <div :if={length(@node_steps) > 1} class="flex flex-wrap gap-1">
        <button :for={s <- @node_steps} type="button" phx-click="select_step" phx-value-uuid={s.uuid}
          class={["btn btn-xs", @step && s.uuid == @step.uuid && "btn-active", badge_class(s.status) |> String.replace("badge", "btn")]}>
          {occurrence_label(s.occurrence)}
        </button>
      </div>

      <div :if={@step} class="space-y-2">
        <div class="flex flex-wrap items-center gap-2 text-sm">
          <.run_badge status={@step.status} />
          <span :if={@step.occurrence != ""} class="text-xs opacity-60">{gettext("element %{number}", number: occurrence_label(@step.occurrence))}</span>
          <span :if={@step.attempt > 1} class="text-xs opacity-60">{gettext("attempt %{number}", number: @step.attempt)}</span>
          <span :if={@step.ports != []} class="text-xs">→ {port_names(@step.ports)}</span>
          <span class="text-xs opacity-60 ml-auto">{if @step.duration_ms, do: milliseconds(@step.duration_ms)}</span>
          <span :if={@step.cost && Decimal.gt?(@step.cost, 0)} class="text-xs opacity-60">{money(@step.cost)}</span>
        </div>

        <%!-- a person's decision --%>
        <div :if={@step.status == "waiting" and is_nil(@step.wake_at) and @operate} class="card bg-secondary/10 border border-secondary/30">
          <form id={"decide-#{@step.uuid}"} phx-submit="decide" class="card-body p-3 gap-2">
            <p class="text-sm font-medium">{StoredWords.question(get_in(@step.settings || %{}, ["question"]) || get_in(@node, ["settings", "question"]) || "Approve this item?")}</p>
            <input type="hidden" name="uuid" value={@step.uuid} />
            <input type="text" name="note" placeholder={gettext("Note (optional)")} class="input input-sm" />
            <div class="flex gap-2">
              <button type="submit" name="answer" value="approved" class="btn btn-sm btn-success">{gettext("Approve")}</button>
              <button type="submit" name="answer" value="rejected" class="btn btn-sm btn-error btn-outline">{gettext("Reject")}</button>
            </div>
          </form>
        </div>
        <p :if={@step.status == "waiting" and @step.wake_at} class="text-sm">{gettext("Waits until %{time}.", time: at_text(@step.wake_at, @phoenix_kit_current_scope))}</p>
        <p :if={@step.status == "ready" and @run.status == "paused"} class="text-sm text-warning">
          {gettext("Held: the run is paused. \"Step\" runs it, or edit what it will get first.")}
        </p>

        <div :if={@step.error} class="alert alert-error text-xs py-2 whitespace-pre-wrap break-all">
          {error_words(@step.error)}
        </div>

        <div :if={@operate} class="flex flex-wrap gap-1">
          <button :if={@open? and @step.status == "failed"} type="button" class="btn btn-xs btn-primary" phx-click="retry" phx-value-uuid={@step.uuid} phx-disable-with="…">
            <.icon name="hero-arrow-path" class="w-3.5 h-3.5" /> {gettext("Retry")}
          </button>
          <button :if={@open?} type="button" class="btn btn-xs" phx-click="edit" phx-value-uuid={@step.uuid}>
            <.icon name="hero-pencil" class="w-3.5 h-3.5" /> {gettext("Edit")}
          </button>
          <button :if={@open?} type="button" class="btn btn-xs" phx-click="pass" phx-value-uuid={@step.uuid} title={gettext("Hand the item on unchanged")}>
            {gettext("Pass on")}
          </button>
          <button :if={@open?} type="button" class="btn btn-xs" phx-click="skip" phx-value-uuid={@step.uuid} title={gettext("Stop the item here")}>
            {gettext("Skip")}
          </button>
          <button :if={@from_here?} type="button" class="btn btn-xs" phx-click="edit" phx-value-uuid={@step.uuid}
            title={gettext("Change the input or settings and run from this node as a new run")}>
            <.icon name="hero-beaker" class="w-3.5 h-3.5" /> {gettext("Try changes")}
          </button>
          <button :if={@from_here?} type="button" class="btn btn-xs btn-ghost" phx-click="rerun_from" phx-value-node={@step.node_id} phx-disable-with={gettext("Starting…")}>
            {gettext("Run again from here")}
          </button>
        </div>

        <form id={"edit-#{@step.uuid}"} :if={@editing && @editing.uuid == @step.uuid} phx-submit="save_edit" class="space-y-2 rounded-box border border-base-300 p-3">
          <label class="text-xs font-semibold uppercase opacity-70">{gettext("Input (the item it gets)")}</label>
          <textarea name="input" rows="8" class="textarea textarea-sm w-full font-mono text-xs">{@editing.input}</textarea>
          <label class="text-xs font-semibold uppercase opacity-70">{gettext("Settings for this step")}</label>
          <textarea name="override" rows="6" class="textarea textarea-sm w-full font-mono text-xs">{@editing.override}</textarea>
          <p :if={@edit_error} class="text-error text-sm">{@edit_error}</p>
          <div class="flex flex-wrap gap-2 justify-end">
            <button type="button" class="btn btn-sm btn-ghost" phx-click="cancel_edit">{gettext("Cancel")}</button>
            <button :if={@open?} type="submit" name="then" value="here" class="btn btn-sm btn-primary" phx-disable-with={gettext("Saving…")}>
              {if @step.status == "failed", do: gettext("Save and retry"), else: gettext("Save")}
            </button>
            <button :if={@wf} type="submit" name="then" value="rerun" class="btn btn-sm" phx-disable-with={gettext("Starting…")}>{gettext("Run from here as a new run")}</button>
          </div>
        </form>

        <.json_block label={if @step.status in ["ready", "waiting"], do: gettext("Input (what it will get)"), else: gettext("Input")} value={@step.input} open={@step.output == nil} />
        <.json_block :if={@step.settings} label={gettext("Settings it ran with")} value={seen_settings(@edit, @step.settings)} open={false} />
        <.json_block :if={@step.override} label={gettext("Changed settings")} value={seen_settings(@edit, @step.override)} open={false} />
        <.json_block :if={@step.output} label={gettext("Output → next nodes") <> if(@step.ports != [], do: " (" <> port_names(@step.ports) <> ")", else: "")} value={@step.output} />
      </div>
    </div>
    """
  end
end
