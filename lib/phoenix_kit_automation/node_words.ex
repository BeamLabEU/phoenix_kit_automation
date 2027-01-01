defmodule PhoenixKitAutomation.NodeWords do
  @moduledoc false
  # The texts of Automation's own nodes in the viewer's language. The registry
  # keeps the English specs: it is cached in `:persistent_term`, so a
  # translation made while it is built would stay in the first visitor's
  # language. A copy is translated here, where a page shows it. The msgids come
  # from the `gettext_noop/1` calls in `Nodes.Builtin`. Another module's node
  # arrives with its own words and is shown as it came.
  #
  # Only words are translated. Keys, defaults, option values, port names,
  # categories and placeholders are identifiers.

  use Gettext, backend: PhoenixKitAutomation.Gettext

  alias PhoenixKitAutomation.{Node, Nodes.Builtin}

  @doc "A node spec as the viewer reads it."
  def translate(%Node{provider: Builtin} = spec) do
    %{
      spec
      | name: word(spec.name),
        description: word(spec.description),
        details: word(spec.details),
        settings: Enum.map(spec.settings, &field/1)
    }
  end

  def translate(spec), do: spec

  def registry(registry), do: Map.new(registry, fn {key, spec} -> {key, translate(spec)} end)

  @doc "`Registry.palette/0`, its nodes translated and in the order of their names."
  def palette(palette) do
    for {category, specs} <- palette do
      {category, specs |> Enum.map(&translate/1) |> Enum.sort_by(&{rank(&1.kind), &1.name})}
    end
  end

  # As `Registry.palette/0` orders the kinds.
  defp rank(:trigger), do: 0
  defp rank(:logic), do: 2
  defp rank(_), do: 1

  @doc "A category's heading. The category itself is a key and stays as it is."
  def category("Triggers"), do: gettext("Triggers")
  def category("Logic"), do: gettext("Logic")
  def category("Data"), do: gettext("Data")
  def category("Other"), do: gettext("Other")
  def category(other), do: other

  @doc "A setting's label."
  def field_label(%Node{provider: Builtin}, field), do: word(field.label)
  def field_label(_spec, field), do: field.label

  @doc """
  The spec of a node being added, its person-readable defaults (the question,
  the message) in the adder's language: they are written into the graph and are
  the adder's own text from then on, as the node's name is.
  """
  def for_new_node(%Node{provider: Builtin, key: key} = spec),
    do: %{spec | settings: Enum.map(spec.settings, &new_default(key, &1))}

  def for_new_node(spec), do: spec

  defp new_default("automation.approval", %{key: "question"} = field),
    do: %{field | default: word(field.default)}

  defp new_default("automation.fail", %{key: "message"} = field),
    do: %{field | default: word(field.default)}

  defp new_default(_key, field), do: field

  # The two defaults a person reads in a node's panel. A node that still holds
  # one, or nothing, shows it in the viewer's language, and reading the form
  # back leaves out what only came from that: the graph keeps what it had.
  @shown_defaults %{"automation.approval" => "question", "automation.fail" => "message"}

  @doc "A node's settings as its panel shows them."
  def shown_settings(spec, settings) do
    case shown_default(spec) do
      {key, default} ->
        if settings[key] in [nil, default],
          do: Map.put(settings, key, word(default)),
          else: settings

      nil ->
        settings
    end
  end

  @doc "The panel's params, without a default that is only there because it was shown."
  def unshown_params(spec, params, stored) do
    with {key, default} <- shown_default(spec),
         true <- stored[key] in [nil, default] and params[key] == word(default) do
      Map.delete(params, key)
    else
      _ -> params
    end
  end

  defp shown_default(%Node{provider: Builtin, key: node_key, settings: fields}) do
    key = @shown_defaults[node_key]
    field = Enum.find(fields, &(&1.key == key))
    if field, do: {key, field.default}
  end

  defp shown_default(_spec), do: nil

  defp field(field) do
    %{field | label: word(field.label), help: word(field.help), options: options(field.options)}
  end

  # A fixed list holds our labels; an `{m, f, a}` answers data (workflow names).
  defp options(list) when is_list(list) do
    Enum.map(list, fn
      {label, value} -> {word(label), value}
      value -> value
    end)
  end

  defp options(other), do: other

  defp word(text) when is_binary(text) and text != "",
    do: Gettext.gettext(PhoenixKitAutomation.Gettext, text)

  defp word(text), do: text
end
