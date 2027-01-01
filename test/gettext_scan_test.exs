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

  # Keys whose value is shown to a person (keyword and map pairs, assigns).
  @text_keys ~w(label sublabel description name title page_title placeholder prompt message
                text category hint tooltip subtitle empty_text help details test_error edit_error
                create_error question)a

  # Template attributes whose value is shown to a person.
  @attr_names ~w(label sublabel title page_title aria-label placeholder prompt alt data-tip
                 phx-disable-with data-confirm tooltip description text options tabs empty)
  @attr_suffixes ["_label"]

  @gettext_calls ~w(gettext dgettext pgettext dpgettext ngettext dngettext npgettext
                    gettext_noop dgettext_noop pgettext_noop)a

  # Literals that are not words for a reader, by file, each with its reason.
  @category_keys ["Triggers", "Logic", "Data"]
  @allow %{
    # The module's name as core asks for it; core translates it with the
    # backend `permission_metadata/0` names, and the msgid is marked there.
    "phoenix_kit_automation.ex" => ["Automation"],
    # Stored in English; `Web.StoredWords` translates it when shown.
    "phoenix_kit_automation/engine.ex" => ["Re-run from "],
    # SQL.
    "phoenix_kit_automation/migrations.ex" => ["uuid PRIMARY KEY NOT NULL DEFAULT "],
    # A category is a key (colour, grouping); `NodeWords.category/1` is its label.
    "phoenix_kit_automation/node.ex" => ["Other"],
    # Category keys, and run titles and errors stored in English.
    "phoenix_kit_automation/nodes/builtin.ex" =>
      @category_keys ++
        ["Scheduled ", "Stopped", "the answer says it is ", " but can't be read as that"],
    # The colour of each category, by key.
    "phoenix_kit_automation/web/display.ex" => @category_keys ++ ["AI", "Instagram"],
    # CSS classes, not words.
    "phoenix_kit_automation/web/workflows_live.ex" => [
      "flex items-center gap-2 px-3 py-2 rounded-lg text-sm w-full text-left hover:bg-base-200 transition-colors cursor-pointer"
    ],
    # A run title stored in English, and two lines of the server log.
    "phoenix_kit_automation/web/editor_live.ex" => [
      "Test run",
      "the test fetch of workflow ",
      " (node type "
    ]
  }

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
          do: "#{Path.relative_to(file, @lib)}:#{line}: #{attr}"

    assert offenders == []
  end

  test "no text a person reads sits outside gettext" do
    offenders =
      for file <- ex_files(),
          returns = if(file in web_files(), do: :phrase, else: :capital),
          hit <- scan(File.read!(file), returns),
          hit not in Map.get(@allow, Path.relative_to(file, @lib), []),
          do: "#{Path.relative_to(file, @lib)}: #{inspect(hit)}"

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
  end

  test "the scan of literals fires on the shapes a text takes" do
    heex = fn inner -> "~H\"\"\"\n" <> inner <> "\n\"\"\"" end

    for source <- [
          heex.(~S|<p>{"Hello there"}</p>|),
          heex.(~S|<p>{if @x, do: "Open now", else: gettext("Closed")}</p>|),
          heex.(~S|<.thing label={"Hello there"} />|),
          heex.(~S|<.select options={[{"Open now", "open"}]} />|),
          heex.(~S|<.tabs tabs={[%{id: "a", label: "Archived"}]} />|),
          ~S|def f(s), do: put_flash(s, :error, "Could not save")|,
          ~S|def f(s), do: assign(s, test_error: "Bad " <> reason)|,
          ~S|def f, do: {:error, "Could not save"}|,
          ~S|def f, do: %{name: "Detailed"}|,
          ~S|defp word("a"), do: "Hello there"|
        ] do
      assert [_] = scan(source), source
    end

    assert [] =
             scan(heex.(~S|<p class="a b">{if @x, do: gettext("Open"), else: "text-error"}</p>|))

    assert [] = scan(~S|def f(s), do: put_flash(s, :error, gettext("Could not save"))|)

    # A function of a page may answer a phrase with no capital, or a long one.
    for source <- [
          ~S|defp word(n), do: "waiting for a person"|,
          ~S|defp word(n), do: "The workflow has runs, so it stays in the archive for now."|
        ] do
      assert [_] = scan(source, :phrase), source
    end
  end

  # Taken out of one real page, a wrapper is missed by nothing else.
  test "an unwrapped literal injected into a real template is found" do
    source = File.read!(Path.join(@lib, "phoenix_kit_automation/web/records_live.ex"))
    broken = String.replace(source, ~S|{gettext("Updated")}|, ~S|{"Updated"}|)

    assert broken != source
    assert scan(broken) -- scan(source) == ["Updated"]
  end

  test "the scanner reads the real templates" do
    assert Enum.sum(for file <- web_files(), do: length(templates(File.read!(file)))) > 10
  end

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

  # ── literals in code and in expressions ──────────────────────────────

  # Returns the offending literals of one source, as strings.
  # `returns` is what counts as text when a function's body is a string: on a
  # page (`:phrase`) a lowercase phrase or a long sentence too.
  defp scan(source, returns \\ :capital) do
    ast = Code.string_to_quoted!(source, columns: false)
    {_, acc} = Macro.prewalk(ast, [], &visit(&1, &2, returns))

    acc
    |> Enum.reverse()
    |> Enum.uniq()
  end

  # def module_name, do: "Automation"
  defp visit({def, _, [_head, [do: body]]} = node, acc, returns) when def in [:def, :defp],
    do: add(node, acc, results(body, returns))

  defp visit(node, acc, _returns), do: visit(node, acc)

  defp add(node, acc, texts), do: {node, Enum.reverse(texts) ++ acc}

  # Template: scan its body; code: keys, flashes, returns and assignments.
  defp visit({:sigil_H, _, [{:<<>>, _, [body]}, _]} = node, acc) when is_binary(body),
    do: add(node, acc, template_hits(body))

  # label: "x", [name: "x"], %{sublabel: "x"} (a lowercase single word counts here)
  defp visit({key, value} = node, acc) when key in @text_keys,
    do: add(node, acc, results(value, :strict))

  defp visit({:error, value} = node, acc), do: add(node, acc, results(value))

  # {"Label", value}
  defp visit({text, _} = node, acc) when is_binary(text), do: add(node, acc, results(text))

  defp visit({:put_flash, _, [_, _, msg]} = node, acc), do: add(node, acc, results(msg))

  defp visit({:|>, _, [_, {:put_flash, _, [_, msg]}]} = node, acc),
    do: add(node, acc, results(msg))

  defp visit({:add_error, _, args} = node, acc) when is_list(args),
    do: add(node, acc, Enum.flat_map(args, &results/1))

  # assign(socket, :page_title, "x") and socket |> assign(:page_title, "x")
  defp visit({:assign, _, [_, key, value]} = node, acc) when key in @text_keys,
    do: add(node, acc, results(value, :strict))

  defp visit({:assign, _, [key, value]} = node, acc) when key in @text_keys,
    do: add(node, acc, results(value, :strict))

  # reason = "Could not save", then put_flash(socket, :error, reason)
  defp visit({:=, _, [{var, _, ctx}, value]} = node, acc) when is_atom(var) and is_atom(ctx),
    do: add(node, acc, results(value))

  defp visit(node, acc), do: {node, acc}

  # Literals in RESULT position of an expression: the value itself, the
  # branches of if/unless/case/cond, `<>` and `||` operands, interpolated
  # strings and the label of a `{"Label", value}` pair. Anything under another
  # call (gettext included) is not text of ours.
  #
  # `mode` says what counts as text: `:phrase` (words around a space, or a
  # capitalised word), `:strict` (also a lowercase single word, for a value
  # under a key that names text) or `:capital` (a capitalised word only, for a
  # function's return value, where a lowercase one is an identifier or class).
  defp results(ast, mode \\ :phrase)

  defp results(text, mode) when is_binary(text), do: if(wordy?(text, mode), do: [text], else: [])

  defp results({:<<>>, _, parts}, mode),
    do: Enum.flat_map(parts, fn part -> if is_binary(part), do: results(part, mode), else: [] end)

  defp results({op, _, [a, b]}, mode) when op in [:<>, :||],
    do: results(a, mode) ++ results(b, mode)

  defp results({op, _, [_cond, branches]}, mode) when op in [:if, :unless] and is_list(branches),
    do: Enum.flat_map(branches, fn {_k, v} -> results(v, mode) end)

  defp results({:case, _, [_subject, [do: clauses]]}, mode),
    do: Enum.flat_map(clauses, fn {:->, _, [_, body]} -> results(body, mode) end)

  defp results({:cond, _, [[do: clauses]]}, mode),
    do: Enum.flat_map(clauses, fn {:->, _, [_, body]} -> results(body, mode) end)

  defp results({:__block__, _, exprs}, mode) when exprs != [], do: results(List.last(exprs), mode)
  defp results({call, _, _}, _mode) when call in @gettext_calls, do: []
  defp results(list, mode) when is_list(list), do: Enum.flat_map(list, &results(&1, mode))

  defp results({label, value}, mode) when is_binary(label),
    do: results(label, :phrase) ++ results(value, mode)

  defp results({key, value}, mode) when is_atom(key), do: results(value, mode)
  defp results({:%{}, _, pairs}, mode), do: Enum.flat_map(pairs, &results(&1, mode))
  defp results(_other, _mode), do: []

  # Text a person reads: a phrase (words around a space) or a capitalised word.
  # An identifier (`text-white`, a table or constraint name, a format token) is
  # lower case with no space, so it never matches.
  defp wordy?(text, :phrase),
    do: text =~ ~r/[[:alpha:]]{2,}[[:space:]]+[[:alpha:]]/u or capitalised?(text)

  defp wordy?(text, :strict), do: wordy?(text, :phrase) or text =~ ~r/\A\p{L}{2,}\z/u
  # A short capitalised phrase (up to four words, one sentence): "Records",
  # "Open now". Not `CamelCaseName` or an upper-case SQL keyword.
  defp wordy?(text, :capital), do: text =~ ~r/\A\p{Lu}\p{Ll}+(?: \p{L}+){0,3}[.!?…]?\z/u

  defp capitalised?(text), do: text =~ ~r/\A\p{Lu}\p{L}+/u

  # ── template expressions and attributes ──

  defp template_hits(body) do
    body =
      body
      |> String.replace(~r/<%!--.*?--%>/s, " ")
      |> String.replace(~r/<style\b.*?<\/style>/s, " ")

    plain_attr_hits(body) ++ expression_hits(body) ++ eex_hits(body)
  end

  # label="Some words": a static value of a text-bearing attribute.
  defp plain_attr_hits(body) do
    for [_, name, value] <- Regex.scan(~r/(?<![\w.:-])([\w:-]+)="([^"{]*)"/, body),
        text_attr?(name),
        wordy?(value, :phrase),
        do: value
  end

  # {…} expressions: in the body they are text; as an attribute value they
  # are text only for a text-bearing attribute.
  defp expression_hits(body) do
    for {expr, attr} <- brace_expressions(body),
        attr == nil or text_attr?(attr),
        {:ok, ast} <- [Code.string_to_quoted(expr)],
        text <- results(ast),
        do: text
  end

  # <%= expr %> (a block opener like `<%= if x do %>` does not parse: skipped,
  # its branches are template text the node scan sees).
  defp eex_hits(body) do
    for [_, expr] <- Regex.scan(~r/<%=(.*?)%>/s, body),
        {:ok, ast} <- [Code.string_to_quoted(expr)],
        text <- results(ast),
        do: text
  end

  defp text_attr?(name),
    do: name in @attr_names or Enum.any?(@attr_suffixes, &String.ends_with?(name, &1))

  # `{...}` expressions with their attribute name when written `name={...}`,
  # nesting and braces inside quotes respected.
  defp brace_expressions(body), do: brace_expressions(body, [])

  defp brace_expressions(body, acc) do
    case :binary.match(body, "{") do
      :nomatch ->
        Enum.reverse(acc)

      {at, 1} ->
        before = binary_part(body, 0, at)
        rest = binary_part(body, at + 1, byte_size(body) - at - 1)
        {expr, after_expr} = take_expression(rest, 1, nil, [])

        attr =
          case Regex.run(~r/([\w:-]+)=\z/, before) do
            [_, name] -> name
            _ -> nil
          end

        brace_expressions(after_expr, [{expr, attr} | acc])
    end
  end

  defp take_expression(<<>>, _depth, _quote, acc),
    do: {IO.iodata_to_binary(Enum.reverse(acc)), ""}

  defp take_expression(<<?\\, c, rest::binary>>, depth, quote, acc),
    do: take_expression(rest, depth, quote, [<<?\\, c>> | acc])

  defp take_expression(<<?", rest::binary>>, depth, nil, acc),
    do: take_expression(rest, depth, ?", [~S|"| | acc])

  defp take_expression(<<?", rest::binary>>, depth, ?", acc),
    do: take_expression(rest, depth, nil, [~S|"| | acc])

  defp take_expression(<<?{, rest::binary>>, depth, nil, acc),
    do: take_expression(rest, depth + 1, nil, ["{" | acc])

  defp take_expression(<<?}, rest::binary>>, 1, nil, acc),
    do: {IO.iodata_to_binary(Enum.reverse(acc)), rest}

  defp take_expression(<<?}, rest::binary>>, depth, nil, acc),
    do: take_expression(rest, depth - 1, nil, ["}" | acc])

  defp take_expression(<<c, rest::binary>>, depth, quote, acc),
    do: take_expression(rest, depth, quote, [<<c>> | acc])
end
