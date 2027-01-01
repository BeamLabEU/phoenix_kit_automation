defmodule PhoenixKitAutomation.Graph do
  @moduledoc """
  A workflow's graph, as stored (string keys, JSON):

      %{"nodes" => [%{"id" => "n1", "type" => "automation.manual",
                      "name" => "Start", "settings" => %{},
                      "position" => %{"x" => 0, "y" => 0}, "disabled" => false}],
        "edges" => [%{"id" => "e1", "from" => "n1", "from_port" => "out",
                      "to" => "n2", "to_port" => "in"}]}

  `validate/2` checks what a run needs: known node types, unique ids, edges
  between existing ports, no cycle, at least one trigger and none with an
  incoming edge, and consistent "For each" scopes — every path into a node
  must cross the same open loops, and each "Collect" closes the innermost
  one (`scopes/1` says which "For each" a "Collect" closes).

  Required settings are checked only for activation (`strict: true`): a
  draft may be incomplete.
  """

  use Gettext, backend: PhoenixKitAutomation.Gettext

  alias PhoenixKitAutomation.{Node, NodeWords, Registry, Template}
  alias PhoenixKitAutomation.Schemas.StoredGraph

  @split "automation.for_each"
  @collect "automation.collect"

  def split_type, do: @split
  def collect_type, do: @collect

  @doc "An empty graph."
  def empty, do: %{"nodes" => [], "edges" => []}

  # A node is a map with a map of settings, however it was stored.
  def nodes(%{"nodes" => nodes}) when is_list(nodes),
    do: for(%{} = n <- nodes, do: normalize_node(n))

  def nodes(_), do: []
  def edges(%{"edges" => edges}) when is_list(edges), do: edges
  def edges(_), do: []

  defp normalize_node(%{"settings" => %{}} = n), do: n
  defp normalize_node(%{"settings" => nil} = n), do: n
  defp normalize_node(%{"settings" => _} = n), do: Map.put(n, "settings", %{})
  defp normalize_node(n), do: n

  def node(graph, id), do: Enum.find(nodes(graph), &(&1["id"] == id))

  def incoming(graph, id), do: Enum.filter(edges(graph), &(&1["to"] == id))
  def outgoing(graph, id), do: Enum.filter(edges(graph), &(&1["from"] == id))

  def triggers(graph, registry \\ nil) do
    reg = registry || Registry.all()

    Enum.filter(nodes(graph), fn n ->
      case reg[n["type"]] do
        %Node{kind: :trigger} -> true
        _ -> false
      end
    end)
  end

  @doc "Whether `node_id` runs once per item of a \"For each\" (inside its scope)."
  def inside_loop?(graph, node_id) do
    case stacks(graph) do
      {:ok, stacks, _} -> Map.get(stacks, node_id, []) != []
      _ -> false
    end
  end

  @doc ~s(Node id → the "For each" node id it closes, for every "Collect".)
  def scopes(graph) do
    case stacks(graph) do
      {:ok, _stacks, closes} -> closes
      _ -> %{}
    end
  end

  @doc """
  Checks the graph; `{:ok, graph}` or `{:error, problems}` (a list of
  `{node_id | nil, message}`). Options: `strict: true` checks required
  settings too; `registry:` a node map instead of the live one.
  """
  def validate(graph, opts \\ []) do
    # A damaged value would otherwise read as a graph with no trigger.
    if StoredGraph.damaged?(graph),
      do: {:error, [{nil, gettext("The saved graph is damaged")}]},
      else: check(graph, opts)
  end

  defp check(graph, opts) do
    reg = opts[:registry] || Registry.all()
    nodes = nodes(graph)
    edges = edges(graph)

    problems =
      duplicate_ids(nodes, edges) ++
        unknown_types(nodes, reg) ++
        bad_edges(graph, reg) ++
        trigger_problems(graph, reg) ++
        cycle_problems(graph) ++
        disabled_loops(nodes) ++
        if(opts[:strict],
          do: settings_problems(nodes, reg) ++ conditions_problems(nodes, reg),
          else: []
        )

    problems =
      if problems == [] do
        case stacks(graph) do
          {:ok, _, _} -> []
          {:error, scope_problems} -> scope_problems
        end
      else
        problems
      end

    if problems == [], do: {:ok, graph}, else: {:error, problems}
  end

  defp duplicate_ids(nodes, edges) do
    dup = fn list, words ->
      list
      |> Enum.map(& &1["id"])
      |> Enum.frequencies()
      |> Enum.filter(fn {id, n} -> n > 1 or not is_binary(id) or id == "" end)
      |> Enum.map(fn {id, _} -> {nil, words.(inspect(id))} end)
    end

    dup.(nodes, &gettext("Node id %{id} is missing or used twice", id: &1)) ++
      dup.(edges, &gettext("Connection id %{id} is missing or used twice", id: &1))
  end

  defp unknown_types(nodes, reg) do
    for n <- nodes,
        not Map.has_key?(reg, n["type"]),
        do:
          {n["id"],
           gettext("Unknown node type %{type} (is its module installed?)",
             type: to_string(n["type"])
           )}
  end

  defp bad_edges(graph, reg) do
    Enum.flat_map(edges(graph), &edge_problems(graph, reg, &1))
  end

  defp edge_problems(graph, reg, e) do
    from = node(graph, e["from"])
    to = node(graph, e["to"])

    cond do
      from == nil or to == nil ->
        [{nil, gettext("A connection points at a node that does not exist")}]

      e["from"] == e["to"] ->
        [{e["from"], gettext("A node cannot connect to itself")}]

      not port?(reg[from["type"]], :outputs, e["from_port"] || "out") ->
        [
          {e["from"],
           gettext("%{node} has no output %{port}",
             node: node_label(from),
             port: to_string(e["from_port"])
           )}
        ]

      not port?(reg[to["type"]], :inputs, e["to_port"] || "in") ->
        [
          {e["to"],
           gettext("%{node} has no input %{port}",
             node: node_label(to),
             port: to_string(e["to_port"])
           )}
        ]

      true ->
        []
    end
  end

  defp node_label(node), do: node["name"] || node["id"]

  defp port?(nil, _side, _port), do: false
  defp port?(_spec, :outputs, "error"), do: true
  defp port?(%Node{} = spec, side, port), do: port in Map.fetch!(spec, side)

  defp trigger_problems(graph, reg) do
    triggers = triggers(graph, reg)

    none =
      if triggers == [],
        do: [
          {nil,
           gettext("The workflow needs a trigger: what starts it (by hand, a schedule, an event)")}
        ],
        else: []

    fed =
      for t <- triggers,
          incoming(graph, t["id"]) != [],
          do: {t["id"], gettext("A trigger cannot have an incoming connection")}

    none ++ fed ++ shared_joins(graph, triggers) ++ unfed_joins(graph, triggers)
  end

  # A step runs once every input has arrived; an input from a node no trigger
  # reaches never does, and the run would end without the step.
  defp unfed_joins(graph, triggers) do
    reached = reachable(graph, Enum.map(triggers, & &1["id"]), %{})

    for n <- nodes(graph),
        Map.has_key?(reached, n["id"]),
        e <- incoming(graph, n["id"]),
        not Map.has_key?(reached, e["from"]),
        source = node(graph, e["from"]),
        do:
          {e["from"],
           gettext(
             "No trigger leads to %{source}, so %{node} would wait for it forever. Connect it or remove it",
             source: node_label(source),
             node: node_label(n)
           )}
  end

  # Other nodes pass the item on when disabled; a "For each" has no item to
  # pass (its output is one per element), so everything after it is skipped.
  defp disabled_loops(nodes) do
    for %{"type" => @split, "disabled" => true} = n <- nodes,
        do:
          {n["id"],
           gettext("%{node} is a \"For each\" and can't be disabled: nothing after it would run",
             node: node_label(n)
           )}
  end

  # A run starts from one trigger; a node waiting for every input that two
  # triggers both reach would wait for the trigger that did not fire.
  defp shared_joins(_graph, triggers) when length(triggers) < 2, do: []

  defp shared_joins(graph, triggers) do
    reach =
      Map.new(triggers, fn t -> {t["id"], reachable(graph, [t["id"]], %{})} end)

    for n <- nodes(graph),
        ins = incoming(graph, n["id"]),
        length(ins) > 1,
        Enum.count(reach, fn {_t, set} -> Enum.any?(ins, &Map.has_key?(set, &1["from"])) end) >
          1,
        do:
          {n["id"],
           gettext(
             "Two triggers reach this step by different inputs; a run starts from one trigger, so the step would wait for the other forever. Give each trigger its own path"
           )}
  end

  # The ids reached, as the keys of a map.
  defp reachable(_graph, [], seen), do: seen

  defp reachable(graph, [id | rest], seen) do
    if Map.has_key?(seen, id),
      do: reachable(graph, rest, seen),
      else:
        reachable(
          graph,
          Enum.map(outgoing(graph, id), & &1["to"]) ++ rest,
          Map.put(seen, id, true)
        )
  end

  defp cycle_problems(graph) do
    case topo_sort(graph) do
      {:ok, _} ->
        []

      {:error, ids} ->
        [
          {List.first(ids),
           gettext("The connections form a loop; use \"For each\" to repeat work")}
        ]
    end
  end

  defp settings_problems(nodes, reg) do
    for n <- nodes,
        n["disabled"] != true,
        %Node{} = spec <- [reg[n["type"]]],
        f <- spec.settings,
        required_missing?(n, spec, f),
        do:
          {n["id"],
           gettext("%{node}: %{field} is required",
             node: node_label(n),
             field: NodeWords.field_label(spec, f)
           )}
  end

  @doc false
  # The keys of the settings `validate/2` with `strict: true` has a problem
  # with, so the editor can show them without reading the problems' words.
  def problem_fields(%{"disabled" => true}, %Node{}), do: []

  def problem_fields(node, %Node{} = spec) do
    for f <- spec.settings,
        required_missing?(node, spec, f) or
          (f.type == :conditions and
             rules_problems(node_settings(node)[f.key], node, spec, f) != []),
        do: f.key
  end

  defp required_missing?(node, spec, field),
    do: field.required and missing?(node_settings(node), field, settings(node, spec))

  # A required setting is missing when nothing is stored and it has no
  # default, and also when it was stored empty: `settings/2` lets a stored
  # value, an empty one too, stand over the default, so the run would get
  # the empty value. A field that is not shown is not asked for; whether it
  # is depends on the settings the run would use, defaults included.
  defp missing?(stored, field, effective) do
    blank?(Map.get(stored, field.key, Node.fallback(field))) and Node.shown?(field, effective)
  end

  defp blank?(v), do: v in [nil, "", []]

  # A rule row with no field would be read as the whole item and send every
  # item out of the wrong port; a rules value that is not a list would fail
  # the check at run time. Both are refused before switch-on (the editor
  # shows them as problems while the draft holds them).
  defp conditions_problems(nodes, reg) do
    for n <- nodes,
        n["disabled"] != true,
        %Node{} = spec <- [reg[n["type"]]],
        f <- spec.settings,
        f.type == :conditions,
        problem <- rules_problems(node_settings(n)[f.key], n, spec, f) do
      problem
    end
  end

  defp rules_problems(nil, _n, _spec, _f), do: []

  defp rules_problems(rules, n, spec, f) when is_list(rules) do
    for {r, i} <- Enum.with_index(rules, 1),
        blank_path?(r),
        do:
          {n["id"],
           gettext("%{node}: %{field} row %{row} has no field",
             node: node_label(n),
             field: NodeWords.field_label(spec, f),
             row: i
           )}
  end

  defp rules_problems(_rules, n, spec, f),
    do: [
      {n["id"],
       gettext("%{node}: %{field} must be a list of rules",
         node: node_label(n),
         field: NodeWords.field_label(spec, f)
       )}
    ]

  defp blank_path?(%{} = r) do
    case r["path"] || r[:path] do
      p when is_binary(p) -> String.trim(p) == ""
      _ -> true
    end
  end

  defp blank_path?(_), do: true

  @doc "Node ids in an order where every node comes after its sources."
  def topo_sort(graph) do
    ids = Enum.map(nodes(graph), & &1["id"])

    # A connection to or from a node that is not there (`validate/2` names
    # it) takes no part in the order.
    graph = %{
      "nodes" => nodes(graph),
      "edges" => Enum.filter(edges(graph), &(&1["from"] in ids and &1["to"] in ids))
    }

    indeg = Map.new(ids, &{&1, length(incoming(graph, &1))})
    queue = for {id, 0} <- indeg, do: id
    do_topo(graph, queue, indeg, [])
  end

  defp do_topo(_graph, [], indeg, acc) do
    left = for {id, n} <- indeg, n > 0, do: id
    if left == [], do: {:ok, Enum.reverse(acc)}, else: {:error, left}
  end

  defp do_topo(graph, [id | rest], indeg, acc) do
    {indeg, ready} =
      graph
      |> outgoing(id)
      |> Enum.reduce({indeg, []}, fn e, {deg, ready} ->
        n = deg[e["to"]] - 1
        {Map.put(deg, e["to"], n), if(n == 0, do: [e["to"] | ready], else: ready)}
      end)

    do_topo(graph, rest ++ Enum.reverse(ready), Map.put(indeg, id, -1), [id | acc])
  end

  @doc false
  # Each node's stack of open "For each" scopes, and which one each Collect
  # closes. A "For each" opens its scope on the `item` port only.
  def stacks(graph) do
    {:ok, order} = topo_sort(graph)

    Enum.reduce_while(order, {:ok, %{}, %{}}, fn id, {:ok, stacks, closes} ->
      stack_step(graph, id, stacks, closes)
    end)
  end

  defp stack_step(graph, id, stacks, closes) do
    node = node(graph, id)
    ins = incoming(graph, id)

    in_stacks =
      ins
      |> Enum.map(fn e -> out_stack(graph, stacks, e) end)
      |> Enum.uniq()

    cond do
      length(in_stacks) > 1 ->
        message =
          gettext("%{node} mixes items from inside and outside a \"For each\"",
            node: node["name"] || id
          )

        {:halt, {:error, [{id, message}]}}

      node["type"] == @collect ->
        close_scope(id, ins, in_stacks, stacks, closes)

      true ->
        {:cont, {:ok, Map.put(stacks, id, List.first(in_stacks) || []), closes}}
    end
  end

  defp close_scope(id, ins, in_stacks, stacks, closes) do
    cond do
      in_stacks in [[], [[]]] ->
        {:halt, {:error, [{id, gettext(~s("Collect" must come after a "For each"))}]}}

      length(ins) > 1 ->
        {:halt, {:error, [{id, gettext(~s("Collect" takes one connection; merge first))}]}}

      # Nothing in between: no item would ever arrive inside the scope.
      Enum.any?(ins, &(&1["from"] == List.last(hd(in_stacks)))) ->
        message = gettext(~s(Put at least one node between "For each" and "Collect"))
        {:halt, {:error, [{id, message}]}}

      true ->
        [stack] = in_stacks

        {:cont,
         {:ok, Map.put(stacks, id, Enum.drop(stack, -1)), Map.put(closes, id, List.last(stack))}}
    end
  end

  defp out_stack(graph, stacks, edge) do
    source = node(graph, edge["from"])
    stack = Map.get(stacks, edge["from"], [])

    if source["type"] == @split and (edge["from_port"] || "out") == "item",
      do: stack ++ [source["id"]],
      else: stack
  end

  @doc """
  The node's settings: stored values over the spec's defaults (a field's
  `absent` value, when it declares one, for a key the node has nothing
  stored under: see `PhoenixKitAutomation.Node.fallback/1`).
  """
  def settings(node, %Node{settings: fields}) do
    defaults =
      for f <- fields, not is_nil(Node.fallback(f)), into: %{}, do: {f.key, Node.fallback(f)}

    Map.merge(defaults, node_settings(node))
  end

  @doc "A node's stored settings as a map (anything else reads as none)."
  def node_settings(%{"settings" => %{} = s}), do: s
  def node_settings(_), do: %{}

  @doc "Settings with every placeholder filled from the item."
  def resolve(settings, scope), do: Template.render(settings, scope)

  @doc "A fresh node id not in the graph."
  def new_id(graph, prefix \\ "n") do
    taken = MapSet.new(nodes(graph) ++ edges(graph), & &1["id"])

    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(&"#{prefix}#{&1}")
    |> Enum.find(&(not MapSet.member?(taken, &1)))
  end
end
