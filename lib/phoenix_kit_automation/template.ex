defmodule PhoenixKitAutomation.Template do
  @moduledoc """
  `{{ path }}` placeholders in node settings, filled from the item.

  A path is dot-separated keys and list indexes: `caption`,
  `describe.text`, `media.0.file_uuid`, `post["alt text"]` is not supported
  (keys are plain words, digits, `_` and `-`). `item` at the start is
  optional (`{{ item.caption }}` = `{{ caption }}`); `run.uuid`,
  `run.title` and `run.input` read the run.

  A setting that is exactly one placeholder keeps the value's type (a list
  stays a list, a number a number); inside text every value is written as
  text (maps and lists as JSON, nil as nothing).

  Filters, after a `|`: `default: "text"`, `or: other.path` (another
  value of the item when this one is empty), `json`, `join: ", "`,
  `upcase`, `downcase`, `trim`, `length`, `first`, `last`, `truncate: 200`.

  No code runs: a template is a lookup and a few filters, nothing else.
  Limits: 64 placeholders per string, paths of 32 parts, 100 000 characters
  of output.
  """

  @placeholder ~r/\{\{\s*(.+?)\s*\}\}/s
  @max_placeholders 64
  @max_parts 32
  @max_output 100_000

  @doc "Fills every string in `value` (maps and lists walked) from `scope`."
  @spec render(term(), map()) :: term()
  def render(value, scope) when is_binary(value), do: render_string(value, scope)

  def render(%{} = map, scope) when not is_struct(map),
    do: Map.new(map, fn {k, v} -> {k, render(v, scope)} end)

  def render(list, scope) when is_list(list), do: Enum.map(list, &render(&1, scope))
  def render(other, _scope), do: other

  @doc "Whether a string holds a placeholder."
  def template?(value) when is_binary(value), do: Regex.match?(@placeholder, value)
  def template?(_), do: false

  @doc "Reads a path (`a.b.0.c`) from `scope`; nil when any part is missing."
  @spec get(map(), String.t() | [String.t()]) :: term()
  def get(scope, path) when is_binary(path), do: get(scope, split_path(path))

  def get(scope, parts) when is_list(parts) do
    Enum.reduce_while(parts, scope, fn part, acc ->
      case step(acc, part) do
        {:ok, v} -> {:cont, v}
        :error -> {:halt, nil}
      end
    end)
  end

  @doc "The scope templates of a step see: the item, plus `run`."
  def scope(item, run_info \\ %{}) do
    item = if is_map(item), do: item, else: %{"value" => item}
    Map.merge(item, %{"item" => item, "run" => run_info})
  end

  defp render_string(string, scope) do
    case Regex.run(@placeholder, string, return: :index) do
      [{0, len}, _] when len == byte_size(string) ->
        [_, expr] = Regex.run(@placeholder, string)
        eval(expr, scope)

      nil ->
        string

      _ ->
        render_placeholders(string, scope)
    end
  end

  defp render_placeholders(string, scope) do
    @placeholder
    |> Regex.scan(string)
    |> length()
    |> Kernel.>(@max_placeholders)
    |> if do
      string
    else
      @placeholder
      |> Regex.replace(string, fn _, expr -> expr |> eval(scope) |> to_text() end)
      |> String.slice(0, @max_output)
    end
  end

  defp eval(expr, scope) do
    [path | filters] = expr |> split_pipes() |> Enum.map(&String.trim/1)
    value = get(scope, strip_item(path))
    Enum.reduce(filters, value, fn f, v -> filter(f, v, scope) end)
  end

  # The parts between `|`, a `|` inside a quoted argument left alone
  # (`join: " | "`). A quote that is never closed quotes nothing.
  defp split_pipes(expr), do: split_pipes(expr, nil, "", [])

  defp split_pipes("", _quote, part, acc), do: Enum.reverse([part | acc])

  defp split_pipes("|" <> rest, nil, part, acc), do: split_pipes(rest, nil, "", [part | acc])

  defp split_pipes(<<q, rest::binary>>, nil, part, acc) when q in [?", ?'] do
    open = if String.contains?(rest, <<q>>), do: q
    split_pipes(rest, open, <<part::binary, q>>, acc)
  end

  defp split_pipes(<<q, rest::binary>>, q, part, acc),
    do: split_pipes(rest, nil, <<part::binary, q>>, acc)

  defp split_pipes(<<c, rest::binary>>, quote, part, acc),
    do: split_pipes(rest, quote, <<part::binary, c>>, acc)

  # `or: path` reads another path of the item when the value is empty
  # (`{{ poster_file_uuid | or: file_uuid }}`); the other filters need no scope.
  defp filter("or:" <> path, v, scope) do
    if v in [nil, "", []], do: get(scope, strip_item(String.trim(path))), else: v
  end

  defp filter(f, v, _scope), do: filter(f, v)

  defp strip_item("item." <> rest), do: rest
  defp strip_item("item"), do: "item"
  defp strip_item(path), do: path

  defp split_path(path) do
    path
    |> String.split(".", trim: true)
    |> Enum.take(@max_parts)
  end

  defp step(%{} = map, part) when not is_struct(map) do
    case Map.fetch(map, part) do
      {:ok, v} -> {:ok, v}
      :error -> atom_fetch(map, part)
    end
  end

  defp step(list, part) when is_list(list) do
    case Integer.parse(part) do
      {i, ""} when i >= 0 -> fetch_index(list, i)
      {i, ""} -> fetch_index(list, length(list) + i)
      _ -> :error
    end
  end

  defp step(_other, _part), do: :error

  defp fetch_index(list, i) do
    case Enum.fetch(list, i) do
      {:ok, v} -> {:ok, v}
      :error -> :error
    end
  end

  defp atom_fetch(map, part) do
    Enum.find_value(map, :error, fn
      {k, v} when is_atom(k) -> if Atom.to_string(k) == part, do: {:ok, v}
      _ -> nil
    end)
  end

  defp filter("json", v), do: JSON.encode!(v)
  defp filter("upcase", v), do: v |> to_text() |> String.upcase()
  defp filter("downcase", v), do: v |> to_text() |> String.downcase()
  defp filter("trim", v), do: v |> to_text() |> String.trim()
  defp filter("length", v) when is_list(v), do: length(v)
  defp filter("length", v) when is_map(v), do: map_size(v)
  defp filter("length", v), do: v |> to_text() |> String.length()
  defp filter("first", [h | _]), do: h
  defp filter("first", _), do: nil
  defp filter("last", [_ | _] = l), do: List.last(l)
  defp filter("last", _), do: nil

  defp filter("default:" <> arg, v) do
    if v in [nil, "", []], do: literal(arg), else: v
  end

  defp filter("join:" <> arg, v) when is_list(v), do: Enum.map_join(v, literal(arg), &to_text/1)
  defp filter("join:" <> _arg, v), do: v

  defp filter("truncate:" <> arg, v) do
    case Integer.parse(String.trim(arg)) do
      {n, ""} when n > 0 -> v |> to_text() |> String.slice(0, n)
      _ -> v
    end
  end

  defp filter(_unknown, v), do: v

  defp literal(arg) do
    arg = String.trim(arg)

    case Regex.run(~r/^"(.*)"$|^'(.*)'$/s, arg) do
      [_, dq] -> dq
      [_, "", sq] -> sq
      _ -> arg
    end
  end

  @doc "A value as text: nil is empty, maps and lists are JSON."
  def to_text(nil), do: ""
  def to_text(v) when is_binary(v), do: v
  def to_text(v) when is_map(v) or is_list(v), do: JSON.encode!(v)
  def to_text(v) when is_float(v), do: :erlang.float_to_binary(v, [:compact, decimals: 10])
  def to_text(v), do: to_string(v)
end
