defmodule PhoenixKitAutomation.GettextScanTest do
  @moduledoc """
  Source scans that keep the module's text in its own catalogue: no HEEx text
  node, no literal attribute a person reads, and no literal flash, page title
  or form error outside `gettext`. Pure source reads: no database needed.
  """
  use ExUnit.Case, async: true

  @lib Path.expand("../lib", __DIR__)

  # Symbols and examples that are the same in every language, as they appear
  # in a text node. Add one only with a reason.
  @text_allow []

  # A literal in an attribute a person reads (`title="Close"`, not
  # `title={gettext("Close")}`).
  @literal_attr ~r/\b(?:title|aria-label|placeholder|alt|data-tip|label|prompt|description|empty|data-confirm|phx-disable-with)="[^"{]*[[:alpha:]]{2,}[^"{]*"/
  # `name = {{ value }}` is the shape of a line, not a sentence.
  @attr_allow [~S|placeholder="name = {{ value }}"|]

  # Assigns and keys whose literal value ends up on a page.
  @text_keys [:page_title, :test_error, :edit_error]

  defp ex_files, do: Path.wildcard(Path.join(@lib, "**/*.ex"))
  defp web_files, do: Path.wildcard(Path.join(@lib, "**/web/**/*.ex"))

  test "every file calling gettext names the module's backend" do
    offenders =
      for file <- ex_files(),
          source = File.read!(file),
          source =~ ~r/\b(?:gettext|ngettext|pgettext|gettext_noop)\(/,
          not (source =~ "backend: PhoenixKitAutomation.Gettext"),
          do: Path.relative_to(file, @lib)

    assert offenders == []
  end

  test "a LiveView names the module's backend after the macro that binds core's" do
    offenders =
      for file <- web_files(),
          source = File.read!(file),
          source =~ "use PhoenixKitWeb, :live_view",
          {macro_at, _} = :binary.match(source, "use PhoenixKitWeb, :live_view"),
          own = :binary.match(source, "use Gettext, backend: PhoenixKitAutomation.Gettext"),
          own == :nomatch or elem(own, 0) < macro_at,
          do: Path.relative_to(file, @lib)

    assert offenders == []
  end

  test "templates carry no text outside gettext" do
    offenders =
      for file <- web_files(),
          {line, text} <- text_nodes(File.read!(file)),
          text not in @text_allow,
          do: "#{Path.relative_to(file, @lib)}:#{line}: #{inspect(text)}"

    assert offenders == []
  end

  test "templates carry no literal attribute a person reads" do
    offenders =
      for file <- web_files(),
          {line, attr} <- literal_attrs(File.read!(file)),
          attr not in @attr_allow,
          do: "#{Path.relative_to(file, @lib)}:#{line}: #{attr}"

    assert offenders == []
  end

  test "no flash, page title or form error is a literal" do
    offenders =
      for file <- ex_files(),
          {line, what} <- literal_messages(File.read!(file)),
          do: "#{Path.relative_to(file, @lib)}:#{line}: #{what}"

    assert offenders == []
  end

  # The scanner's own check: a scanner that finds nothing passes every file.
  test "the scanners find what they look for" do
    heex = fn inner -> "~H\"\"\"\n" <> inner <> "\n\"\"\"" end

    assert [{_, "Hello there"}] = text_nodes(heex.("<p>Hello there</p>"))
    assert [] = text_nodes(heex.(~S|<p>{gettext("Hello there")}</p>|))
    assert [] = text_nodes(heex.(~S|<p class="a b">{@x} <%!-- a comment --%></p>|))
    assert [{_, ~S|title="Close"|}] = literal_attrs(heex.(~S|<a title="Close"></a>|))
    assert [] = literal_attrs(heex.(~S|<a title={gettext("Close")}></a>|))
    assert [_] = literal_messages(~S|put_flash(socket, :error, "Nope")|)
    assert [_] = literal_messages(~S/socket |> put_flash(:info, "Hi #{name}")/)
    assert [_] = literal_messages(~S|assign(socket, test_error: "Bad " <> reason)|)
    assert [] = literal_messages(~S|put_flash(socket, :error, gettext("Nope"))|)
  end

  test "the scanner reads the real templates" do
    assert Enum.sum(for file <- web_files(), do: length(templates(File.read!(file)))) > 10
  end

  # ── messages ─────────────────────────────────────────────────────────

  defp literal_messages(source) do
    {_, found} =
      source
      |> Code.string_to_quoted!()
      |> Macro.prewalk([], fn
        {:put_flash, meta, args} = node, acc when is_list(args) and length(args) >= 2 ->
          message = List.last(args)
          {node, if(literal?(message), do: [{meta[:line], "put_flash"} | acc], else: acc)}

        {:assign, meta, args} = node, acc when is_list(args) ->
          pairs = args |> List.last() |> List.wrap()

          keys =
            for {key, value} <- pairs, key in @text_keys, literal?(value), do: {meta[:line], key}

          {node, keys ++ acc}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(found)
  end

  defp literal?(value) when is_binary(value), do: value =~ ~r/[[:alpha:]]{2,}/
  defp literal?({:<<>>, _, parts}), do: Enum.any?(parts, &literal?/1)
  defp literal?({:<>, _, [left, right]}), do: literal?(left) or literal?(right)
  defp literal?(_), do: false

  # ── templates ────────────────────────────────────────────────────────

  # The bodies of every `~H"""` heredoc, with the line of the body's first line.
  defp templates(source) do
    ~r/~H"""\n(.*?)\n\s*"""/s
    |> Regex.scan(source, return: :index)
    |> Enum.map(fn [_, {start, len}] ->
      line = source |> binary_part(0, start) |> String.split("\n") |> length()
      {line, binary_part(source, start, len)}
    end)
  end

  defp text_nodes(source) do
    for {first_line, body} <- templates(source),
        {text, offset} <- body |> strip() |> text_runs(),
        text =~ ~r/[[:alpha:]]{2,}/,
        do: {first_line + offset, text}
  end

  defp literal_attrs(source) do
    for {first_line, body} <- templates(source),
        {text, idx} <- body |> String.replace(~r/<%!--.*?--%>/s, &blank/1) |> lines(),
        [attr | _] <- Regex.scan(@literal_attr, text),
        do: {first_line + idx, attr}
  end

  defp lines(text), do: text |> String.split("\n") |> Enum.with_index()

  # Blanks everything that is not template text (newlines kept, so line numbers
  # hold): comments, `<% %>` blocks, `{...}` expressions and tags.
  defp strip(body) do
    body
    |> String.replace(~r/<%!--.*?--%>/s, &blank/1)
    |> String.replace(~r/<%.*?%>/s, &blank/1)
    |> blank_braces(0, nil, [])
    |> String.replace(~r/<\/?[A-Za-z.:][^>]*>/s, &blank/1)
  end

  defp blank(match), do: String.replace(match, ~r/[^\n]/, " ")

  # `{...}` expressions: depth counted, braces inside a quoted string skipped.
  defp blank_braces(<<>>, _depth, _quote, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp blank_braces(<<?{, rest::binary>>, 0, nil, acc),
    do: blank_braces(rest, 1, nil, [" " | acc])

  defp blank_braces(<<c, rest::binary>>, 0, nil, acc),
    do: blank_braces(rest, 0, nil, [<<c>> | acc])

  defp blank_braces(<<?\\, _, rest::binary>>, depth, quote, acc),
    do: blank_braces(rest, depth, quote, ["  " | acc])

  defp blank_braces(<<?", rest::binary>>, depth, nil, acc),
    do: blank_braces(rest, depth, ?", [" " | acc])

  defp blank_braces(<<?", rest::binary>>, depth, ?", acc),
    do: blank_braces(rest, depth, nil, [" " | acc])

  defp blank_braces(<<?{, rest::binary>>, depth, nil, acc),
    do: blank_braces(rest, depth + 1, nil, [" " | acc])

  defp blank_braces(<<?}, rest::binary>>, depth, nil, acc),
    do: blank_braces(rest, depth - 1, nil, [" " | acc])

  defp blank_braces(<<?\n, rest::binary>>, depth, quote, acc),
    do: blank_braces(rest, depth, quote, ["\n" | acc])

  defp blank_braces(<<_, rest::binary>>, depth, quote, acc),
    do: blank_braces(rest, depth, quote, [" " | acc])

  # Non-blank runs per line, as {trimmed text, zero-based line offset}.
  defp text_runs(stripped) do
    stripped
    |> String.split("\n")
    |> Enum.with_index()
    |> Enum.map(fn {text, idx} -> {String.trim(text), idx} end)
    |> Enum.reject(fn {text, _} -> text == "" end)
  end
end
