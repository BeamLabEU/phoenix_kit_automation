defmodule PhoenixKitAutomation.Web.Fields do
  @moduledoc false
  # A node's settings form: one input per field type, and reading it back.
  use Phoenix.Component
  use Gettext, backend: PhoenixKitAutomation.Gettext

  import PhoenixKitAutomation.Web.Helpers, only: [mark: 1, sentence: 1]
  import PhoenixKitWeb.Components.Core.Select, only: [select: 1]

  alias PhoenixKitAutomation.{Condition, Node}
  alias PhoenixKitAutomation.Json

  attr(:field, :map, required: true)
  attr(:value, :any, default: nil)
  attr(:error, :string, default: nil)
  attr(:raw, :string, default: nil, doc: "unparsed text of a JSON field")
  attr(:disabled, :boolean, default: false)
  attr(:settings, :map, default: %{}, doc: "the node's settings, for `show_if`")

  def field_input(assigns) do
    ~H"""
    <div :if={Node.shown?(@field, @settings)} class="flex flex-col gap-1 w-full">
      <span class="text-sm font-medium">
        {@field.label}<span :if={@field.required} class="text-error"> *</span>
      </span>
      {render_input(assigns)}
      <p :if={@error} class="text-error text-xs">{@error}</p>
      <p :if={@field.help} class="text-xs text-base-content/60">{@field.help}</p>
    </div>
    """
  end

  defp render_input(%{field: %{type: type}} = assigns) when type in [:string, :path, :cron] do
    ~H"""
    <input
      type="text"
      name={"s[#{@field.key}]"}
      value={to_text(@value)}
      placeholder={@field.placeholder}
      class="input input-sm w-full font-mono"
      disabled={@disabled}
      phx-debounce="400"
    />
    """
  end

  defp render_input(%{field: %{type: :template}} = assigns) do
    ~H"""
    <textarea
      name={"s[#{@field.key}]"}
      rows={if String.length(to_text(@value)) > 60, do: 3, else: 1}
      placeholder={@field.placeholder}
      class="textarea textarea-sm w-full font-mono text-xs leading-snug"
      disabled={@disabled}
      phx-debounce="400"
    >{to_text(@value)}</textarea>
    """
  end

  defp render_input(%{field: %{type: :text}} = assigns) do
    ~H"""
    <textarea
      name={"s[#{@field.key}]"}
      rows="4"
      placeholder={@field.placeholder}
      class="textarea textarea-sm w-full text-sm"
      disabled={@disabled}
      phx-debounce="400"
    >{to_text(@value)}</textarea>
    """
  end

  defp render_input(%{field: %{type: type}} = assigns) when type in [:number, :integer] do
    ~H"""
    <input
      type="number"
      step={if @field.type == :integer, do: "1", else: "any"}
      name={"s[#{@field.key}]"}
      value={@value}
      class="input input-sm w-full"
      disabled={@disabled}
      phx-debounce="400"
    />
    """
  end

  defp render_input(%{field: %{type: :boolean}} = assigns) do
    ~H"""
    <input type="hidden" name={"s[#{@field.key}]"} value="false" />
    <input
      type="checkbox"
      name={"s[#{@field.key}]"}
      value="true"
      checked={@value in [true, "true"]}
      class="toggle toggle-sm toggle-primary"
      disabled={@disabled}
    />
    """
  end

  defp render_input(%{field: %{type: :select}} = assigns) do
    assigns = assign(assigns, options: options(assigns.field), value: choice(assigns.value))

    ~H"""
    <.select
      name={"s[#{@field.key}]"}
      value={@value}
      prompt={if !@field.required or @value in [nil, ""], do: "—"}
      options={@options}
      class="select-sm"
      disabled={@disabled}
    />
    """
  end

  defp render_input(%{field: %{type: type}} = assigns) when type in [:list, :multiselect] do
    ~H"""
    <textarea
      name={"s[#{@field.key}]"}
      rows="3"
      placeholder={gettext("One per line")}
      class="textarea textarea-sm w-full font-mono text-xs"
      disabled={@disabled}
      phx-debounce="400"
    >{Enum.join(List.wrap(@value), "\n")}</textarea>
    """
  end

  defp render_input(%{field: %{type: :keyvalue}} = assigns) do
    ~H"""
    <textarea
      name={"s[#{@field.key}]"}
      rows="4"
      placeholder={gettext("name = {{ value }}")}
      class="textarea textarea-sm w-full font-mono text-xs"
      disabled={@disabled}
      phx-debounce="400"
    >{keyvalue_text(@value)}</textarea>
    <p class="text-xs text-base-content/60 mt-1">
      <.sentence text={gettext("One per line: %{example}.", example: mark("example"))}>
        <:part name="example"><code>{pgettext("rule", "field")} = {pgettext("rule", "value")}</code></:part>
      </.sentence>
    </p>
    """
  end

  defp render_input(%{field: %{type: :json}} = assigns) do
    ~H"""
    <textarea
      name={"s[#{@field.key}]"}
      rows="5"
      class={["textarea textarea-sm w-full font-mono text-xs", @error && "textarea-error"]}
      disabled={@disabled}
      phx-debounce="600"
    >{@raw || json_text(@value)}</textarea>
    """
  end

  defp render_input(%{field: %{type: :conditions}} = assigns) do
    assigns = assign(assigns, rules: List.wrap(assigns.value), ops: Condition.ops())

    ~H"""
    <div class="space-y-2">
      <div :for={{rule, i} <- Enum.with_index(@rules)} class="flex gap-1 items-center">
        <input
          type="text"
          name={"s[#{@field.key}][#{i}][path]"}
          value={rule["path"]}
          placeholder={pgettext("rule", "field")}
          class="input input-xs w-24 font-mono"
          phx-debounce="400"
          disabled={@disabled}
        />
        <label class="select select-xs w-32">
          <select name={"s[#{@field.key}][#{i}][op]"} disabled={@disabled}>
            <option :for={op <- @ops} value={op} selected={rule["op"] == op}>{op_label(op)}</option>
          </select>
        </label>
        <input
          type="text"
          name={"s[#{@field.key}][#{i}][value]"}
          value={to_text(rule["value"])}
          placeholder={pgettext("rule", "value")}
          class="input input-xs flex-1 font-mono min-w-0"
          phx-debounce="400"
          disabled={@disabled}
        />
        <button
          :if={!@disabled}
          type="button"
          class="btn btn-ghost btn-xs btn-square"
          phx-click="rule_remove"
          phx-value-field={@field.key}
          phx-value-index={i}
          aria-label={gettext("Remove rule")}
        >
          ×
        </button>
      </div>
      <button :if={!@disabled} type="button" class="btn btn-ghost btn-xs" phx-click="rule_add" phx-value-field={@field.key}>
        {gettext("+ Rule")}
      </button>
    </div>
    """
  end

  defp render_input(assigns) do
    ~H"""
    <input type="text" name={"s[#{@field.key}]"} value={to_text(@value)} class="input input-sm w-full" />
    """
  end

  # A graph stored by code can hold anything here; a map or a list is no
  # choice, and has no text to compare with the options.
  defp choice(value) when is_map(value) or is_list(value) or is_tuple(value), do: nil
  defp choice(value), do: value

  def options(field) do
    field
    |> Node.options()
    |> Enum.map(fn
      {label, value} -> {label, value}
      value -> {to_string(value), value}
    end)
  end

  @doc "A condition's operator in words."
  def op_label("eq"), do: "="
  def op_label("ne"), do: "≠"
  def op_label("gt"), do: ">"
  def op_label("gte"), do: "≥"
  def op_label("lt"), do: "<"
  def op_label("lte"), do: "≤"
  def op_label("contains"), do: pgettext("operator", "contains")
  def op_label("not_contains"), do: pgettext("operator", "doesn't contain")
  def op_label("starts_with"), do: pgettext("operator", "starts with")
  def op_label("ends_with"), do: pgettext("operator", "ends with")
  def op_label("in"), do: pgettext("operator", "is one of")
  def op_label("exists"), do: pgettext("operator", "exists")
  def op_label("not_exists"), do: pgettext("operator", "is missing")
  def op_label("empty"), do: pgettext("operator", "is empty")
  def op_label("not_empty"), do: pgettext("operator", "isn't empty")
  def op_label("true"), do: pgettext("operator", "is true")
  def op_label("false"), do: pgettext("operator", "is false")
  def op_label("matches"), do: pgettext("operator", "matches regex")
  def op_label(op), do: to_string(op)

  defp to_text(nil), do: ""
  defp to_text(v) when is_binary(v), do: v
  defp to_text(v) when is_map(v) or is_list(v), do: JSON.encode!(v)
  defp to_text(v), do: to_string(v)

  defp json_text(nil), do: ""
  defp json_text(v), do: Json.encode_pretty!(v)

  defp keyvalue_text(list) when is_list(list),
    do:
      Enum.map_join(list, "\n", fn
        %{"key" => k, "value" => v} -> "#{k} = #{to_text(v)}"
        _ -> ""
      end)

  defp keyvalue_text(_), do: ""

  @doc """
  The settings a form submitted, typed by the fields: `{settings, json_errors}`
  where `json_errors` maps a field key to `{raw_text, message}` (the field
  keeps its previous value).
  """
  def parse(params, fields, previous) do
    Enum.reduce(fields, {previous, %{}}, fn field, state ->
      case Map.fetch(params, field.key) do
        :error -> state
        {:ok, raw} -> put_cast(state, field, raw)
      end
    end)
  end

  defp put_cast({acc, errors}, field, raw) do
    case cast(field.type, raw) do
      {:ok, value} -> {Map.put(acc, field.key, value), errors}
      {:error, msg} -> {acc, Map.put(errors, field.key, {raw, msg})}
    end
  end

  # A form sends strings; a map (nested params) is never a valid value, and
  # a list is taken as lines.
  defp cast(type, raw) when is_map(raw) and type != :conditions,
    do: {:error, gettext("Not a valid value")}

  defp cast(type, raw) when is_list(raw) and type in [:list, :multiselect, :keyvalue],
    do: cast(type, raw |> Enum.filter(&is_binary/1) |> Enum.join("\n"))

  defp cast(type, raw) when is_list(raw) and type != :conditions,
    do: {:error, gettext("Not a valid value")}

  defp cast(type, raw) when type in [:number, :integer] do
    case String.trim(to_string(raw)) do
      "" -> {:ok, nil}
      s -> parse_number(type, s)
    end
  end

  defp cast(:boolean, raw), do: {:ok, raw in ["true", true]}

  defp cast(type, raw) when type in [:list, :multiselect],
    do:
      {:ok,
       raw
       |> to_string()
       |> String.split("\n")
       |> Enum.map(&String.trim/1)
       |> Enum.reject(&(&1 == ""))}

  defp cast(:keyvalue, raw) do
    lines = raw |> to_string() |> String.split("\n") |> Enum.reject(&(String.trim(&1) == ""))

    case Enum.find(lines, &(pair(&1) == [])) do
      nil ->
        {:ok, Enum.flat_map(lines, &pair/1)}

      bad ->
        {:error,
         gettext("Each line is key = value (not: %{line})",
           line: String.slice(String.trim(bad), 0, 30)
         )}
    end
  end

  defp cast(:json, raw) do
    case String.trim(to_string(raw)) do
      "" ->
        {:ok, nil}

      text ->
        case Json.decode(text) do
          {:ok, v} ->
            {:ok, v}

          {:error, e} ->
            {:error, gettext("Not valid JSON: %{reason}", reason: Json.error_text(e))}
        end
    end
  end

  defp cast(:conditions, %{} = rows) do
    rules =
      rows
      |> Enum.flat_map(fn {i, r} ->
        case Integer.parse(to_string(i)) do
          {n, ""} when is_map(r) -> [{n, r}]
          _ -> []
        end
      end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {_, r} ->
        r |> Map.take(["path", "op", "value"]) |> Map.filter(fn {_, v} -> is_binary(v) end)
      end)

    # A row with no field yet is kept: the form is read on every change, so
    # dropping it would take the row away from under whoever is filling it in
    # (the operator picked first, the field cleared to retype it). It does
    # nothing at run time and stops switch-on until it is filled or removed.

    {:ok, rules}
  end

  defp cast(:conditions, _), do: {:ok, []}
  defp cast(_type, raw), do: {:ok, raw}

  defp parse_number(:integer, s) do
    case Integer.parse(s) do
      {n, ""} -> {:ok, n}
      _ -> {:error, gettext("A whole number")}
    end
  end

  defp parse_number(:number, s) do
    # ".5" and "5." are numbers to a browser.
    s = s |> String.replace(~r/^(-?)\./, "\\g{1}0.") |> String.replace(~r/\.$/, "")

    case Float.parse(s) do
      {f, ""} -> {:ok, if(f == trunc(f) and not String.contains?(s, "."), do: trunc(f), else: f)}
      _ -> {:error, gettext("A number")}
    end
  end

  defp pair(line) do
    case String.split(line, "=", parts: 2) do
      [k, v] ->
        if String.trim(k) == "",
          do: [],
          else: [%{"key" => String.trim(k), "value" => String.trim(v)}]

      _ ->
        []
    end
  end
end
