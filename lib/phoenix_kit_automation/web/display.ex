defmodule PhoenixKitAutomation.Web.Display do
  @moduledoc false
  # The workflow graph as the canvas draws it, and a run's steps as its overlay.

  use Gettext, backend: PhoenixKitAutomation.Gettext

  alias PhoenixKitAutomation.{Graph, NodeWords, Registry}
  alias PhoenixKitAutomation.Web.{Fields, StoredWords}

  @colors %{
    "Triggers" => "#16a34a",
    "Logic" => "#d97706",
    "Data" => "#0284c7",
    "AI" => "#7c3aed",
    "Instagram" => "#db2777"
  }

  @no_error_port ~w(automation.if automation.filter automation.switch automation.for_each automation.collect automation.merge)

  def graph(graph, registry \\ nil) do
    # A registry passed in is already in the viewer's language.
    reg = registry || NodeWords.registry(Registry.all())

    # A placeholder names a node by its id or by the key its result is
    # put under (`output_key`); both read as the node's name, as its box
    # shows it. An id wins over another node's output key.
    named =
      Enum.map(Graph.nodes(graph), fn n ->
        spec = reg[n["type"]]
        {n, StoredWords.node_name(n) || (spec && spec.name) || n["id"]}
      end)

    by_key =
      for {n, name} <- named,
          key = get_in(n, ["settings", "output_key"]),
          is_binary(key) and key != "",
          into: %{},
          do: {key, name}

    names = Map.merge(by_key, Map.new(named, fn {n, name} -> {n["id"], name} end))

    # Option lists asked once per drawing (an endpoint list is a query).
    options = option_lists(named, reg)

    %{
      nodes: Enum.map(Graph.nodes(graph), &display_node(&1, reg[&1["type"]], names, options)),
      edges: Enum.map(Graph.edges(graph), &display_edge/1)
    }
  end

  defp display_node(n, nil, names, _options),
    do:
      Map.merge(base_node(n), %{
        name: StoredWords.node_name(n) || n["id"],
        subtitle: subtitle(n, nil, names)
      })

  defp display_node(n, spec, names, options) do
    Map.merge(base_node(n), %{
      name: StoredWords.node_name(n) || spec.name || n["id"],
      type_name: spec.name,
      icon: spec.icon || "hero-question-mark-circle",
      color: Map.get(@colors, spec.category, "#64748b"),
      subtitle: subtitle(n, spec, names),
      detail: detail(n, spec, names, options),
      hint: spec.details || spec.description,
      inputs: spec.inputs || ["in"],
      outputs: spec.outputs || ["out"],
      error_port: error_port?(spec)
    })
  end

  defp base_node(n) do
    pos = n["position"] || %{}

    %{
      id: n["id"],
      type_name: nil,
      icon: "hero-question-mark-circle",
      color: nil,
      inputs: ["in"],
      outputs: ["out"],
      error_port: false,
      disabled: n["disabled"] == true,
      x: pos["x"] || 0,
      y: pos["y"] || 0
    }
  end

  defp error_port?(spec),
    do: spec.kind != :trigger and spec.outputs != [] and spec.key not in @no_error_port

  defp display_edge(e) do
    %{
      id: e["id"],
      from: e["from"],
      from_port: e["from_port"] || "out",
      to: e["to"],
      to_port: e["to_port"] || "in"
    }
  end

  defp subtitle(n, nil, _names),
    do: gettext("Unknown type %{type}", type: to_string(n["type"]))

  # What the box says under its name: the person's note, else what this
  # node is set to do (a prompt, a URL, rules), else what the kind does.
  # Placeholders are shown by name ("Describe › description"), never as
  # raw `{{ … }}`.
  defp subtitle(n, spec, names) do
    s = n["settings"] || %{}

    text =
      if n["note"] in [nil, ""],
        do: by_type(spec.key, s) || first_text(s) || spec.description,
        else: n["note"]

    text = if is_binary(text), do: text |> readable(names) |> String.slice(0, 110)

    # A trigger collecting in batches says when, first.
    case {spec.kind, s["when"], s["when_cron"]} do
      {:trigger, "schedule", cron} when is_binary(cron) ->
        PhoenixKitAutomation.Cron.describe(cron) <> if(text, do: " · " <> text, else: "")

      _ ->
        text
    end
  end

  @doc false
  # `{{ describe.json.description }}` → "‹Describe › description›": the first
  # segment named by its node when it is one, the plumbing segments
  # (json, data, output) left out.
  def readable(text, names \\ %{}) do
    text =
      Regex.replace(~r/\{\{([^{}]*)\}\}/, text, fn _, expr ->
        expr = String.trim(expr)
        # `a | or: b` reads "‹A› or ‹B›"; other filters are left out.
        [path | filters] = String.split(expr, "|")

        alternatives =
          for f <- filters,
              [name, arg] <- [String.split(f, ":", parts: 2)],
              String.trim(name) == "or",
              do: placeholder(arg, names)

        Enum.reduce(alternatives, placeholder(path, names), fn alternative, text ->
          gettext("%{first} or %{second}", first: text, second: alternative)
        end)
      end)

    text |> String.replace(~r/\s+/, " ") |> String.trim()
  end

  # What the box shows zoomed in close: each setting that has a value, by
  # its label, in full ("Prompt: Describe this photograph…").
  defp detail(n, spec, names, options) do
    s = NodeWords.shown_settings(spec, PhoenixKitAutomation.Graph.settings(n, spec))

    lines =
      for f <- spec.settings,
          f.key not in ["output_key"],
          text = setting_text(s[f.key], f, options),
          text not in [nil, ""],
          do: "#{f.label}: " <> readable(text, names)

    note = if n["note"] in [nil, ""], do: [], else: [n["note"]]

    case note ++ lines do
      [] -> nil
      all -> all |> Enum.join("\n") |> String.slice(0, 600)
    end
  end

  defp setting_text(v, %{type: t} = f, options) when t in [:select, :multiselect] do
    labels = Map.get(options, {f.key, f.options}, %{})

    v
    |> List.wrap()
    |> Enum.map(&(Map.get(labels, option_key(&1)) || scalar(&1)))
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
  end

  defp setting_text(v, %{type: :boolean}, _) when is_boolean(v),
    do: if(v, do: pgettext("setting value", "yes"), else: pgettext("setting value", "no"))

  defp setting_text(v, %{type: :conditions}, _), do: if(is_list(v) and v != [], do: rules_text(v))

  defp setting_text(v, _, _) when is_list(v),
    do: v |> Enum.map(&scalar/1) |> Enum.reject(&is_nil/1) |> Enum.join(", ")

  defp setting_text(v, _, _), do: scalar(v)

  # A graph stored by code can hold a map here, which is no option.
  defp option_key(v) when is_atom(v) or is_binary(v) or is_number(v), do: to_string(v)
  defp option_key(_), do: nil

  defp option_lists(named, reg) do
    for {n, _} <- named,
        spec = reg[n["type"]],
        spec,
        f <- spec.settings,
        f.type in [:select, :multiselect],
        uniq: true,
        into: %{} do
      labels =
        try do
          f
          |> PhoenixKitAutomation.Node.options()
          |> Map.new(fn
            {label, value} -> {to_string(value), to_string(label)}
            value -> {to_string(value), to_string(value)}
          end)
        rescue
          _ -> %{}
        end

      {{f.key, f.options}, labels}
    end
  end

  defp placeholder(path, names) do
    segments =
      path
      |> String.trim()
      |> String.split([".", "[", "]"], trim: true)
      |> Enum.reject(&(&1 in ~w(json data output result)))

    case segments do
      [] -> "‹" <> pgettext("placeholder", "item") <> "›"
      [first | rest] -> "‹" <> Enum.join([Map.get(names, first) || first | rest], " › ") <> "›"
    end
  end

  defp by_type("automation.schedule", %{"cron" => c}) when is_binary(c),
    do: PhoenixKitAutomation.Cron.describe(c)

  defp by_type("automation.if", s), do: rules_text(s["rules"])
  defp by_type("automation.filter", s), do: rules_text(s["rules"])
  defp by_type("automation.for_each", %{"list" => l}) when is_binary(l), do: l

  defp by_type("automation.save_record", %{"collection" => c} = s) when is_binary(c),
    do: gettext("Into %{collection}, key %{key}", collection: c, key: scalar(s["key"]) || "?")

  defp by_type("automation.http", %{"url" => url} = s) when is_binary(url),
    do: "#{String.upcase(scalar(s["method"]) || "get")} #{url}"

  defp by_type("automation.wait", s),
    do: (m = scalar(s["minutes"])) && gettext("For %{minutes} min", minutes: m)

  defp by_type(_key, _s), do: nil

  defp scalar(v) when is_binary(v) or is_number(v), do: to_string(v)
  defp scalar(_), do: nil

  defp first_text(s), do: Enum.find_value(["prompt", "url", "text"], &(is_binary(s[&1]) && s[&1]))

  defp rules_text(rules) when is_list(rules) and rules != [] do
    rules
    |> Enum.filter(&is_map/1)
    |> Enum.map(fn r -> "#{text(r["path"])} #{Fields.op_label(r["op"])} #{text(r["value"])}" end)
    |> case do
      [] ->
        ""

      [first | rest] ->
        Enum.reduce(rest, first, fn rule, text ->
          gettext("%{first} and %{second}", first: text, second: rule)
        end)
    end
  end

  defp rules_text(_), do: gettext("No rules yet")

  defp text(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: to_string(v)
  defp text(v), do: JSON.encode!(v)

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

        {e["id"], edge_state(src, dst, port)}
      end)
      |> Enum.reject(fn {_, v} -> is_nil(v) end)
      |> Map.new()

    %{status: status, badges: badges, edges: edges}
  end

  defp edge_state(src, dst, port) do
    fired = Enum.any?(src, &(port in (&1.ports || [])))

    cond do
      fired and Enum.any?(dst, &(&1.status == "running")) -> "flow"
      fired -> "live"
      src != [] and Enum.all?(src, &(&1.status in ["succeeded", "skipped", "failed"])) -> "dead"
      true -> nil
    end
  end

  @order ~w(running failed waiting ready succeeded cancelled skipped)

  defp combined(statuses) do
    Enum.find(@order, "skipped", &(&1 in statuses))
  end
end
