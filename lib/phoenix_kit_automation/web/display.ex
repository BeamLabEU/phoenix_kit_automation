defmodule PhoenixKitAutomation.Web.Display do
  @moduledoc false
  # The workflow graph as the canvas draws it, and a run's steps as its overlay.

  alias PhoenixKitAutomation.{Graph, Registry}

  @colors %{
    "Triggers" => "#16a34a",
    "Logic" => "#d97706",
    "Data" => "#0284c7",
    "AI" => "#7c3aed",
    "Instagram" => "#db2777"
  }

  def graph(graph, registry \\ nil) do
    reg = registry || Registry.all()

    %{
      nodes:
        Enum.map(Graph.nodes(graph), fn n ->
          spec = reg[n["type"]]
          pos = n["position"] || %{}

          %{
            id: n["id"],
            name: n["name"] || (spec && spec.name) || n["id"],
            type_name: spec && spec.name,
            icon: (spec && spec.icon) || "hero-question-mark-circle",
            color: spec && Map.get(@colors, spec.category, "#64748b"),
            subtitle: subtitle(n, spec),
            inputs: (spec && spec.inputs) || ["in"],
            outputs: (spec && spec.outputs) || ["out"],
            error_port:
              spec != nil and spec.kind != :trigger and spec.outputs != [] and
                spec.key not in ~w(automation.if automation.filter automation.switch automation.for_each automation.collect automation.merge),
            disabled: n["disabled"] == true,
            x: pos["x"] || 0,
            y: pos["y"] || 0
          }
        end),
      edges:
        Enum.map(Graph.edges(graph), fn e ->
          %{
            id: e["id"],
            from: e["from"],
            from_port: e["from_port"] || "out",
            to: e["to"],
            to_port: e["to_port"] || "in"
          }
        end)
    }
  end

  defp subtitle(n, nil), do: "Unknown type #{n["type"]}"

  defp subtitle(n, spec) do
    s = n["settings"] || %{}

    text =
      cond do
        n["note"] not in [nil, ""] -> n["note"]
        spec.key == "automation.schedule" -> s["cron"]
        spec.key in ["automation.if", "automation.filter"] -> rules_text(s["rules"])
        spec.key == "automation.for_each" -> s["list"]
        is_binary(s["prompt"]) -> s["prompt"]
        is_binary(s["url"]) -> s["url"]
        is_binary(s["text"]) -> s["text"]
        true -> spec.description
      end

    text && String.slice(to_string(text), 0, 90)
  end

  defp rules_text(rules) when is_list(rules) and rules != [] do
    Enum.map_join(rules, " and ", fn r -> "#{r["path"]} #{op(r["op"])} #{r["value"]}" end)
  end

  defp rules_text(_), do: "No rules yet"

  defp op("eq"), do: "="
  defp op("ne"), do: "≠"
  defp op("gt"), do: ">"
  defp op("gte"), do: "≥"
  defp op("lt"), do: "<"
  defp op("lte"), do: "≤"
  defp op(o), do: o

  @doc """
  The overlay of a run: node statuses (the "worst" among a loop's
  occurrences: running > failed > waiting > ready > succeeded > skipped),
  "done/total" badges for nodes inside loops, and connection states.
  """
  def overlay(graph, steps) do
    by_node = Enum.group_by(steps, & &1.node_id)

    status =
      Map.new(by_node, fn {node, list} -> {node, combined(Enum.map(list, & &1.status))} end)

    badges =
      by_node
      |> Enum.filter(fn {_n, list} ->
        length(list) > 1 or Enum.any?(list, &(&1.occurrence != ""))
      end)
      |> Map.new(fn {n, list} ->
        done = Enum.count(list, &(&1.status in ["succeeded", "skipped", "failed", "cancelled"]))
        {n, "#{done}/#{length(list)}"}
      end)

    edges =
      Graph.edges(graph)
      |> Map.new(fn e ->
        src = Map.get(by_node, e["from"], [])
        dst = Map.get(by_node, e["to"], [])
        port = e["from_port"] || "out"

        state =
          cond do
            Enum.any?(dst, &(&1.status == "running")) and
                Enum.any?(src, &(port in (&1.ports || []))) ->
              "flow"

            Enum.any?(src, &(port in (&1.ports || []))) ->
              "live"

            src != [] and Enum.all?(src, &(&1.status in ["succeeded", "skipped", "failed"])) ->
              "dead"

            true ->
              nil
          end

        {e["id"], state}
      end)
      |> Enum.reject(fn {_, v} -> is_nil(v) end)
      |> Map.new()

    %{status: status, badges: badges, edges: edges}
  end

  @order ~w(running failed waiting ready succeeded cancelled skipped)

  defp combined(statuses) do
    Enum.find(@order, "skipped", &(&1 in statuses))
  end
end
