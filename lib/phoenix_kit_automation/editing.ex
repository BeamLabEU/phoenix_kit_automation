defmodule PhoenixKitAutomation.Editing do
  @moduledoc """
  Changes to a draft graph, as the editor makes them. Pure functions on the
  stored graph shape (`PhoenixKitAutomation.Graph`); each returns
  `{:ok, graph}` (some with the new id) or `{:error, message}`.
  """

  use Gettext, backend: PhoenixKitAutomation.Gettext

  alias PhoenixKitAutomation.{Graph, Node}

  @doc "Adds a node of `spec` at x, y with its default settings; `{:ok, graph, id}`."
  def add_node(graph, %Node{} = spec, x, y) do
    prefix = spec.key |> String.split(".") |> List.last() |> String.replace(~r/[^a-z0-9]/, "")
    id = Graph.new_id(graph, prefix)
    defaults = for f <- spec.settings, f.default != nil, into: %{}, do: {f.key, f.default}

    node = %{
      "id" => id,
      "type" => spec.key,
      "name" => unique_name(graph, spec.name),
      "settings" => defaults,
      "position" => %{"x" => round(x), "y" => round(y)}
    }

    {:ok, Map.update(graph, "nodes", [node], &(&1 ++ [node])), id}
  end

  defp unique_name(graph, name) do
    taken = MapSet.new(Graph.nodes(graph), & &1["name"])

    if MapSet.member?(taken, name),
      do: Enum.find(Stream.map(2..999, &"#{name} #{&1}"), &(not MapSet.member?(taken, &1))),
      else: name
  end

  def move(graph, moves) when is_list(moves) do
    by_id = Map.new(Enum.filter(moves, &is_map/1), fn m -> {m["id"], {m["x"], m["y"]}} end)

    nodes =
      Enum.map(Graph.nodes(graph), fn n ->
        case by_id[n["id"]] do
          {x, y} when is_number(x) and is_number(y) ->
            Map.put(n, "position", %{"x" => round(x), "y" => round(y)})

          _ ->
            n
        end
      end)

    {:ok, Map.put(graph, "nodes", nodes)}
  end

  def move(graph, _moves), do: {:ok, graph}

  @doc "Connects an output to an input; refuses self-links, duplicates and loops."
  def connect(graph, from, from_port, to, to_port, registry) do
    edge = %{
      "id" => Graph.new_id(graph, "e"),
      "from" => from,
      "from_port" => from_port || "out",
      "to" => to,
      "to_port" => to_port || "in"
    }

    case connect_refusal(graph, from, to, edge, registry) do
      nil -> add_edge_without_loop(graph, edge)
      reason -> {:error, reason}
    end
  end

  defp connect_refusal(graph, from, to, edge, registry) do
    cond do
      Graph.node(graph, from) == nil or Graph.node(graph, to) == nil ->
        gettext("That node is no longer on the canvas; refresh and try again.")

      from == to ->
        gettext("A node cannot connect to itself.")

      trigger_node?(graph, to, registry) ->
        gettext("A trigger starts the workflow; nothing can connect into it.")

      already_connected?(graph, from, to, edge["from_port"]) ->
        gettext("Those two are already connected.")

      true ->
        nil
    end
  end

  defp trigger_node?(graph, id, registry) do
    to_spec = registry[(Graph.node(graph, id) || %{})["type"]]
    to_spec && to_spec.kind == :trigger
  end

  defp already_connected?(graph, from, to, from_port) do
    Enum.any?(
      Graph.edges(graph),
      &(&1["from"] == from and &1["to"] == to and &1["from_port"] == from_port)
    )
  end

  defp add_edge_without_loop(graph, edge) do
    new = Map.update(graph, "edges", [edge], &(&1 ++ [edge]))

    case Graph.topo_sort(new) do
      {:ok, _} ->
        {:ok, new}

      {:error, _} ->
        {:error, gettext("That connection would make a loop. Use \"For each\" to repeat work.")}
    end
  end

  def delete(graph, node_ids, edge_ids) when is_list(node_ids) and is_list(edge_ids) do
    nodes = Enum.reject(Graph.nodes(graph), &(&1["id"] in node_ids))

    edges =
      Enum.reject(Graph.edges(graph), fn e ->
        e["id"] in edge_ids or e["from"] in node_ids or e["to"] in node_ids
      end)

    {:ok, Map.merge(graph, %{"nodes" => nodes, "edges" => edges})}
  end

  def delete(graph, _node_ids, _edge_ids), do: {:ok, graph}

  @doc "Pastes copied nodes (with the edges between them) at x, y under fresh ids; `{:ok, graph, new_ids}`."
  def paste(graph, nodes, edges, x, y) do
    origin = {min_coord(nodes, "x"), min_coord(nodes, "y")}

    {graph, ids} =
      Enum.reduce(nodes, {graph, %{}}, fn copied, acc ->
        paste_node(graph, copied, origin, {x, y}, acc)
      end)

    graph = Enum.reduce(edges, graph, &paste_edge(&1, &2, ids))

    {:ok, graph, Map.values(ids)}
  end

  defp min_coord(nodes, axis) do
    nodes
    |> Enum.map(&(&1[axis] || get_in(&1, ["position", axis]) || 0))
    |> Enum.min(fn -> 0 end)
  end

  defp paste_node(graph, copied, {min_x, min_y}, {x, y}, {g, ids}) do
    case Graph.node(graph, copied["id"]) do
      nil ->
        {g, ids}

      original ->
        new_id = Graph.new_id(g, String.replace(original["id"], ~r/\d+$/, ""))
        cx = (copied["x"] || 0) - min_x + x
        cy = (copied["y"] || 0) - min_y + y

        node =
          original
          |> Map.put("id", new_id)
          |> Map.put("name", unique_name(g, original["name"] || new_id))
          |> Map.put("position", %{"x" => round(cx), "y" => round(cy)})

        {Map.update(g, "nodes", [node], &(&1 ++ [node])), Map.put(ids, original["id"], new_id)}
    end
  end

  defp paste_edge(e, g, ids) do
    case {ids[e["from"]], ids[e["to"]]} do
      {nil, _} ->
        g

      {_, nil} ->
        g

      {f, t} ->
        edge = %{
          "id" => Graph.new_id(g, "e"),
          "from" => f,
          "from_port" => e["from_port"] || "out",
          "to" => t,
          "to_port" => e["to_port"] || "in"
        }

        Map.update(g, "edges", [edge], &(&1 ++ [edge]))
    end
  end

  def update_node(graph, id, fun) do
    nodes = Enum.map(Graph.nodes(graph), fn n -> if n["id"] == id, do: fun.(n), else: n end)
    {:ok, Map.put(graph, "nodes", nodes)}
  end

  @doc "Positions from `PhoenixLiveFlow.Layout`."
  def layout(graph) do
    heights =
      Map.new(Graph.nodes(graph), fn n -> {n["id"], 110} end)

    pos =
      PhoenixLiveFlow.Layout.layered(Graph.nodes(graph), Graph.edges(graph),
        heights: heights,
        origin: {40, 40}
      )

    nodes =
      Enum.map(Graph.nodes(graph), fn n ->
        case pos[n["id"]] do
          {x, y} -> Map.put(n, "position", %{"x" => x, "y" => y})
          nil -> n
        end
      end)

    {:ok, Map.put(graph, "nodes", nodes)}
  end
end
