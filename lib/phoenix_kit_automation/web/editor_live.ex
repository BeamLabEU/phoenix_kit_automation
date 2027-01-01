defmodule PhoenixKitAutomation.Web.EditorLive do
  @moduledoc """
  The workflow editor: the canvas, a palette of every node the installed
  modules offer, a settings panel for the selected node, undo and redo,
  automatic layout, checks, workflow settings and versions, and test runs
  drawn live on the canvas with each node's input and output.

  Every change is saved to the draft at once; triggers run the active
  version, so editing never touches what is running.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitAutomation.Gettext

  alias Phoenix.LiveView.JS
  alias PhoenixKitAutomation.{Crash, Json, Log}
  alias PhoenixKitAutomation.{Cron, Triggers}
  alias PhoenixKitAutomation.Paths
  alias PhoenixKitAutomation.Schemas.StoredGraph

  import PhoenixKitAutomation.Web.Helpers
  import PhoenixKitAutomation.Web.Fields

  alias PhoenixKitAutomation.{Editing, Engine, Graph, Node, NodeWords, Registry, Workflows}
  alias PhoenixKitAutomation.Web.{Display, Redact, StoredWords, WorkflowsLive}
  alias PhoenixLiveFlow.History

  @impl true
  def mount(%{"uuid" => uuid} = params, _session, socket) do
    case Workflows.get(uuid) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, gettext("That workflow doesn't exist."))
         |> push_navigate(to: Paths.index())}

      wf ->
        if connected?(socket), do: Engine.subscribe()

        {:ok,
         socket
         |> assign(
           page_title: wf.name,
           wf: wf,
           graph: normalize(wf.graph),
           registry: NodeWords.registry(Registry.all()),
           palette: NodeWords.palette(Registry.palette()),
           history: History.new(),
           selected: [],
           selected_edges: [],
           json_errors: %{},
           meta_errors: %{},
           problems: problems(wf.graph),
           panel: nil,
           versions: [],
           pending_wire: nil,
           samples: nil,
           samples_for: nil,
           when_form: nil,
           sample_pick: nil,
           palette_query: "",
           test_run: nil,
           test_steps: %{},
           test_input: nil,
           test_error: nil,
           fetching_sample: false,
           run_after_fetch: false
         )
         |> assign_display()
         |> check_running()
         |> open_switch_on(params)}
    end
  end

  # The workflows page's "On" for a workflow never switched on comes here
  # (`?switch_on=1`), so the trigger's timing is chosen first.
  defp open_switch_on(socket, %{"switch_on" => "1"}) do
    if connected?(socket) and socket.assigns.wf.status != "active" do
      {:noreply, socket} = handle_event("when_open", %{"activate" => "true"}, socket)
      socket
    else
      socket
    end
  end

  defp open_switch_on(socket, _), do: socket

  defp normalize(graph), do: Map.merge(Graph.empty(), graph || %{})

  # The draft can be whole while the version that runs is damaged. Read when
  # the workflow is, not on every render.
  defp check_running(%{assigns: %{wf: wf}} = socket) do
    version = wf.active_version_uuid && Workflows.get_version(wf.active_version_uuid)

    assign(socket,
      running_damaged: version != nil and StoredGraph.damaged?(version.graph)
    )
  end

  defp problems(graph) do
    case Graph.validate(graph, strict: true) do
      {:ok, _} -> []
      {:error, p} -> p
    end
  end

  defp assign_display(socket) do
    # Who may only look sees no credentials, on the canvas or in the panel.
    graph =
      if edit?(socket), do: socket.assigns.graph, else: Redact.graph(socket.assigns.graph)

    assign(socket, display: Display.graph(graph, socket.assigns.registry))
    |> assign_overlay()
  end

  defp assign_overlay(socket) do
    case socket.assigns.test_run do
      nil ->
        assign(socket,
          overlay: %{status: problem_status(socket.assigns.problems), badges: %{}, edges: %{}}
        )

      _run ->
        steps = socket.assigns.test_steps |> Map.values() |> List.flatten()
        assign(socket, overlay: Display.overlay(socket.assigns.graph, steps))
    end
  end

  # Before any test run, nodes with a problem are drawn as failed.
  defp problem_status(problems) do
    for {id, _} <- problems, id != nil, into: %{}, do: {id, "failed"}
  end

  # ── changes to the graph ─────────────────────────────────────────────

  defp change(socket, fun) do
    if edit?(socket) do
      before = socket.assigns.graph

      case fun.(before) do
        {:ok, graph} -> {:noreply, commit(socket, before, graph)}
        {:ok, graph, extra} -> {:noreply, commit(socket, before, graph) |> after_change(extra)}
        {:error, message} -> {:noreply, put_flash(socket, :error, message)}
      end
    else
      {:noreply,
       put_flash(socket, :error, gettext("You can look at this workflow but not change it."))}
    end
  end

  defp commit(socket, before, graph) do
    if graph == before do
      socket
    else
      commit_saved(socket, before, graph, Workflows.save_graph(socket.assigns.wf, graph))
    end
  end

  defp commit_saved(socket, _before, _graph, {:error, :damaged_graph}),
    do:
      put_flash(
        socket,
        :error,
        gettext("The change could not be saved: the workflow's saved graph is damaged.")
      )

  defp commit_saved(socket, _before, _graph, {:error, _}),
    do:
      put_flash(
        socket,
        :error,
        gettext("The change could not be saved: the workflow may have been deleted.")
      )

  defp commit_saved(socket, before, graph, {:ok, wf}) do
    socket
    |> assign(
      wf: wf,
      graph: graph,
      history: History.push(socket.assigns.history, before),
      problems: problems(graph)
    )
    |> clean_selection()
    |> assign_display()
  end

  defp after_change(socket, {:select, ids}),
    do: assign(socket, selected: ids, selected_edges: [], panel: :node)

  defp after_change(socket, _), do: socket

  defp clean_selection(socket) do
    ids = MapSet.new(Graph.nodes(socket.assigns.graph), & &1["id"])
    eids = MapSet.new(Graph.edges(socket.assigns.graph), & &1["id"])

    wire = socket.assigns.pending_wire

    assign(socket,
      selected: Enum.filter(socket.assigns.selected, &MapSet.member?(ids, &1)),
      selected_edges: Enum.filter(socket.assigns.selected_edges, &MapSet.member?(eids, &1)),
      # A wire waiting for a node, from a node that is gone, is dropped.
      pending_wire: if(wire && MapSet.member?(ids, wire.from), do: wire),
      json_errors:
        Map.filter(socket.assigns.json_errors, fn {id, _} -> MapSet.member?(ids, id) end)
    )
  end

  # ── canvas events ────────────────────────────────────────────────────

  @impl true
  def handle_event("flow:move", %{"moves" => moves}, socket) when is_list(moves),
    do: change(socket, &Editing.move(&1, moves))

  def handle_event("flow:connect", p, socket) do
    change(
      socket,
      &Editing.connect(
        &1,
        p["from"],
        p["from_port"],
        p["to"],
        p["to_port"],
        socket.assigns.registry
      )
    )
  end

  def handle_event("flow:delete", %{"nodes" => nodes, "edges" => edges}, socket)
      when is_list(nodes) and is_list(edges),
      do: change(socket, &Editing.delete(&1, nodes, edges))

  # A click on empty canvas clears the selection: it closes a node's panel,
  # but leaves Test or Settings open.
  def handle_event("flow:select", %{"nodes" => nodes, "edges" => edges}, socket)
      when is_list(nodes) and is_list(edges) do
    panel =
      cond do
        nodes != [] -> :node
        socket.assigns.panel == :node -> nil
        true -> socket.assigns.panel
      end

    {:noreply, assign(socket, selected: nodes, selected_edges: edges, panel: panel)}
  end

  def handle_event("flow:open", %{"id" => id}, socket),
    do: {:noreply, assign(socket, selected: [id], selected_edges: [], panel: :node)}

  def handle_event("flow:add", %{"type" => type, "x" => x, "y" => y}, socket)
      when is_binary(type),
      do: add(socket, type, num(x), num(y), nil)

  def handle_event(
        "flow:paste",
        %{"nodes" => nodes, "edges" => edges, "x" => x, "y" => y},
        socket
      ) do
    nodes = clip_nodes(nodes)
    edges = if is_list(edges), do: Enum.filter(edges, &is_map/1), else: []

    change(socket, fn g ->
      {:ok, g, ids} = Editing.paste(g, nodes, edges, num(x), num(y))
      {:ok, g, {:select, ids}}
    end)
  end

  def handle_event(
        "flow:wire_dropped",
        %{"from" => from, "from_port" => port, "x" => x, "y" => y},
        socket
      ) do
    if edit?(socket),
      do:
        {:noreply,
         assign(socket,
           pending_wire: %{from: from, port: port, x: num(x), y: num(y)},
           palette_query: ""
         )},
      else: {:noreply, socket}
  end

  def handle_event("flow:undo", _, socket), do: undo(socket, :undo)
  def handle_event("flow:redo", _, socket), do: undo(socket, :redo)
  def handle_event("flow:viewport", _, socket), do: {:noreply, socket}

  def handle_event("layout", _, socket) do
    {:noreply, socket} = change(socket, &Editing.layout/1)
    {:noreply, push_event(socket, "flow:fit", %{})}
  end

  def handle_event("fit", _, socket), do: {:noreply, push_event(socket, "flow:fit", %{})}

  # ── palette ──────────────────────────────────────────────────────────

  def handle_event("palette_add", %{"type" => type}, socket) do
    case socket.assigns.pending_wire do
      %{x: x, y: y} = wire -> add(assign(socket, pending_wire: nil), type, x, y, wire)
      nil -> add(socket, type, nil, nil, nil)
    end
  end

  def handle_event("palette_search", %{"q" => q}, socket) when is_binary(q),
    do: {:noreply, assign(socket, palette_query: q)}

  def handle_event("close_wire", _, socket), do: {:noreply, assign(socket, pending_wire: nil)}

  # ── node panel ───────────────────────────────────────────────────────

  def handle_event("node_settings", %{"s" => s}, socket) when not is_map(s),
    do: {:noreply, socket}

  def handle_event("node_settings", %{"node" => id} = params, socket) do
    node = Graph.node(socket.assigns.graph, id)
    spec = node && socket.assigns.registry[node["type"]]

    if node && spec do
      stored = node["settings"] || %{}
      given = NodeWords.unshown_params(spec, params["s"] || %{}, stored)
      {settings, errors} = parse(given, spec.settings, stored)
      json_errors = Map.put(socket.assigns.json_errors, id, errors)

      socket = assign(socket, json_errors: json_errors)

      change(socket, &Editing.update_node(&1, id, fn n -> apply_form(n, settings, params) end))
    else
      {:noreply, socket}
    end
  end

  def handle_event("node_toggle", %{"node" => id}, socket) do
    change(
      socket,
      &Editing.update_node(&1, id, fn n -> Map.put(n, "disabled", n["disabled"] != true) end)
    )
  end

  def handle_event("node_delete", %{"node" => id}, socket),
    do: change(socket, &Editing.delete(&1, [id], []))

  def handle_event("node_duplicate", %{"node" => id}, socket) do
    case Graph.node(socket.assigns.graph, id) do
      nil ->
        {:noreply, socket}

      node ->
        pos = node["position"] || %{}

        change(socket, fn g ->
          {:ok, g, ids} =
            Editing.paste(
              g,
              [%{"id" => id, "x" => pos["x"] || 0, "y" => pos["y"] || 0}],
              [],
              (pos["x"] || 0) + 40,
              (pos["y"] || 0) + 40
            )

          {:ok, g, {:select, ids}}
        end)
    end
  end

  def handle_event("rule_add", %{"field" => field}, socket) when is_binary(field) do
    with [id] <- socket.assigns.selected,
         true <- conditions_field?(socket, id, field) do
      change(socket, &Editing.update_node(&1, id, fn n -> add_rule(n, field) end))
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("rule_remove", %{"field" => field, "index" => index}, socket)
      when is_binary(field) and is_binary(index) do
    with [id] <- socket.assigns.selected,
         true <- conditions_field?(socket, id, field),
         {i, ""} <- Integer.parse(index) do
      change(socket, &Editing.update_node(&1, id, fn n -> remove_rule(n, field, i) end))
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("focus_node", %{"node" => id}, socket) do
    {:noreply,
     socket
     |> assign(selected: [id], selected_edges: [], panel: :node)
     |> push_event("flow:focus", %{id: id})}
  end

  @panels %{"node" => :node, "test" => :test, "workflow" => :workflow, "problems" => :problems}

  def handle_event("panel", %{"panel" => "close"}, socket),
    do: {:noreply, assign(socket, panel: nil, selected: [], selected_edges: [])}

  # The same button closes its panel again.
  def handle_event("panel", %{"panel" => p}, socket) do
    panel = Map.get(@panels, p, :node)

    if socket.assigns.panel == panel and panel != :node do
      {:noreply, assign(socket, panel: nil)}
    else
      # The fields show what is stored again, so what was refused is past.
      {:noreply,
       socket
       |> assign(panel: panel, meta_errors: %{})
       |> maybe_fetch_samples(panel)
       |> load_versions()}
    end
  end

  # ── workflow ─────────────────────────────────────────────────────────

  def handle_event("workflow_meta", params, socket) do
    if edit?(socket) do
      {numbers, meta_errors} = meta_numbers(params)

      settings =
        numbers
        |> Map.merge(%{
          "retry_failed_items" => params["retry_failed_items"] == "true",
          "delete_old_runs" => params["delete_old_runs"] == "true"
        })
        # The days field is shown only while deletion is ticked: a form
        # without it leaves the stored value as it is.
        |> then(&if(Map.has_key?(params, "keep_days"), do: &1, else: Map.delete(&1, "keep_days")))

      with {:ok, wf} <-
             Workflows.update(socket.assigns.wf, %{
               name: params["name"],
               description: params["description"]
             }),
           {:ok, wf} <- Workflows.update_settings(wf, settings) do
        {:noreply, assign(socket, wf: wf, page_title: wf.name, meta_errors: meta_errors)}
      else
        # The words beside the fields say what was saved: here nothing was.
        {:error, changeset} ->
          {:noreply, put_flash(socket, :error, meta_error(changeset))}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("activate", _, socket) do
    if edit?(socket) do
      case Workflows.activate(socket.assigns.wf, actor(socket)) do
        {:ok, wf} ->
          {:noreply,
           socket
           |> assign(wf: wf)
           |> check_running()
           |> put_flash(:info, gettext("Switched on. Triggers now run this version."))}

        {:error, problems} when is_list(problems) ->
          {:noreply,
           socket
           |> assign(panel: :problems)
           |> put_flash(
             :error,
             gettext("Fix these first: %{problems}",
               problems: WorkflowsLive.problems_text(problems)
             )
           )}

        {:error, other} ->
          {:noreply, put_flash(socket, :error, switch_on_error(other, socket.assigns.wf.uuid))}
      end
    else
      {:noreply, socket}
    end
  end

  # ── when it runs ─────────────────────────────────────────────────────
  # Switch on asks first how the trigger should run: as things arrive, in a
  # batch on a schedule, or (the schedule trigger) its schedule. The same
  # dialog is the trigger panel's "Change".

  def handle_event("when_open", params, socket) do
    activate? = params["activate"] == "true"

    if edit?(socket) do
      case trigger_for_dialog(socket, params["node"]) do
        nil when activate? ->
          handle_event("activate", %{}, socket)

        nil ->
          {:noreply, socket}

        {node, spec} ->
          {:noreply, assign(socket, when_form: when_form(socket, node, spec, activate?))}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("when_close", _, socket), do: {:noreply, assign(socket, when_form: nil)}

  def handle_event("when_change", %{"w" => w}, socket) when is_map(w) do
    case socket.assigns.when_form do
      nil ->
        {:noreply, socket}

      form ->
        {:noreply,
         assign(socket, when_form: form |> Map.merge(take_when(w)) |> Map.put(:error, nil))}
    end
  end

  def handle_event("when_apply", %{"w" => w}, socket) when not is_map(w),
    do: {:noreply, socket}

  def handle_event("when_apply", params, socket) do
    form =
      case socket.assigns.when_form do
        %{} = form -> Map.merge(form, take_when(params["w"] || %{}))
        other -> other
      end

    with %{} <- form,
         true <- edit?(socket),
         {:ok, settings} <- when_settings(form),
         {:ok, graph} <- merge_node_settings(socket.assigns.graph, form.node_id, settings),
         {:ok, wf} <- save_draft(socket, graph) do
      socket =
        if graph == socket.assigns.graph do
          assign(socket, when_form: nil)
        else
          commit_saved(socket, socket.assigns.graph, graph, {:ok, wf})
          |> assign(when_form: nil)
        end

      # Only switch on when the timing change was saved: activating on a
      # failed save would put the old timing live under a success flash.
      if form.activate, do: handle_event("activate", %{}, socket), else: {:noreply, socket}
    else
      {:error, message} when is_binary(message) ->
        {:noreply, assign(socket, when_form: Map.put(form, :error, message))}

      # A draft that cannot be saved is a workflow that is gone.
      {:error, %Ecto.Changeset{}} when form.activate ->
        {:noreply,
         socket
         |> assign(when_form: nil)
         |> put_flash(:error, switch_on_error(:not_found, socket.assigns.wf.uuid))}

      {:error, _} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("The change could not be saved: the workflow may have been deleted.")
         )}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("deactivate", _, socket) do
    with true <- edit?(socket),
         {:ok, wf} <- Workflows.deactivate(socket.assigns.wf, actor(socket)) do
      {:noreply, assign(socket, wf: wf)}
    else
      # Nothing to check in this change: only a deleted row refuses it.
      {:error, _} ->
        text = gettext("Couldn't switch it off: the workflow no longer exists.")
        {:noreply, put_flash(socket, :error, text)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("restore_version", %{"uuid" => uuid}, socket) do
    case Workflows.get_version(uuid) do
      %{workflow_uuid: wid, graph: graph} when wid == socket.assigns.wf.uuid ->
        load_version(socket, graph)

      _ ->
        {:noreply, socket}
    end
  end

  # ── test runs ────────────────────────────────────────────────────────

  def handle_event("test_input", %{"input" => text}, socket) when is_binary(text),
    do: {:noreply, assign(socket, test_input: text, test_error: nil, sample_pick: nil)}

  def handle_event("pick_sample", %{"i" => i}, socket) when is_binary(i) or is_number(i) do
    case Integer.parse(to_string(i)) do
      {n, ""} -> {:noreply, pick_sample(socket, n)}
      _ -> {:noreply, socket}
    end
  end

  # A second click while a fetch is out waits for that one.
  def handle_event("fetch_sample", params, %{assigns: %{fetching_sample: true}} = socket) do
    if params["run"] == "true",
      do: {:noreply, assign(socket, run_after_fetch: true)},
      else: {:noreply, socket}
  end

  def handle_event("fetch_sample", params, socket) do
    case fetchable?(socket) && first_trigger(socket) do
      {node, spec} ->
        settings = Map.merge(Graph.settings(node, spec), %{"start" => "all", "batch" => 8})
        lv = self()
        for_key = trigger_key(node)

        wf_uuid = socket.assigns.wf.uuid

        Task.start(fn ->
          result =
            try do
              Node.poll(spec, settings, nil, %{
                workflow_uuid: wf_uuid,
                node_id: node["id"],
                test: true
              })
            catch
              kind, _ -> {:error, {kind, nil}}
            end

          send(lv, {:sample, for_key, result})
        end)

        {:noreply,
         assign(socket,
           fetching_sample: true,
           samples_for: for_key,
           test_error: nil,
           run_after_fetch: params["run"] == "true"
         )}

      _ ->
        {:noreply,
         assign(socket,
           test_error: gettext("This trigger has nothing to fetch; type a test item instead.")
         )}
    end
  end

  def handle_event("test_run", _, socket) do
    if fetch_first?(socket) do
      # An empty box means the trigger's own item: fetch a real one first,
      # then run with it (`handle_info({:sample, …})`).
      handle_event("fetch_sample", %{"run" => "true"}, socket)
    else
      start_test_run(socket)
    end
  end

  def handle_event("test_control", %{"action" => action}, socket),
    do: test_control(action, socket)

  def handle_event("clear_test", _, socket) do
    if old = socket.assigns.test_run,
      do: Phoenix.PubSub.unsubscribe(PhoenixKit.PubSubHelper.pubsub(), Engine.run_topic(old.uuid))

    {:noreply, socket |> assign(test_run: nil, test_steps: %{}) |> assign_overlay()}
  end

  # Junk from the browser (a buggy hook, a crafted client) is ignored, not
  # a reason to crash the page.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # The field must be a rules field of the selected node's spec: a junk
  # field name would write rule rows over a real setting (the URL, say).
  defp conditions_field?(socket, id, field) do
    node = Graph.node(socket.assigns.graph, id)
    spec = node && socket.assigns.registry[node["type"]]

    spec && Enum.any?(spec.settings, &(&1.key == field and &1.type == :conditions))
  end

  # Saves a changed draft graph; an unchanged one is already saved.
  defp save_draft(socket, graph) do
    if graph == socket.assigns.graph,
      do: {:ok, socket.assigns.wf},
      else: Workflows.save_graph(socket.assigns.wf, graph)
  end

  # A budget is a positive dollar amount ("5", "0.50", "$5"); anything
  # else is no budget, never a string a run would read as none.
  defp budget(v) when is_binary(v) do
    case v
         |> String.trim()
         |> String.trim_leading("$")
         |> String.replace(",", ".")
         |> Decimal.parse() do
      # An integer coefficient: "NaN" and "Infinity" parse too.
      {%Decimal{coef: c} = d, ""} when is_integer(c) ->
        if Decimal.gt?(d, 0), do: Decimal.to_string(d), else: nil

      _ ->
        nil
    end
  end

  defp budget(_), do: nil

  # The workflow's number fields, read from the form: blank is the default
  # (no limit, none, 4 runs at once). Text that is not a number above 0 is
  # refused with a word beside the field and left out of what is saved, so the
  # stored value stays: "abc" or "0" in Budget never quietly means no limit.
  # Runs at once above the engine's cap is saved as the cap, and says so.
  defp meta_numbers(params) do
    fields = [
      {"max_concurrency", 4, &int(&1, nil)},
      {"max_waiting", nil, &int(&1, nil)},
      {"budget", nil, &budget/1},
      {"deadline_minutes", nil, &int(&1, nil)},
      {"keep_days", nil, &int(&1, nil)}
    ]

    Enum.reduce(fields, {%{}, %{}}, fn {key, default, parse}, {acc, errors} ->
      raw = params[key]

      case {blank_text(raw), raw && parse.(raw)} do
        {true, _} ->
          {Map.put(acc, key, default), errors}

        {false, nil} ->
          {acc, Map.put(errors, key, refused_text(key, raw))}

        {false, value} ->
          capped(acc, errors, key, value)
      end
    end)
  end

  defp capped(acc, errors, "max_concurrency", n) do
    max = Engine.max_runs()

    if n > max,
      do:
        {Map.put(acc, "max_concurrency", max),
         Map.put(errors, "max_concurrency", gettext("At most %{max}: saved as %{max}.", max: max))},
      else: {Map.put(acc, "max_concurrency", n), errors}
  end

  defp capped(acc, errors, key, value), do: {Map.put(acc, key, value), errors}

  defp blank_text(nil), do: true
  defp blank_text(v) when is_binary(v), do: String.trim(v) == ""
  defp blank_text(_v), do: false

  defp refused_text("budget", raw),
    do:
      gettext(
        "Not saved: “%{value}” isn't an amount above 0 (such as 0.50). Empty means no limit.",
        value: shorten(raw)
      )

  defp refused_text(key, raw),
    do:
      gettext("Not saved: “%{value}” isn't a whole number above 0. Empty means %{default}.",
        value: shorten(raw),
        default: blank_means(key)
      )

  defp blank_means("max_concurrency"), do: "4"
  defp blank_means("keep_days"), do: "30"
  defp blank_means("max_waiting"), do: pgettext("no number given", "never")
  defp blank_means(_key), do: pgettext("no number given", "none")

  # Params are the client's: a map or a list has no text to quote.
  defp shorten(raw) when is_binary(raw), do: String.slice(raw, 0, 20)
  defp shorten(_raw), do: "…"

  defp meta_error(changeset) do
    if gone?(changeset),
      do: gettext("Couldn't save: the workflow no longer exists."),
      else: gettext("Couldn't save: the name can't be empty.")
  end

  # The trigger the "When it runs" dialog edits: the one asked for, else the first.
  defp trigger_for_dialog(socket, id) when is_binary(id) do
    reg = socket.assigns.registry

    case Enum.find(Graph.triggers(socket.assigns.graph, reg), &(&1["id"] == id)) do
      nil -> first_trigger(socket)
      node -> {node, reg[node["type"]]}
    end
  end

  defp trigger_for_dialog(socket, _), do: first_trigger(socket)

  defp first_trigger(%Phoenix.LiveView.Socket{assigns: a}), do: first_trigger(a)

  defp first_trigger(assigns) do
    reg = assigns.registry

    case Graph.triggers(assigns.graph, reg) do
      [node | _] -> {node, reg[node["type"]]}
      [] -> nil
    end
  end

  defp start_test_run(socket) do
    with true <- operate?(socket),
         {:ok, input} <- test_input(socket),
         {:ok, run} <-
           Workflows.run_now(socket.assigns.wf, input,
             actor: actor(socket),
             draft: true,
             title: "Test run"
           ) do
      if connected?(socket), do: Engine.subscribe_run(run.uuid)

      if old = socket.assigns.test_run,
        do:
          Phoenix.PubSub.unsubscribe(PhoenixKit.PubSubHelper.pubsub(), Engine.run_topic(old.uuid))

      {:noreply,
       socket
       |> assign(test_run: run, test_steps: %{}, test_error: nil, panel: :test)
       |> load_test_steps()}
    else
      false ->
        {:noreply, socket}

      {:error, :bad_json} ->
        {:noreply, assign(socket, test_error: gettext("The test item isn't valid JSON."))}

      {:error, reason} ->
        {:noreply,
         assign(socket,
           test_error:
             gettext("Couldn't start: %{reason}",
               reason:
                 WorkflowsLive.reason_text(reason, "a test run of #{socket.assigns.wf.uuid}")
             )
         )}
    end
  end

  defp test_control(action, socket) do
    with true <- operate?(socket),
         %{} = run <- socket.assigns.test_run,
         %{} = run <- Workflows.get_run(run.uuid) do
      control(action, run, actor(socket))
      {:noreply, load_test_steps(socket)}
    else
      _ -> {:noreply, socket}
    end
  end

  # Run test with an empty box on a trigger that can fetch and has no
  # sample of its own: the item comes from the trigger.
  defp fetch_first?(socket) do
    socket.assigns.test_input in [nil, ""] and operate?(socket) and fetchable?(socket) and
      case first_trigger(socket) do
        {node, _} -> get_in(node, ["settings", "sample"]) in [nil, %{}]
        nil -> false
      end
  end

  # Whether Test can fetch the trigger's latest items: a polling trigger
  # (not the schedule, which only answers at its minute), for someone who
  # may run or edit the workflow.
  defp fetchable?(%Phoenix.LiveView.Socket{} = socket),
    do: (edit?(socket) or operate?(socket)) and fetchable?(first_trigger(socket))

  defp fetchable?({_node, %{poll: poll, key: key}}),
    do: poll != nil and key != "automation.schedule"

  defp fetchable?(_), do: false

  defp trigger_key({node, _}), do: trigger_key(node)
  defp trigger_key(%{} = node), do: {node["id"], node["type"], node["settings"]}
  defp trigger_key(_), do: nil

  defp pick_sample(socket, n) do
    case Enum.at(socket.assigns.samples || [], n) do
      %{data: data} ->
        assign(socket,
          sample_pick: n,
          test_input: Json.encode_pretty!(data),
          test_error: nil
        )

      nil ->
        socket
    end
  end

  # Opening Test on a trigger that can fetch: its latest items, to pick one.
  # Items fetched for another trigger (changed, replaced, undone) are
  # dropped and fetched again.
  defp maybe_fetch_samples(socket, :test) do
    current = trigger_key(first_trigger(socket))

    socket =
      if socket.assigns.samples_for != current,
        do:
          assign(socket,
            samples: nil,
            sample_pick: nil,
            samples_for: current,
            fetching_sample: false
          ),
        else: socket

    if socket.assigns.samples == nil and not socket.assigns.fetching_sample and fetchable?(socket) do
      {:noreply, socket} = handle_event("fetch_sample", %{}, socket)
      socket
    else
      socket
    end
  end

  defp maybe_fetch_samples(socket, _), do: socket

  defp test_input(socket) do
    text = socket.assigns.test_input

    if text in [nil, ""],
      do: trigger_test_input(socket),
      else: decode_test_input(text)
  end

  defp decode_test_input(text) do
    case Json.decode(text) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, :bad_json}
    end
  end

  defp trigger_test_input(socket) do
    case first_trigger(socket) do
      {%{"type" => "automation.schedule"} = node, _} ->
        item = get_in(node, ["settings", "item"])
        item = if is_map(item), do: item, else: %{}
        {:ok, Map.put(item, "scheduled_at", DateTime.utc_now() |> DateTime.to_iso8601())}

      {node, _} ->
        sample_input(node)

      nil ->
        {:ok, %{}}
    end
  end

  defp sample_input(node) do
    case get_in(node, ["settings", "sample"]) do
      %{} = sample -> {:ok, sample}
      nil -> {:ok, %{}}
      _ -> {:error, :bad_json}
    end
  end

  defp load_test_steps(socket) do
    case socket.assigns.test_run do
      nil ->
        socket

      run ->
        case Workflows.get_run(run.uuid) do
          nil ->
            socket |> assign(test_run: nil, test_steps: %{}) |> assign_overlay()

          run ->
            steps = run |> Workflows.steps() |> Enum.group_by(& &1.node_id)
            socket |> assign(test_run: run, test_steps: steps) |> assign_overlay()
        end
    end
  end

  @impl true
  def handle_info({:automation_step, run_uuid, _, _, _}, socket) do
    if socket.assigns.test_run && socket.assigns.test_run.uuid == run_uuid,
      do: {:noreply, schedule(socket)},
      else: {:noreply, socket}
  end

  def handle_info({:automation_run, run_uuid, _, _}, socket) do
    if socket.assigns.test_run && socket.assigns.test_run.uuid == run_uuid,
      do: {:noreply, schedule(socket)},
      else: {:noreply, socket}
  end

  def handle_info({:automation_workflow_changed, uuid}, socket) do
    if uuid == socket.assigns.wf.uuid do
      case Workflows.get(uuid) do
        nil -> {:noreply, push_navigate(socket, to: Paths.index())}
        wf -> {:noreply, socket |> take_saved(wf) |> load_versions()}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_info(:reload_test, socket),
    do: {:noreply, socket |> assign(reload_timer: nil) |> load_test_steps()}

  # A fetch for a trigger the graph no longer starts with (changed, undone,
  # changed in another tab) is dropped.
  def handle_info({:sample, for_key, _} = msg, socket) do
    if for_key == socket.assigns[:samples_for] and
         for_key == trigger_key(first_trigger(socket)),
       do: sample_arrived(msg, socket),
       else: {:noreply, assign(socket, fetching_sample: false, run_after_fetch: false)}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  defp sample_arrived({:sample, _, {:ok, [_ | _] = items, _}}, socket) do
    samples =
      Enum.map(items, fn item ->
        %{
          title: item[:title] || item["title"],
          data: Engine.json_safe(item[:data] || item["data"] || %{})
        }
      end)

    run? = socket.assigns[:run_after_fetch] == true
    a = socket.assigns

    # Pick the first item only where it replaces nothing the person chose:
    # an empty box, or a run waiting for one. JSON typed or picked while
    # the fetch was out stays.
    take_first? = run? or a.test_input in [nil, ""]

    socket =
      socket
      |> assign(
        fetching_sample: false,
        run_after_fetch: false,
        samples: samples,
        sample_pick: still_at(a, samples)
      )
      |> then(&if(take_first?, do: pick_sample(&1, 0), else: &1))

    if run?, do: start_test_run(socket), else: {:noreply, socket}
  end

  defp sample_arrived({:sample, _, {:ok, [], _}}, socket),
    do:
      {:noreply,
       assign(socket,
         fetching_sample: false,
         run_after_fetch: false,
         samples: [],
         sample_pick: nil
       )}

  defp sample_arrived({:sample, {_, type, _}, other}, socket) do
    where = "the test fetch of workflow #{socket.assigns.wf.uuid} (node type #{type})"

    {:noreply,
     assign(socket,
       fetching_sample: false,
       run_after_fetch: false,
       samples: [],
       sample_pick: nil,
       test_error: trigger_error(other, where)
     )}
  end

  # A trigger's own sentence is shown as it is, and a crash as a step's error
  # would be (`Crash`). Any other reason is said in general words. All but the
  # sentence go to the log.
  defp trigger_error({:error, {kind, text}} = result, where)
       when kind in [:raised, :exit, :throw] and is_binary(text) do
    Log.failure(where, result)

    case kind do
      :raised -> trigger_failed(Crash.clean(text))
      :exit -> gettext("The trigger failed: it crashed: %{reason}", reason: Crash.clean(text))
      :throw -> gettext("The trigger failed: it threw %{reason}", reason: Crash.clean(text))
    end
  end

  defp trigger_error({:error, {kind, _}} = result, where)
       when kind in [:raised, :exit, :throw, :error] do
    Log.failure(where, result)
    gettext("The trigger failed: it crashed. The server log says what kind of failure it was.")
  end

  defp trigger_error({:error, message} = result, where)
       when is_binary(message) and message != "" do
    if String.valid?(message),
      do: trigger_failed(String.slice(message, 0, 300)),
      else: unexplained_trigger_error(result, where)
  end

  defp trigger_error(result, where), do: unexplained_trigger_error(result, where)

  defp unexplained_trigger_error(result, where) do
    Log.failure(where, result)
    gettext("The trigger failed. The server log says what kind of failure it was.")
  end

  defp trigger_failed(reason), do: gettext("The trigger failed: %{reason}", reason: reason)

  # The picked item keeps its mark where it is in the new list, if it is.
  defp still_at(%{sample_pick: i, samples: [_ | _] = old}, samples) when is_integer(i) do
    with %{data: data} <- Enum.at(old, i), do: Enum.find_index(samples, &(&1.data == data))
  end

  defp still_at(_assigns, _samples), do: nil

  defp schedule(socket) do
    if socket.assigns[:reload_timer],
      do: socket,
      else: assign(socket, reload_timer: Process.send_after(self(), :reload_test, 250))
  end

  # ── helpers ──────────────────────────────────────────────────────────

  defp add(socket, type, x, y, wire) do
    case socket.assigns.registry[type] do
      nil -> {:noreply, socket}
      spec -> add_spec(socket, spec, x, y, wire)
    end
  end

  defp add_spec(socket, spec, x, y, wire) do
    if Registry.available?(spec) do
      {x, y} = if x, do: {x, y}, else: free_spot(socket.assigns.graph)

      change(socket, fn g ->
        {:ok, g, id} = Editing.add_node(g, spec, x, y)
        g = wire_new_node(g, wire, id, spec, socket.assigns.registry)
        {:ok, g, {:select, [id]}}
      end)
    else
      {:noreply,
       put_flash(
         socket,
         :error,
         gettext("%{name} comes from a module that is switched off (Settings → Modules).",
           name: spec.name
         )
       )}
    end
  end

  defp wire_new_node(g, %{from: from, port: port}, id, spec, registry) when is_binary(from) do
    case Editing.connect(g, from, port, id, List.first(spec.inputs) || "in", registry) do
      {:ok, g2} -> g2
      _ -> g
    end
  end

  defp wire_new_node(g, nil, _id, _spec, _registry), do: g

  defp merge_node_settings(g, node_id, settings) do
    Editing.update_node(g, node_id, fn n ->
      Map.put(n, "settings", Map.merge(n["settings"] || %{}, settings))
    end)
  end

  defp free_spot(graph) do
    case Graph.nodes(graph) do
      [] ->
        {80, 120}

      nodes ->
        right = nodes |> Enum.map(&(get_in(&1, ["position", "x"]) || 0)) |> Enum.max()
        top = nodes |> Enum.map(&(get_in(&1, ["position", "y"]) || 0)) |> Enum.min()
        {right + 300, top}
    end
  end

  defp undo(socket, dir) do
    h = socket.assigns.history
    current = socket.assigns.graph
    result = if dir == :undo, do: History.undo(h, current), else: History.redo(h, current)

    with true <- edit?(socket),
         {:ok, graph, h} when is_map(graph) <- result,
         {:ok, wf} <- Workflows.save_graph(socket.assigns.wf, graph) do
      {:noreply,
       socket
       # Undone settings show as saved, not as the bad text typed before.
       |> assign(wf: wf, graph: graph, history: h, problems: problems(graph), json_errors: %{})
       |> clean_selection()
       |> assign_display()}
    else
      {:error, reason} = refused
      when reason == :damaged_graph or is_struct(reason, Ecto.Changeset) ->
        {:noreply, commit_saved(socket, socket.assigns.graph, socket.assigns.graph, refused)}

      _ ->
        {:noreply, socket}
    end
  end

  @doc false
  def control("pause", run, actor), do: Engine.pause(run, actor)
  def control("resume", run, actor), do: Engine.resume(run, actor)
  def control("step", run, actor), do: Engine.step(run, actor)
  def control("cancel", run, actor), do: Engine.cancel(run, actor)
  def control(_action, _run, _actor), do: {:error, :unknown_action}

  defp put_text(node, _key, nil), do: node

  defp put_text(node, key, value) when is_binary(value) do
    case String.trim(value) do
      "" -> Map.delete(node, key)
      v -> Map.put(node, key, v)
    end
  end

  defp put_text(node, _key, _value), do: node

  defp int(nil, default), do: default

  # A whole positive number, all of it: "4.5" or "12abc" is not 4 or 12.
  defp int(s, default) when is_binary(s) or is_number(s) do
    case Integer.parse(to_string(s)) do
      {n, ""} when n > 0 -> n
      _ -> default
    end
  end

  defp int(_s, default), do: default

  defp filter_palette(palette, q) do
    q = String.downcase(String.trim(q || ""))

    if q == "" do
      palette
    else
      palette
      |> Enum.map(fn {cat, specs} ->
        {cat,
         Enum.filter(specs, fn s ->
           words = "#{s.name} #{s.description} #{key_words(s.key, q)} #{NodeWords.category(cat)}"
           String.contains?(String.downcase(words), q)
         end)}
      end)
      |> Enum.reject(fn {_, specs} -> specs == [] end)
    end
  end

  # A key starts with its module ("automation.if"): "on", "to" or "at" would
  # find every node by that. The module counts only when the dot is typed too.
  defp key_words(key, q),
    do: if(String.contains?(q, "."), do: key, else: key |> String.split(".") |> List.last())

  defp selected_node(assigns) do
    case assigns.selected do
      [id] -> Graph.node(assigns.graph, id)
      _ -> nil
    end
  end

  defp node_problems(problems, id), do: for({^id, msg} <- problems, do: msg)

  defp upstream_fields(graph, id) do
    # Names a template can use: every upstream node's id (its output key).
    graph
    |> Graph.edges()
    |> ancestors(id, MapSet.new())
    |> Enum.map(&Graph.node(graph, &1))
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&out_key(&1, Graph.node_settings(&1)))
  end

  defp ancestors(edges, id, seen) do
    parents = for e <- edges, e["to"] == id, not MapSet.member?(seen, e["from"]), do: e["from"]
    Enum.reduce(parents, MapSet.union(seen, MapSet.new(parents)), &ancestors(edges, &1, &2))
  end

  defp apply_form(n, settings, params) do
    n
    |> Map.put("settings", settings)
    |> put_text("name", params["name"])
    |> put_text("note", params["note"])
    |> put_output_key(params["output_key"])
  end

  # Where the engine reads it: the node's settings.
  defp put_output_key(n, nil), do: n

  defp put_output_key(n, value) when is_binary(value) do
    settings = n["settings"] || %{}

    # The node's own id is the default name: kept as no setting, so a
    # copy of the node gets its own id as its name.
    id = n["id"]

    settings =
      case String.trim(value) do
        v when v in ["", id] -> Map.delete(settings, "output_key")
        v -> Map.put(settings, "output_key", v)
      end

    n |> Map.put("settings", settings) |> Map.delete("output_key")
  end

  defp put_output_key(n, _), do: n

  defp add_rule(n, field) do
    rules =
      List.wrap(get_in(n, ["settings", field])) ++ [%{"path" => "", "op" => "eq", "value" => ""}]

    put_in(n, [Access.key("settings", %{}), field], rules)
  end

  defp remove_rule(n, field, i) do
    rules = n |> get_in(["settings", field]) |> List.wrap() |> List.delete_at(i)
    put_in(n, [Access.key("settings", %{}), field], rules)
  end

  # Our own saves come back with the graph we hold; anything else was saved
  # elsewhere (another tab, another person): show it, and drop the undo
  # history, so nothing here writes the older graph over it.
  defp take_saved(socket, wf) do
    # As the page holds it: a damaged or an empty one is filled in when shown.
    graph = normalize(wf.graph)

    if graph == socket.assigns.graph do
      socket |> assign(wf: wf) |> check_running()
    else
      socket
      |> assign(wf: wf, graph: graph, history: History.new(), problems: problems(wf.graph))
      |> check_running()
      |> clean_selection()
      |> assign_display()
      |> put_flash(:info, gettext("This workflow was changed elsewhere; showing the latest."))
    end
  end

  # Coordinates from the browser: a number, else 0.
  defp num(v) when is_number(v), do: v
  defp num(_), do: 0

  # Clipboard nodes from the browser: maps with an id, positions as numbers.
  defp clip_nodes(nodes) when is_list(nodes) do
    for %{"id" => id} = n <- nodes,
        is_binary(id),
        do: %{"id" => id, "x" => num(n["x"]), "y" => num(n["y"])}
  end

  defp clip_nodes(_), do: []

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        edit: edit?(assigns),
        operate: operate?(assigns),
        node: selected_node(assigns)
      )

    ~H"""
    <div class="px-4 py-4 space-y-3">
      <div class="flex flex-wrap items-center gap-2">
        <.link navigate={Paths.index()} class="btn btn-ghost btn-sm btn-square" aria-label={gettext("Back to workflows")}>
          <.icon name="hero-arrow-left" class="w-4 h-4" />
        </.link>
        <h1 class="text-lg font-semibold truncate max-w-xs">{@wf.name}</h1>
        <.workflow_badge status={@wf.status} />
        <span :if={@problems != []} class="badge badge-sm badge-warning cursor-pointer" phx-click="panel" phx-value-panel="problems">
          {ngettext("%{count} to fix", "%{count} to fix", length(@problems))}
        </span>
        <span :if={@running_damaged} class="badge badge-sm badge-error cursor-pointer" phx-click="panel" phx-value-panel="problems">
          {gettext("Running version damaged")}
        </span>
        <%!-- A button, not a hover title: the problems panel says which
              trigger, which item, since when and why, in words. --%>
        <button
          :for={{node_id, _held} <- Triggers.stuck(@wf)}
          type="button"
          id={"trigger-stuck-" <> node_id}
          class="badge badge-sm badge-error cursor-pointer"
          phx-click="panel"
          phx-value-panel="problems"
        >
          {gettext("Trigger held back")}
        </button>
        <div class="flex-1"></div>
        <button
          :if={@edit}
          type="button"
          id="flow-palette-toggle"
          class="btn btn-sm btn-primary"
          phx-click={JS.toggle(to: "#flow-palette", display: "flex")}
        >
          <.icon name="hero-squares-plus" class="w-4 h-4" /> {gettext("Nodes")}
        </button>
        <div class="join">
          <button type="button" class="btn btn-sm join-item" phx-click="flow:undo" disabled={!@edit or !History.can_undo?(@history)} title={gettext("Undo (Ctrl+Z)")}>
            <.icon name="hero-arrow-uturn-left" class="w-4 h-4" />
          </button>
          <button type="button" class="btn btn-sm join-item" phx-click="flow:redo" disabled={!@edit or !History.can_redo?(@history)} title={gettext("Redo (Ctrl+Shift+Z)")}>
            <.icon name="hero-arrow-uturn-right" class="w-4 h-4" />
          </button>
          <button type="button" class="btn btn-sm join-item" phx-click="layout" disabled={!@edit} title={gettext("Tidy the layout")}>
            <.icon name="hero-squares-2x2" class="w-4 h-4" />
          </button>
          <button type="button" class="btn btn-sm join-item" phx-click="fit" title={gettext("Fit to screen (F)")}>
            <.icon name="hero-arrows-pointing-out" class="w-4 h-4" />
          </button>
        </div>
        <button type="button" class={["btn btn-sm", @panel == :test && "btn-active"]} phx-click="panel" phx-value-panel="test">
          <.icon name="hero-beaker" class="w-4 h-4" /> {gettext("Test")}
        </button>
        <button type="button" class={["btn btn-sm", @panel == :workflow && "btn-active"]} phx-click="panel" phx-value-panel="workflow">
          <.icon name="hero-cog-6-tooth" class="w-4 h-4" /> {gettext("Settings")}
        </button>
        <button :if={@edit and @wf.status != "active"} type="button" class="btn btn-sm btn-success" phx-click="when_open" phx-value-activate="true">
          <.icon name="hero-power" class="w-4 h-4" /> {gettext("Switch on")}
        </button>
        <button :if={@edit and @wf.status == "active"} type="button" class="btn btn-sm btn-outline" phx-click="activate" title={gettext("Make the current draft the running version")}>
          {gettext("Publish changes")}
        </button>
        <button :if={@edit and @wf.status == "active"} type="button" class="btn btn-sm btn-ghost" phx-click="deactivate">{gettext("Switch off")}</button>
      </div>

      <%!-- The canvas takes the page; the node list and the panel float over
            it as drawers (as the dashboard builder's widget catalog), so the
            workflow is never squeezed. --%>
      <div class="relative">
        <PhoenixLiveFlow.canvas
          data-pending-target="#flow-panel"
          id={"flow-" <> @wf.uuid}
          graph={@display}
          status={@overlay.status}
          edge_status={@overlay.edges}
          badges={@overlay.badges}
          selected={%{nodes: @selected, edges: @selected_edges}}
          readonly={!@edit}
          empty={if @edit, do: gettext("Open Nodes and add a trigger to begin."), else: gettext("This workflow has no nodes yet.")}
          class="h-[calc(100vh-9.5rem)]"
        />

        <%!-- node list: closed by default, opened by the Nodes button; JS.toggle
              keeps its state client-side across patches --%>
        <aside
          :if={@edit}
          id="flow-palette"
          class="hidden absolute left-3 top-3 bottom-3 z-20 w-72 flex-col rounded-box border border-base-300 bg-base-100 shadow-xl overflow-hidden"
        >
          <div class="flex items-center gap-2 border-b border-base-300 p-3">
            <span class="text-sm font-semibold flex-1">{gettext("Nodes")}</span>
            <button type="button" class="btn btn-ghost btn-xs btn-square" phx-click={JS.hide(to: "#flow-palette")} aria-label={gettext("Close")}>
              <.icon name="hero-x-mark" class="w-4 h-4" />
            </button>
          </div>
          <div class="p-2 border-b border-base-300">
            <form id="palette-search-pop" phx-change="palette_search" phx-submit="palette_search">
              <input type="search" name="q" value={@palette_query} placeholder={gettext("Find a node")} class="input input-sm w-full" phx-debounce="150" />
            </form>
          </div>
          <div class="overflow-y-auto p-2 space-y-3 flex-1">
            <div :for={{cat, specs} <- filter_palette(@palette, @palette_query)}>
              <p class="text-xs font-semibold uppercase tracking-wide text-base-content/50 px-2 mb-1">{NodeWords.category(cat)}</p>
              <div
                :for={s <- specs}
                draggable="true"
                data-flow-type={s.key}
                phx-click="palette_add"
                phx-value-type={s.key}
                class="flex items-start gap-2 rounded-lg px-2 py-1.5 hover:bg-base-200 cursor-grab"
                title={s.details || s.description}
              >
                <.icon name={s.icon} class="w-5 h-5 mt-0.5 shrink-0 text-base-content/60" />
                <span class="min-w-0">
                  <span class="block text-sm font-medium leading-tight">{s.name}</span>
                  <span :if={s.description} class="block text-xs text-base-content/60 leading-snug">{s.description}</span>
                </span>
              </div>
            </div>
          </div>
          <p class="text-xs text-base-content/60 p-2 border-t border-base-300">{gettext("Drag onto the canvas, or click to add.")}</p>
        </aside>

        <%!-- panel: only while something is open; not card-body, which spreads a
              short panel over the card's height --%>
        <aside
          :if={panel_open?(@panel, @node)}
          id="flow-panel"
          class="absolute right-3 top-3 bottom-3 z-20 w-[26rem] max-w-[calc(100%-1.5rem)] rounded-box border border-base-300 bg-base-100 shadow-xl overflow-y-auto"
        >
          <button :if={@panel != :node} type="button" class="btn btn-ghost btn-xs btn-square absolute right-2 top-2 z-10" phx-click="panel" phx-value-panel="close" aria-label={gettext("Close")}>
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
          <div class={["p-4 flex flex-col gap-3", @panel != :node && "pr-10"]}>
            <%= case @panel do %>
              <% :workflow -> %>
                {workflow_panel(assigns)}
              <% :problems -> %>
                {problems_panel(assigns)}
              <% :test -> %>
                {test_panel(assigns)}
              <% _ -> %>
                {node_panel(assigns)}
            <% end %>
          </div>
        </aside>
      </div>

      <.modal show={@when_form != nil} on_close="when_close" id="automation-when" max_width="lg">
        <:title>{if @when_form && @when_form.activate, do: gettext("Switch on: when should it run?"), else: gettext("When it runs")}</:title>
        <.when_dialog :if={@when_form} form={@when_form} zone={PhoenixKit.Utils.TimeZone.label(PhoenixKit.Utils.TimeZone.for_viewer(nil))} />
      </.modal>

      <.modal show={@pending_wire != nil} on_close="close_wire" id="automation-wire" max_width="lg">
        <:title>{gettext("Add a node here")}</:title>
        <form id="palette-search" phx-change="palette_search" phx-submit="palette_search" class="mb-3">
          <input type="search" name="q" value={@palette_query} placeholder={gettext("Find a node")} class="input w-full" autofocus phx-debounce="150" />
        </form>
        <div class="max-h-96 overflow-y-auto space-y-3">
          <div :for={{cat, specs} <- filter_palette(@palette, @palette_query)}>
            <p class="text-xs font-semibold uppercase opacity-60 mb-1">{NodeWords.category(cat)}</p>
            <div class="grid grid-cols-2 gap-1">
              <button
                :for={s <- specs}
                :if={s.kind != :trigger}
                type="button"
                class="btn btn-ghost btn-sm justify-start font-normal"
                phx-click="palette_add"
                phx-value-type={s.key}
              >
                <.icon name={s.icon} class="w-4 h-4" /> {s.name}
              </button>
            </div>
          </div>
        </div>
      </.modal>
    </div>
    """
  end

  defp when_form(socket, node, spec, activate?) do
    kind = trigger_kind(spec)

    {mode, cron} = Triggers.run_mode(node)
    cron = if Cron.valid?(cron), do: cron, else: "0 3 * * *"

    picked = picked_schedule(cron)

    has_start? = Enum.any?(spec.settings, &(&1.key == "start"))
    polled_before? = polled_before?(socket, node)

    Map.merge(
      %{
        "mode" => to_string(mode),
        "freq" => "daily",
        "time" => "03:00",
        "hours" => "6",
        "day" => "1",
        "custom" => cron,
        "start" => if(Graph.settings(node, spec)["start"] == "all", do: "all", else: "new")
      },
      picked
    )
    |> Map.merge(%{
      node_id: node["id"],
      name: StoredWords.node_name(node) || spec.name,
      kind: kind,
      activate: activate?,
      ask_start: has_start? and not polled_before?,
      error: nil
    })
  end

  defp trigger_kind(spec) do
    cond do
      spec.key == "automation.schedule" -> :schedule
      spec.poll == nil -> :manual
      true -> :poll
    end
  end

  defp picked_schedule(cron) do
    case Cron.read(cron) do
      {:daily, t} -> %{"freq" => "daily", "time" => t}
      {:hours, n} -> %{"freq" => "hours", "hours" => to_string(n)}
      {:weekly, d, t} -> %{"freq" => "weekly", "day" => to_string(d), "time" => t}
      {:custom, line} -> %{"freq" => "custom", "custom" => line}
    end
  end

  defp polled_before?(socket, node),
    do: get_in(socket.assigns.wf.trigger_state || %{}, [node["id"], "cursor"]) != nil

  # Only text: the dialog's inputs cannot show a map or a list.
  defp take_when(%{} = w) do
    w
    |> Map.take(~w(mode freq time hours day custom start))
    |> Map.filter(fn {_key, value} -> is_binary(value) end)
  end

  defp when_cron(form) do
    case form["freq"] do
      "hours" ->
        case Integer.parse(to_string(form["hours"])) do
          {n, ""} when n in 1..23 -> Cron.build({:hours, n})
          _ -> nil
        end

      "weekly" ->
        case Integer.parse(to_string(form["day"])) do
          {d, ""} when d in 0..6 -> Cron.build({:weekly, d, form["time"]})
          _ -> nil
        end

      "custom" ->
        Cron.build({:custom, to_string(form["custom"])})

      _ ->
        Cron.build({:daily, form["time"]})
    end
  end

  defp when_settings(%{kind: :manual}), do: {:ok, %{}}

  defp when_settings(%{kind: kind} = form) do
    cron = when_cron(form)
    start = if form.ask_start, do: %{"start" => form["start"]}, else: %{}

    cond do
      kind == :poll and form["mode"] != "schedule" ->
        {:ok, Map.merge(%{"when" => "arrives"}, start)}

      not Cron.valid?(cron) ->
        {:error, gettext("That schedule isn't valid.")}

      kind == :schedule ->
        {:ok, %{"cron" => cron}}

      true ->
        {:ok, Map.merge(%{"when" => "schedule", "when_cron" => cron}, start)}
    end
  end

  defp when_summary(node, spec) do
    cond do
      spec.key == "automation.schedule" ->
        Cron.describe(get_in(node, ["settings", "cron"]))

      spec.poll == nil ->
        gettext("Only when someone starts it")

      true ->
        case Triggers.run_mode(node) do
          {:schedule, cron} ->
            gettext("In a batch: %{schedule}", schedule: String.downcase(Cron.describe(cron)))

          _ ->
            gettext("As soon as something new arrives (checked every minute)")
        end
    end
  end

  defp panel_open?(panel, _node) when panel in [:workflow, :problems, :test], do: true
  defp panel_open?(:node, node), do: node != nil
  defp panel_open?(_, _), do: false

  defp node_panel(assigns) do
    spec = assigns.registry[assigns.node["type"]]
    steps = Map.get(assigns.test_steps, assigns.node["id"], [])

    assigns =
      assign(assigns,
        spec: spec,
        steps: steps,
        step: List.last(steps),
        errors: Map.get(assigns.json_errors, assigns.node["id"], %{}),
        node_problems: node_problems(assigns.problems, assigns.node["id"]),
        problem_fields: problem_fields(assigns.node, spec),
        upstream: upstream_fields(assigns.graph, assigns.node["id"])
      )

    settings = if spec, do: Graph.settings(assigns.node, spec), else: %{}
    out_key = out_key(assigns.node, settings)

    last_values =
      case List.last(steps) do
        %{output: %{} = out} ->
          case out[out_key] do
            %{} = v -> v
            _ -> nil
          end

        _ ->
          nil
      end

    seen = if assigns.edit, do: settings, else: Redact.settings(settings)

    assigns =
      assign(assigns,
        settings: seen,
        shown: NodeWords.shown_settings(spec, seen),
        out_key: out_key,
        result_fields: if(spec, do: Node.result_fields(spec, settings), else: []),
        last_values: last_values,
        advanced: if(spec, do: shown_advanced(spec, settings), else: [])
      )

    ~H"""
    <div class="flex items-center gap-2">
      <.icon name={(@spec && @spec.icon) || "hero-question-mark-circle"} class="w-5 h-5 shrink-0" />
      <div class="flex-1 min-w-0">
        <p class="font-semibold leading-tight truncate">{StoredWords.node_name(@node) || @node["id"]}</p>
        <p class="text-xs opacity-60 truncate">{@spec && @spec.name} · <code>{@node["id"]}</code></p>
      </div>
      <div class="flex items-center gap-0.5 shrink-0">
        <button :if={@edit} type="button" class="btn btn-ghost btn-sm btn-square" phx-click="node_duplicate" phx-value-node={@node["id"]} title={gettext("Duplicate")} aria-label={gettext("Duplicate")}>
          <.icon name="hero-document-duplicate" class="w-4 h-4" />
        </button>
        <button :if={@edit} type="button" class="btn btn-ghost btn-sm btn-square text-error" phx-click="node_delete" phx-value-node={@node["id"]} title={gettext("Delete")} aria-label={gettext("Delete")}>
          <.icon name="hero-trash" class="w-4 h-4" />
        </button>
        <button type="button" class="btn btn-ghost btn-sm btn-square" phx-click="panel" phx-value-panel="close" title={gettext("Close")} aria-label={gettext("Close")}>
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
      </div>
    </div>
    <p :if={@spec && (@spec.details || @spec.description)} class="text-sm text-base-content/70 whitespace-pre-line">{@spec.details || @spec.description}</p>
    <div :if={@spec && @spec.kind == :trigger} class="rounded-box border border-base-300 p-3 flex items-center gap-2">
      <.icon name="hero-clock" class="w-4 h-4 shrink-0 text-base-content/60" />
      <div class="flex-1 min-w-0">
        <p class="text-xs uppercase tracking-wide text-base-content/50">{gettext("When it runs")}</p>
        <p class="text-sm">{when_summary(@node, @spec)}</p>
      </div>
      <button :if={@edit} type="button" class="btn btn-ghost btn-xs" phx-click="when_open" phx-value-node={@node["id"]}>{gettext("Change")}</button>
    </div>
    <div :for={msg <- @node_problems} class="alert alert-warning py-2 text-sm">{msg}</div>

    <%= if @spec do %>
      <form id={"node-form-" <> @node["id"]} phx-change="node_settings" phx-submit="node_settings" class="space-y-1">
        <input type="hidden" name="node" value={@node["id"]} />
        <div class="flex flex-col gap-1">
          <span class="text-sm font-medium">{gettext("Name")}</span>
          <input type="text" name="name" value={@node["name"]} class="input input-sm w-full" disabled={!@edit} phx-debounce="400" />
        </div>
        <.field_input
          :for={f <- panel_fields(@spec, false)}
          field={f}
          settings={@settings}
          value={Map.get(@shown, f.key)}
          error={case @errors[f.key] do {_, msg} -> msg; _ -> nil end}
          raw={case @errors[f.key] do {raw, _} -> raw; _ -> nil end}
          disabled={!@edit}
        />
        <%!-- The settings a node marks `advanced: true`, folded away. Open
              from the start when one is set or wrong; after that the person's
              own open or closed stays (the server never resets it). --%>
        <details
          :if={@advanced != []}
          id={"node-advanced-" <> @node["id"]}
          class="collapse collapse-arrow bg-base-200/50 rounded-box mt-2"
          open={advanced_open?(@advanced, @settings, @errors, @problem_fields)}
          phx-mounted={JS.ignore_attributes("open")}
        >
          <summary class="collapse-title text-sm py-2 min-h-0">
            {gettext("Advanced")} <span class="text-xs text-base-content/60">({length(@advanced)})</span>
          </summary>
          <div class="collapse-content space-y-1">
            <.field_input
              :for={f <- @advanced}
              field={f}
              settings={@settings}
              value={Map.get(@shown, f.key)}
              error={case @errors[f.key] do {_, msg} -> msg; _ -> nil end}
              raw={case @errors[f.key] do {raw, _} -> raw; _ -> nil end}
              disabled={!@edit}
            />
          </div>
        </details>
        <div :if={@spec.output == :put} class="rounded-box border border-base-300 p-3 mt-3 space-y-2">
          <p class="text-xs uppercase tracking-wide text-base-content/50">{gettext("Output")}</p>
          <div class="flex flex-col gap-1">
            <span class="text-sm font-medium">{gettext("Result name")}</span>
            <input type="text" name="output_key" value={@out_key} class="input input-sm w-full font-mono" disabled={!@edit} phx-debounce="400" />
            <p class="text-xs text-base-content/60">
              <.sentence text={gettext("This step adds its result to the item under this name; later steps read its fields as %{example}.", example: mark("example"))}><:part name="example"><code>{"{{ " <> @out_key <> ".field }}"}</code></:part></.sentence>
            </p>
          </div>
          <div :if={@result_fields != []} class="space-y-1">
            <span class="text-sm font-medium">{gettext("What the next step gets")}</span>
            <div :for={{name, about} <- @result_fields} class="flex items-baseline gap-2 text-xs">
              <code class="shrink-0 cursor-pointer hover:text-primary" title={gettext("Copy")} data-pk-copy={"{{ " <> @out_key <> "." <> name <> " }}"}>{@out_key <> "." <> name}</code>
              <span :if={@last_values} class="truncate text-base-content/80" title={short_value(Map.get(@last_values, name))}>{short_value(Map.get(@last_values, name))}</span>
              <span :if={!@last_values and about} class="text-base-content/60">{about}</span>
            </div>
            <p class="text-xs text-base-content/50">
              {if @last_values,
                do: gettext("Values from the last test run. Click a name to copy it."),
                else: gettext("Click a name to copy it; a test run shows real values here.")}
            </p>
          </div>
        </div>
        <details class="collapse collapse-arrow bg-base-200/50 rounded-box mt-2">
          <summary class="collapse-title text-sm py-2 min-h-0">{gettext("More")}</summary>
          <div class="collapse-content space-y-1">
            <div class="flex flex-col gap-1">
              <span class="text-sm">{gettext("Note")}</span>
              <textarea name="note" rows="2" class="textarea textarea-sm w-full" disabled={!@edit} phx-debounce="400">{@node["note"]}</textarea>
            </div>
          </div>
        </details>
      </form>
      <label :if={@edit} class="label cursor-pointer justify-start gap-2">
        <input type="checkbox" class="toggle toggle-sm" checked={@node["disabled"] != true} phx-click="node_toggle" phx-value-node={@node["id"]} />
        <span class="text-sm">{gettext("Enabled")}</span>
      </label>
      <div :if={@upstream != []} class="text-xs text-base-content/60">
        {gettext("Use earlier results in text fields:")}
        <code :for={u <- @upstream} class="mr-1">{"{{ " <> u <> " }}"}</code>
        <span><.sentence text={gettext("and the item's own fields, e.g. %{example}.", example: mark("example"))}><:part name="example"><code>{"{{ caption }}"}</code></:part></.sentence></span>
      </div>
    <% else %>
      <div class="alert alert-error text-sm">
        <span><.sentence text={gettext("The module that provides %{type} isn't installed or is switched off.", type: mark("type"))}><:part name="type"><code>{@node["type"]}</code></:part></.sentence></span>
      </div>
    <% end %>

    <div :if={@step} class="divider my-1 text-xs">{gettext("Last test run")}</div>
    <div :if={@step} class="space-y-2">
      <div class="flex items-center gap-2 text-sm">
        <.run_badge status={@step.status} />
        <span :if={length(@steps) > 1} class="text-xs opacity-60">{ngettext("%{count} time (loop); showing the last", "%{count} times (loop); showing the last", length(@steps))}</span>
        <span class="text-xs opacity-60 ml-auto">{if @step.duration_ms, do: milliseconds(@step.duration_ms)}</span>
        <span :if={@step.cost && Decimal.gt?(@step.cost, 0)} class="text-xs opacity-60">{money(@step.cost)}</span>
      </div>
      <div :if={@step.error} class="alert alert-error text-xs py-2 whitespace-pre-wrap break-all">{error_words(@step.error)}</div>
      <.json_block label={gettext("Input")} value={@step.input} open={false} />
      <.json_block :if={@step.output} label={gettext("Output") <> if(@step.ports != [], do: " → " <> Enum.join(@step.ports, ", "), else: "")} value={@step.output} />
    </div>
    """
  end

  # The result's name is the Output section's; a node that still declares
  # it as a setting does not show it twice.
  defp panel_fields(%{output: :put, settings: fields}),
    do: Enum.reject(fields, &(&1.key == "output_key"))

  defp panel_fields(%{settings: fields}), do: fields

  # The panel's fields, the advanced ones (`advanced: true`) apart.
  defp panel_fields(spec, advanced?),
    do: spec |> panel_fields() |> Enum.filter(&(&1.advanced == advanced?))

  # Only those shown with these settings (`show_if`): a group of hidden
  # fields would be an empty box.
  defp shown_advanced(spec, settings),
    do: spec |> panel_fields(true) |> Enum.filter(&Node.shown?(&1, settings))

  defp problem_fields(_node, nil), do: []
  defp problem_fields(node, spec), do: Graph.problem_fields(node, spec)

  # Open while one of them holds something other than its default, has a
  # typing error, or has a problem: nothing set is ever out of sight.
  defp advanced_open?(fields, settings, errors, problem_fields) do
    Enum.any?(fields, fn f ->
      Map.has_key?(errors, f.key) or set?(Map.get(settings, f.key), f.default) or
        f.key in problem_fields
    end)
  end

  defp set?(value, _default) when value in [nil, "", [], %{}], do: false
  # The form saves an untouched switch as false: with no default, that is off.
  defp set?(false, nil), do: false
  defp set?(value, default), do: value != default

  defp out_key(node, settings) do
    case settings["output_key"] do
      k when is_binary(k) and k != "" -> k
      _ -> node["id"]
    end
  end

  defp short_value(nil), do: "—"
  defp short_value(v) when is_binary(v), do: String.slice(v, 0, 120)

  defp short_value(v) when is_list(v) and length(v) > 12,
    do: ngettext("[%{count} item]", "[%{count} items]", length(v))

  defp short_value(v), do: v |> JSON.encode!() |> String.slice(0, 120)

  # The nodes in the order they first ran, not by id.
  defp in_run_order(steps_by_node) do
    # Compared as times (`NaiveDateTime`), not as terms, which order a
    # struct field by field and put seconds before hours.
    Enum.sort_by(
      steps_by_node,
      fn {_id, steps} ->
        steps |> Enum.map(&(&1.started_at || ~N[9999-01-01 00:00:00])) |> Enum.min(NaiveDateTime)
      end,
      NaiveDateTime
    )
  end

  defp test_panel(assigns) do
    trigger = first_trigger(assigns)

    assigns =
      assign(assigns,
        trigger: trigger,
        can_fetch: (assigns.edit or assigns.operate) and fetchable?(trigger)
      )

    ~H"""
    <p class="font-semibold">{gettext("Test run")}</p>
    <p class="text-sm text-base-content/70">
      {gettext("Runs the draft as it is now with one item, and colours each node on the canvas as it goes. Click a node to see what it got and gave.")}
    </p>

    <%= cond do %>
      <% @trigger == nil -> %>
        <p class="text-sm text-warning">{gettext("Add a trigger first: it decides what a run starts with.")}</p>
      <% @can_fetch -> %>
        <div class="flex items-center gap-2">
          <span class="text-sm font-medium flex-1">
            <.sentence text={gettext("Test with one of %{trigger}'s latest items", trigger: mark("trigger"))}><:part name="trigger"><span class="text-base-content/70">{elem(@trigger, 1).name}</span></:part></.sentence>
          </span>
          <button type="button" class="btn btn-ghost btn-xs" phx-click="fetch_sample" disabled={@fetching_sample} title={gettext("Fetch the latest items again")}>
            <.icon name="hero-arrow-path" class={"w-3.5 h-3.5" <> if(@fetching_sample, do: " animate-spin", else: "")} /> {gettext("Refresh")}
          </button>
        </div>
        <div :if={@fetching_sample and @samples == nil} class="grid grid-cols-4 gap-2">
          <div :for={_ <- 1..4} class="skeleton aspect-square rounded-lg"></div>
        </div>
        <p :if={@samples == [] and not @fetching_sample} class="text-sm text-base-content/60">{gettext("Nothing has arrived yet.")}</p>
        <div :if={@samples not in [nil, []]} class="grid grid-cols-4 gap-2">
          <button
            :for={{sample, i} <- Enum.with_index(@samples)}
            type="button"
            phx-click="pick_sample"
            phx-value-i={i}
            title={sample.title}
            class={[
              "relative aspect-square rounded-lg overflow-hidden border-2 bg-base-200 transition",
              if(@sample_pick == i, do: "border-primary", else: "border-transparent hover:border-base-300")
            ]}
          >
            <%= case Enum.find_value(file_uuids(sample.data), &thumb_url/1) do %>
              <% nil -> %>
                <span class="absolute inset-0 flex items-center justify-center p-1 text-[10px] leading-tight text-base-content/70 break-all">{sample.title}</span>
              <% url -> %>
                <img src={url} alt={sample.title} class="w-full h-full object-cover" loading="lazy" />
            <% end %>
            <span :if={@sample_pick == i} class="absolute right-1 top-1 rounded-full bg-primary text-primary-content">
              <.icon name="hero-check" class="w-3.5 h-3.5" />
            </span>
          </button>
        </div>
        <p :if={pick = @samples && @sample_pick && Enum.at(@samples, @sample_pick)} class="text-xs text-base-content/60 truncate">{pick.title}</p>
      <% elem(@trigger, 1).key == "automation.schedule" -> %>
        <p class="text-sm text-base-content/70">{gettext("A scheduled run starts with the item set on the trigger plus scheduled_at (now, for a test). Type an item below to test with another.")}</p>
      <% true -> %>
        <p class="text-sm text-base-content/70">{gettext("Type the item this run starts with below, as JSON.")}</p>
    <% end %>

    <details class="group" open={!@can_fetch and @trigger != nil}>
      <summary class="cursor-pointer text-xs text-base-content/60 select-none">
        {if @can_fetch, do: gettext("Edit the item as JSON"), else: gettext("The item, as JSON")}
      </summary>
      <form id="test-input" phx-change="test_input" class="mt-2">
        <textarea name="input" rows="8" class="textarea textarea-sm w-full font-mono text-xs"
          placeholder={"{\"field\": \"value\"}"} phx-debounce="300">{@test_input}</textarea>
      </form>
    </details>
    <p :if={@test_error} class="text-error text-sm">{@test_error}</p>
    <div>
      <button :if={@operate} type="button" class="btn btn-sm btn-primary" phx-click="test_run" disabled={@trigger == nil or @fetching_sample}>
        <.icon name="hero-play" class="w-4 h-4" /> {gettext("Run test")}
      </button>
    </div>

    <div :if={@test_run} class="space-y-2 border-t border-base-300 pt-3">
      <div class="flex items-center gap-2">
        <.run_badge status={@test_run.status} />
        <span class="text-xs opacity-60">{money(@test_run.cost)}</span>
        <.link navigate={Paths.run(@test_run)} class="link text-xs ml-auto">{gettext("Open in inspector")}</.link>
      </div>
      <div :if={@operate and @test_run.status in ["queued", "running", "paused"]} class="join">
        <button :if={@test_run.status != "paused"} type="button" class="btn btn-xs join-item" phx-click="test_control" phx-value-action="pause">
          <.icon name="hero-pause" class="w-3.5 h-3.5" /> {gettext("Pause")}
        </button>
        <button :if={@test_run.status == "paused"} type="button" class="btn btn-xs join-item" phx-click="test_control" phx-value-action="step">
          <.icon name="hero-forward" class="w-3.5 h-3.5" /> {gettext("Step")}
        </button>
        <button :if={@test_run.status == "paused"} type="button" class="btn btn-xs join-item" phx-click="test_control" phx-value-action="resume">
          <.icon name="hero-play" class="w-3.5 h-3.5" /> {gettext("Resume")}
        </button>
        <button type="button" class="btn btn-xs join-item" phx-click="test_control" phx-value-action="cancel"
          data-confirm={gettext("Cancel this test run? Steps still waiting are dropped.")}>{pgettext("run", "Cancel")}</button>
      </div>
      <div :if={@test_run.error} class="alert alert-error text-xs py-2 break-all">{error_words(@test_run.error)}</div>
      <ul class="text-sm space-y-1">
        <li :for={{id, steps} <- in_run_order(@test_steps)} class="flex items-center gap-2 cursor-pointer hover:bg-base-200 rounded px-1" phx-click="focus_node" phx-value-node={id}>
          <.run_badge status={List.last(steps).status} />
          <span class="truncate flex-1">{StoredWords.node_name(Graph.node(@graph, id)) || id}</span>
          <span :if={length(steps) > 1} class="text-xs opacity-60">×{length(steps)}</span>
        </li>
      </ul>
      <button type="button" class="btn btn-ghost btn-xs" phx-click="clear_test">{gettext("Clear the test")}</button>
    </div>
    """
  end

  # A damaged version would replace the draft with an empty canvas.
  defp load_version(socket, graph) do
    if StoredGraph.damaged?(graph),
      do:
        {:noreply,
         put_flash(socket, :error, gettext("That version's saved graph is damaged: not loaded."))},
      else: change(socket, fn _ -> {:ok, normalize(graph)} end)
  end

  # The Settings panel lists versions: read when it opens and when the
  # workflow changes while it is open, not on every render.
  defp load_versions(%{assigns: %{panel: :workflow, wf: wf}} = socket),
    do: assign(socket, versions: Workflows.version_list(wf))

  defp load_versions(socket), do: socket

  attr(:errors, :map, required: true)
  attr(:key, :string, required: true)

  defp refused_note(assigns) do
    ~H"""
    <span :if={@errors[@key]} id={"meta-error-" <> @key} class="text-error text-xs">{@errors[@key]}</span>
    """
  end

  defp workflow_panel(assigns) do
    ~H"""
    <p class="font-semibold">{gettext("Workflow")}</p>
    <form id="workflow-meta" phx-change="workflow_meta" phx-submit="workflow_meta" class="space-y-2">
      <label class="flex flex-col gap-1">
        <span class="text-sm">{gettext("Name")}</span>
        <input type="text" name="name" value={@wf.name} placeholder={gettext("Name")} class="input input-sm w-full" disabled={!@edit} phx-debounce="500" />
      </label>
      <label class="flex flex-col gap-1">
        <span class="text-sm">{gettext("Description")}</span>
        <textarea name="description" rows="2" placeholder={gettext("What it does")} class="textarea textarea-sm w-full" disabled={!@edit} phx-debounce="500">{@wf.description}</textarea>
      </label>
      <label class="flex flex-col gap-1">
        <span class="text-sm">{gettext("Runs at once")}</span>
        <input type="number" min="1" max={Engine.max_runs()} name="max_concurrency" value={@wf.settings["max_concurrency"] || 4} class="input input-sm" disabled={!@edit} phx-debounce="500" />
        <.refused_note errors={@meta_errors} key="max_concurrency" />
        <span class="text-xs opacity-60">{gettext("More runs wait in the queue. A run at a Wait keeps its place; one waiting for a person's approval doesn't, and goes on as soon as someone answers.")}</span>
      </label>
      <label class="flex flex-col gap-1">
        <span class="text-sm">{gettext("Hold the queue when this many wait for a person")}</span>
        <input type="number" min="1" name="max_waiting" value={@wf.settings["max_waiting"]} placeholder={pgettext("no number given", "never")} class="input input-sm" disabled={!@edit} phx-debounce="500" />
        <.refused_note errors={@meta_errors} key="max_waiting" />
        <span class="text-xs opacity-60">{gettext("While this many runs wait for an approval, no new run starts until someone answers. Runs already going may still reach it.")}</span>
      </label>
      <label class="flex flex-col gap-1">
        <span class="text-sm">{gettext("Budget per run (US $)")}</span>
        <input type="text" name="budget" value={@wf.settings["budget"]} placeholder={gettext("no limit")} class="input input-sm" disabled={!@edit} phx-debounce="500" />
        <.refused_note errors={@meta_errors} key="budget" />
        <span class="text-xs opacity-60">{gettext("A run that spends more stops as failed. AI nodes are also refused past it.")}</span>
      </label>
      <label class="flex flex-col gap-1">
        <span class="text-sm">{gettext("Deadline per run (minutes)")}</span>
        <input type="number" min="1" name="deadline_minutes" value={@wf.settings["deadline_minutes"]} placeholder={pgettext("no number given", "none")} class="input input-sm" disabled={!@edit} phx-debounce="500" />
        <.refused_note errors={@meta_errors} key="deadline_minutes" />
      </label>
      <label class="flex items-start gap-2 cursor-pointer">
        <input type="hidden" name="retry_failed_items" value="false" />
        <input type="checkbox" name="retry_failed_items" value="true" class="checkbox checkbox-sm mt-0.5" checked={@wf.settings["retry_failed_items"] == true} disabled={!@edit} />
        <span>
          <span class="block text-sm">{gettext("Try failed items again")}</span>
          <span class="block text-xs opacity-60">{gettext("When a run fails, its item may start a run again the next time the trigger offers it (a trigger that selects \"not done yet\" items offers it again; one that only moves forward does not), up to three runs per item. The failed runs kept are what is counted: while finished runs are not deleted (below, the default), an item that failed three times is not tried again. With deletion on, a failed run older than the days kept no longer counts.")}</span>
        </span>
      </label>
      <label class="flex items-start gap-2 cursor-pointer">
        <input type="hidden" name="delete_old_runs" value="false" />
        <input type="checkbox" name="delete_old_runs" value="true" class="checkbox checkbox-sm mt-0.5" checked={@wf.settings["delete_old_runs"] == true} disabled={!@edit} />
        <span>
          <span class="block text-sm">{gettext("Delete finished runs automatically")}</span>
          <span class="block text-xs opacity-60">{gettext("Off by default: every run is kept. When ticked, done, failed and cancelled runs older than the days below are deleted with their steps, within the hour. What the workflow saved stays.")}</span>
        </span>
      </label>
      <label :if={@wf.settings["delete_old_runs"] == true} class="flex flex-col gap-1">
        <span class="text-sm">{gettext("Keep finished runs for (days)")}</span>
        <input type="number" min="1" name="keep_days" value={@wf.settings["keep_days"]} placeholder="30" class="input input-sm" disabled={!@edit} phx-debounce="500" />
        <.refused_note errors={@meta_errors} key="keep_days" />
        <span class="text-xs opacity-60">{gettext("Blank means 30.")}</span>
      </label>
    </form>
    <div class="divider my-1 text-xs">{gettext("Versions")}</div>
    <p :if={@versions == []} class="text-sm opacity-60">{gettext("None yet: switching on or a test run saves one.")}</p>
    <ul class="text-sm space-y-1">
      <li :for={v <- @versions} class="flex flex-wrap items-center gap-x-2 gap-y-1">
        <span class="badge badge-sm">v{v.number}</span>
        <span :if={v.uuid == @wf.active_version_uuid} class="badge badge-sm badge-success">{gettext("running")}</span>
        <span class="text-xs opacity-60 truncate flex-1 min-w-24">{StoredWords.version_note(v.note)} · {ago(v.inserted_at)}</span>
        <button :if={@edit} type="button" class="btn btn-ghost btn-xs" phx-click="restore_version" phx-value-uuid={v.uuid}
          data-confirm={gettext("Replace the draft with this version? Undo brings the draft back.")}>{gettext("Load")}</button>
      </li>
    </ul>
    """
  end

  defp problems_panel(assigns) do
    assigns = assign(assigns, held: Triggers.stuck(assigns.wf))

    ~H"""
    <div :if={@held != %{}} class="space-y-1 mb-3">
      <p class="font-semibold">{gettext("Triggers held back")}</p>
      <ul class="space-y-1">
        <li :for={{node_id, held} <- @held} id={"held-" <> node_id} class="text-sm rounded px-2 py-1 bg-error/10 cursor-pointer hover:bg-error/20"
          phx-click="focus_node" phx-value-node={node_id}>
          <.sentence text={gettext("%{trigger}: the item %{item} has not started a run since %{since} (%{reason}). It is offered again on every poll, and the items after it wait until it starts.", trigger: mark("trigger"), item: mark("item"), since: mark("since"), reason: held_reason(held["reason"]))}>
            <:part name="trigger"><span class="font-medium">{trigger_label(@graph, node_id)}</span></:part>
            <:part name="item"><span class="font-mono text-xs">{held["key"]}</span></:part>
            <:part name="since"><span title={held["since"]}>{held_since(held["since"])}</span></:part>
          </.sentence>
        </li>
      </ul>
    </div>
    <p :if={@running_damaged} class="text-sm rounded px-2 py-1 mb-3 bg-error/10">
      {gettext("The running version's saved graph is damaged: nothing starts from it until the draft is published.")}
    </p>
    <p class="font-semibold">{gettext("To fix before switching on")}</p>
    <p :if={@problems == [] and not @running_damaged} class="text-sm text-success">{gettext("Nothing: the workflow is ready.")}</p>
    <ul class="space-y-1">
      <li :for={{id, msg} <- @problems} class={["text-sm rounded px-2 py-1 bg-warning/10", id && "cursor-pointer hover:bg-warning/20"]}
        phx-click={id && "focus_node"} phx-value-node={id}>
        <span :if={id} class="font-mono text-xs opacity-70">{id}:</span> {msg}
      </li>
    </ul>
    """
  end

  defp trigger_label(graph, node_id) do
    case Graph.node(graph, node_id) do
      %{"name" => name} = node when is_binary(name) and name != "" -> StoredWords.node_name(node)
      _ -> node_id
    end
  end

  defp held_since(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, t, _} -> ago(t)
      _ -> iso
    end
  end

  defp held_since(_), do: gettext("a while")

  # The hold keeps a tag, never the reason itself (it can carry item values).
  defp held_reason("version_not_found"),
    do: gettext("the version the workflow runs is missing")

  defp held_reason("damaged_graph"), do: gettext("the workflow's saved graph is damaged")
  defp held_reason("workflow_not_found"), do: gettext("the workflow is missing")
  defp held_reason("no_trigger"), do: gettext("the running version has no trigger")
  defp held_reason("not_a_trigger"), do: gettext("the trigger is not in the running version")
  defp held_reason("Ecto.Changeset"), do: gettext("the run could not be saved with this item")
  defp held_reason("Postgrex.Error"), do: gettext("the database refused the run")

  defp held_reason("DBConnection.ConnectionError"),
    do: gettext("the database could not be reached")

  defp held_reason("Ecto.ConstraintError"), do: gettext("the database refused the run")
  defp held_reason(_tag), do: gettext("starting it failed; see the server log")

  attr(:form, :map, required: true)
  attr(:zone, :string, default: nil)

  defp when_dialog(assigns) do
    ~H"""
    <form id="when-form" phx-change="when_change" phx-submit="when_apply" class="flex flex-col gap-4">
      <p class="text-sm text-base-content/70">
        <.sentence text={gettext("The trigger is %{trigger}.", trigger: mark("trigger"))}><:part name="trigger"><span class="font-medium text-base-content">{@form.name}</span></:part></.sentence>
      </p>

      <%= if @form.kind == :manual do %>
        <p class="text-sm">
          {gettext("It runs only when someone starts it: Run test here, or Run on the workflows page. To run by itself, replace it with a schedule or another trigger.")}
        </p>
      <% else %>
        <div :if={@form.kind == :poll} class="flex flex-col gap-2">
          <label class="flex items-start gap-3 rounded-box border border-base-300 p-3 cursor-pointer has-[:checked]:border-primary">
            <input type="radio" name="w[mode]" value="arrives" class="radio radio-sm radio-primary mt-0.5" checked={@form["mode"] != "schedule"} />
            <span>
              <span class="block text-sm font-medium">{gettext("As soon as something new arrives")}</span>
              <span class="block text-xs text-base-content/60">{gettext("Checked every minute, and right away when the source says something came in. One run per new item.")}</span>
            </span>
          </label>
          <label class="flex items-start gap-3 rounded-box border border-base-300 p-3 cursor-pointer has-[:checked]:border-primary">
            <input type="radio" name="w[mode]" value="schedule" class="radio radio-sm radio-primary mt-0.5" checked={@form["mode"] == "schedule"} />
            <span>
              <span class="block text-sm font-medium">{gettext("In a batch, on a schedule")}</span>
              <span class="block text-xs text-base-content/60">{gettext("At the times below it takes everything new since the last batch, one run per item. Like a nightly job.")}</span>
            </span>
          </label>
        </div>

        <div :if={@form.kind == :schedule or @form["mode"] == "schedule"} class="flex flex-col gap-2">
          <div class="flex flex-wrap items-center gap-2">
            <.select
              name="w[freq]"
              value={@form["freq"]}
              options={[
                {gettext("Every day at"), "daily"},
                {gettext("Every week on"), "weekly"},
                {gettext("Every few hours"), "hours"},
                {gettext("Custom (cron)"), "custom"}
              ]}
              class="select-sm"
            />
            <.select
              :if={@form["freq"] == "weekly"}
              name="w[day]"
              value={@form["day"]}
              options={PhoenixKitAutomation.Cron.days()}
              class="select-sm"
            />
            <input :if={@form["freq"] in ["daily", "weekly"]} type="time" name="w[time]" value={@form["time"]} class="input input-sm w-32" />
            <span :if={@form["freq"] == "hours"} class="flex items-center gap-2 text-sm">
              <.sentence text={gettext("every %{input} hours", input: mark("input"))}><:part name="input"><input type="number" name="w[hours]" min="1" max="23" value={@form["hours"]} class="input input-sm w-20" /></:part></.sentence>
            </span>
            <input :if={@form["freq"] == "custom"} type="text" name="w[custom]" value={@form["custom"]} placeholder="0 3 * * *" class="input input-sm font-mono w-40" />
          </div>
          <p class="text-xs text-base-content/60">
            {if @zone,
              do: gettext("On the site's clock (%{zone}), set in Settings.", zone: @zone),
              else: gettext("On the site's clock, set in Settings.")}
          </p>
        </div>

        <div :if={@form.ask_start} class="flex flex-col gap-1">
          <span class="text-sm font-medium">{gettext("What's already there")}</span>
          <.select
            name="w[start]"
            value={if @form["start"] == "all", do: "all", else: "new"}
            options={[
              {gettext("Skip it: only what arrives from now on"), "new"},
              {gettext("Include it: also everything already there"), "all"}
            ]}
            class="select-sm"
          />
        </div>
      <% end %>

      <p :if={@form.error} class="text-sm text-error">{@form.error}</p>

      <div class="flex flex-wrap justify-end gap-2">
        <button type="button" class="btn btn-sm btn-ghost" phx-click="when_close">{gettext("Cancel")}</button>
        <button type="submit" class={["btn btn-sm", if(@form.activate, do: "btn-success", else: "btn-primary")]}>
          {if @form.activate, do: gettext("Switch on"), else: gettext("Save")}
        </button>
      </div>
    </form>
    """
  end
end
