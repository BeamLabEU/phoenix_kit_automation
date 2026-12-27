defmodule PhoenixKitAutomation.Condition do
  @moduledoc """
  The rules of If, Filter and Switch: a list of `%{"path", "op", "value"}`
  combined with `"all"` or `"any"`.

  Comparisons are strict about types: `gt` / `gte` / `lt` / `lte` compare
  numbers only (a numeric string on either side is read as a number), and a
  missing value is never greater, smaller or equal to anything — so a
  missing score never passes `score >= 7` (in Erlang's term order `nil` is
  greater than every number). The value side may hold `{{ }}` placeholders.

  Operators: `eq`, `ne`, `gt`, `gte`, `lt`, `lte`, `contains`,
  `not_contains`, `starts_with`, `ends_with`, `in` (value: comma-separated
  or a list), `exists`, `not_exists`, `empty`, `not_empty`, `true`, `false`,
  `matches` (a regular expression up to 200 characters).
  """

  alias PhoenixKitAutomation.Template

  @ops ~w(eq ne gt gte lt lte contains not_contains starts_with ends_with in exists not_exists empty not_empty true false matches)

  def ops, do: @ops

  @doc "Whether the rules hold for `scope`. No rules: true."
  @spec match?([map()], String.t(), map()) :: boolean()
  def match?(rules, mode \\ "all", scope)
  def match?([], _mode, _scope), do: true
  def match?(nil, _mode, _scope), do: true

  def match?(rules, mode, scope) when is_list(rules) do
    # A rule with no field is not a rule (the editor's "+ Rule" row before
    # it is filled in): read as a path, an empty one would be the whole
    # item, and one such row would send every item out of the wrong port.
    rules = Enum.reject(rules, &blank_rule?/1)
    results = Enum.map(rules, &rule(&1, scope))
    if mode == "any", do: Enum.any?(results), else: Enum.all?(results)
  end

  # Rules of any other shape (stored by code, not the editor) hold nothing.
  def match?(_rules, _mode, _scope), do: false

  defp blank_rule?(%{} = r) do
    case r["path"] || r[:path] do
      p when is_binary(p) -> String.trim(p) == ""
      _ -> true
    end
  end

  defp blank_rule?(_), do: false

  defp rule(%{} = r, scope) do
    path = r["path"] || r[:path] || ""
    op = to_string(r["op"] || r[:op] || "eq")
    left = field(path, scope)
    right = Template.render(r["value"] || r[:value], scope)
    test(op, left, right)
  end

  defp rule(_, _), do: false

  # The field is a path; one written as a placeholder (`{{ score }}`, as every
  # other setting takes it) means the same.
  defp field(path, scope) do
    if Template.template?(path),
      do: Template.render(path, scope),
      else: Template.get(scope, String.replace_prefix(path, "item.", ""))
  end

  @doc false
  def test("exists", l, _), do: l != nil
  def test("not_exists", l, _), do: l == nil
  def test("empty", l, _), do: l in [nil, "", [], %{}]
  def test("not_empty", l, _), do: l not in [nil, "", [], %{}]
  def test("true", l, _), do: l in [true, "true"]
  def test("false", l, _), do: l in [false, "false"]
  def test(_op, nil, _), do: false
  def test("eq", l, r), do: equal?(l, r)
  def test("ne", l, r), do: not equal?(l, r)

  def test(op, l, r) when op in ~w(gt gte lt lte) do
    case {number(l), number(r)} do
      {a, b} when is_number(a) and is_number(b) -> compare(op, a, b)
      _ -> false
    end
  end

  def test("contains", l, r) when is_list(l), do: Enum.any?(l, &equal?(&1, r))
  def test("contains", l, r) when is_binary(l), do: String.contains?(l, Template.to_text(r))
  def test("contains", _l, _r), do: false
  def test("not_contains", l, r), do: not test("contains", l, r)
  def test("starts_with", l, r) when is_binary(l), do: String.starts_with?(l, Template.to_text(r))
  def test("ends_with", l, r) when is_binary(l), do: String.ends_with?(l, Template.to_text(r))
  def test("in", l, r) when is_list(r), do: Enum.any?(r, &equal?(l, &1))

  def test("in", l, r) when is_binary(r),
    do: r |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.any?(&equal?(l, &1))

  def test("matches", l, r) when is_binary(l) and is_binary(r) and byte_size(r) <= 200 do
    case Regex.compile(r) do
      {:ok, re} -> Regex.match?(re, l)
      _ -> false
    end
  end

  def test(_op, _l, _r), do: false

  defp compare("gt", a, b), do: a > b
  defp compare("gte", a, b), do: a >= b
  defp compare("lt", a, b), do: a < b
  defp compare("lte", a, b), do: a <= b

  defp equal?(a, b) when is_number(a) or is_number(b) do
    case {number(a), number(b)} do
      {x, y} when is_number(x) and is_number(y) -> x == y
      _ -> false
    end
  end

  defp equal?(a, b) when is_boolean(a) and is_binary(b), do: to_string(a) == b
  defp equal?(a, b) when is_binary(a) and is_boolean(b), do: a == to_string(b)
  defp equal?(a, b), do: a == b

  defp number(n) when is_number(n), do: n

  defp number(s) when is_binary(s) do
    case Float.parse(String.trim(s)) do
      {f, ""} -> f
      _ -> nil
    end
  end

  defp number(_), do: nil
end
