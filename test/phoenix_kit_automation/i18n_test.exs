defmodule PhoenixKitAutomation.I18nTest do
  use PhoenixKitAutomation.LiveCase, async: false

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Cron, Engine, Graph, NodeWords, Registry, Templates, Workflows}
  alias PhoenixKitAutomation.Web.{Helpers, StoredWords}

  # Another module's node whose words are also in this module's catalogue, with
  # a required setting folded under "Advanced".
  defmodule Foreign do
    def automation_nodes do
      field = %{key: "note", label: "Message", type: :string, required: true, advanced: true}
      [%{key: "foreign.filter", name: "Filter", settings: [field], run: {__MODULE__, :run}}]
    end

    def run(input, _settings, _ctx), do: {:ok, input}
  end

  setup do
    before = Application.get_env(:phoenix_kit_automation, :node_providers, [])
    Application.put_env(:phoenix_kit_automation, :node_providers, before ++ [Foreign])
    on_exit(fn -> Application.put_env(:phoenix_kit_automation, :node_providers, before) end)
  end

  defp path(rest), do: Routes.path("/admin/automation" <> rest)

  defp in_ru(fun), do: Gettext.with_locale("ru", fun)

  defp line_graph do
    graph(
      [{"start", "automation.manual", %{}}, {"d1", "test.double", %{}}],
      [{"start", "out", "d1"}]
    )
  end

  # Opens a page as a visitor reading `locale`.
  defp page(conn, locale, rest) do
    {:ok, view, html} = live(in_locale(conn, locale), path(rest))
    {view, html}
  end

  defp assert_words(html, shown, gone) do
    for text <- shown, do: assert(html =~ text, "expected #{inspect(text)}")
    for text <- gone, do: refute(html =~ text, "did not expect #{inspect(text)}")
  end

  describe "the pages" do
    test "the empty workflows list, in Russian and in Ukrainian", %{conn: conn} do
      {_, ru} = page(conn, "ru", "")

      assert_words(ru, ["Рабочих процессов пока нет", "Новый рабочий процесс"], [
        "No workflows yet",
        "New workflow"
      ])

      {_, uk} = page(conn, "uk", "")

      assert_words(uk, ["Робочих процесів поки немає", "Новий робочий процес"], [
        "No workflows yet",
        "New workflow"
      ])
    end

    test "live threads, runs and records", %{conn: conn} do
      {_, live_ru} = page(conn, "ru", "/live")
      assert_words(live_ru, ["Сейчас ничего не выполняется"], ["Nothing is running right now"])

      {_, runs_uk} = page(conn, "uk", "/runs")

      assert_words(runs_uk, ["Усі робочі процеси", "Немає відповідних запусків."], [
        "No runs match.",
        "All workflows"
      ])

      {_, records_ru} = page(conn, "ru", "/records")
      assert_words(records_ru, ["Записей пока нет"], ["No records yet"])
    end

    test "a workflow's card, its editor and a run of it", %{conn: conn} do
      wf = workflow(line_graph())
      {:ok, run} = Workflows.run_now(wf, %{"n" => 2}, title: "Test run")
      drain()

      {_, list} = page(conn, "ru", "")
      assert_words(list, ["Изменить", "Запуски", "Архивировать"], [">Edit<"])

      {_, editor} = page(conn, "uk", "/workflows/" <> wf.uuid)

      assert_words(editor, ["Вимкнути", "Знайти вузол", "Запуск вручну", "Налаштування"], [
        "Find a node",
        "Start by hand",
        "Switch off"
      ])

      {_, runs} = page(conn, "ru", "/runs")
      assert_words(runs, ["Тестовый запуск", "Готово"], ["Test run"])

      {_, shown} = page(conn, "ru", "/runs/" <> run.uuid)

      assert_words(shown, ["Тестовый запуск", "Инспектор", "Запустить снова"], [
        "Run again",
        "Inspector"
      ])
    end

    test "the problems a draft has are said in the viewer's language", %{conn: conn} do
      {:ok, wf} = Workflows.create(%{name: "Draft"})
      {:ok, wf} = Workflows.save_graph(wf, graph([{"d1", "test.double", %{}}], []))

      {view, _} = page(conn, "ru", "/workflows/" <> wf.uuid)
      html = render_click(view, "panel", %{"panel" => "problems"})

      assert_words(html, ["Рабочему процессу нужен триггер"], ["The workflow needs a trigger"])
    end
  end

  describe "nodes are cached once and read in each viewer's language" do
    test "a node of this module changes with the locale, another module's does not" do
      cached = Registry.all()

      russian = in_ru(fn -> NodeWords.registry(Registry.all()) end)
      assert russian["automation.manual"].name == "Запуск вручную"
      assert russian["automation.if"].settings |> hd() |> Map.get(:label) == "Правила"
      # Another module's words stay, though the catalogue knows them.
      for word <- ["Filter", "Message"] do
        assert in_ru(fn -> Gettext.gettext(PhoenixKitAutomation.Gettext, word) end) != word
      end

      assert russian["foreign.filter"].name == "Filter"
      assert hd(russian["foreign.filter"].settings).label == "Message"

      # The cache itself is untouched, so the next viewer reads their own.
      assert Registry.all() == cached
      assert Registry.all()["automation.manual"].name == "Start by hand"

      uk = Gettext.with_locale("uk", fn -> NodeWords.registry(Registry.all()) end)
      assert uk["automation.manual"].name == "Запуск вручну"
    end

    test "the palette follows the viewer, one after another", %{conn: conn} do
      wf = workflow(line_graph())

      {_, ru} = page(conn, "ru", "/workflows/" <> wf.uuid)
      assert_words(ru, ["Запуск вручную", "Double", "Логика"], ["Start by hand"])

      {_, en} = page(conn, "en", "/workflows/" <> wf.uuid)
      assert_words(en, ["Start by hand", "Double", "Logic"], ["Запуск вручную"])
    end

    test "a node added in Russian is named in Russian and keeps the English defaults", %{
      conn: conn
    } do
      {:ok, wf} = Workflows.create(%{name: "Added"})
      {view, _} = page(conn, "ru", "/workflows/" <> wf.uuid)

      for {type, name, key, english, russian} <- [
            {"automation.approval", "Спросить человека", "question", "Approve this item?",
             "Подтвердить этот элемент?"},
            {"automation.fail", "Завершить с ошибкой", "message", "Stopped", "Остановлено"}
          ] do
        html = render_click(view, "palette_add", %{"type" => type})

        node = Enum.find(Graph.nodes(Workflows.get(wf.uuid).graph), &(&1["type"] == type))
        assert node["name"] == name
        assert node["settings"][key] == english

        assert view |> element("#node-form-" <> node["id"]) |> render() =~ russian
        refute html =~ english
      end
    end

    test "a template is written in the language of who creates from it" do
      for key <- ["instagram_judging", "indexing"] do
        english = Templates.graph(key, %{})
        russian = in_ru(fn -> Templates.graph(key, %{}) end)

        assert Enum.map(Graph.nodes(russian), & &1["name"]) !=
                 Enum.map(Graph.nodes(english), & &1["name"])

        # Names and the question are words; keys, collections, placeholders,
        # ports and the AI instructions are the same graph.
        assert without_words(russian) == without_words(english)
      end

      assert in_ru(fn -> Templates.get("indexing").name end) == "Конвейер индексации"

      question = fn graph -> Graph.node(graph, "ask")["settings"]["question"] end
      russian = in_ru(fn -> question.(Templates.graph("instagram_judging", %{})) end)
      assert russian =~ "отправить в THE BANK?"
      assert russian =~ "{{ judgement.total }}/{{ judgement.max }}"
    end

    defp without_words(graph) do
      Map.update!(graph, "nodes", fn nodes ->
        Enum.map(nodes, fn node ->
          node
          |> Map.delete("name")
          |> Map.update!("settings", &Map.delete(&1, "question"))
        end)
      end)
    end
  end

  describe "stored text" do
    # Every reason the engine writes as a sentence of its own.
    @reasons [
      :timeout,
      {:url_refused, :internal_address},
      {:url_refused, :unresolved_host},
      {:url_refused, :unsupported_scheme},
      {:url_refused, :invalid},
      {:stopped, nil},
      :lease_expired,
      :workflow_not_found,
      :duplicate,
      :no_trigger,
      :no_run,
      :no_record_key,
      :no_record_collection,
      :workflow_not_on,
      :too_deep,
      :version_not_found,
      :damaged_graph,
      :unknown_node_type,
      {:unknown_port, "nope"},
      {:not_a_list, "5"},
      {:exit, "boom"},
      {:throw, "boom"},
      {:http_status, 500},
      :too_many_redirects,
      :redirect_downgrade,
      {:http_error, "the answer says it is gzip but can't be read as that"},
      {:not_a_trigger, "x"},
      {:bad_return, 1}
    ]

    test "every sentence of the engine is translated when shown" do
      for reason <- @reasons, locale <- ~w(et ru uk) do
        %{"message" => message, "kind" => kind} = Engine.describe_error(reason)
        shown = Gettext.with_locale(locale, fn -> StoredWords.error(message, kind) end)
        assert shown != message, "#{locale}: #{message}"
      end

      assert in_ru(fn -> StoredWords.error(Engine.unexplained(), nil) end) != Engine.unexplained()

      # The two the engine writes without `describe_error/1`.
      for {message, kind} <- [
            {"The run spent more than its budget of $0.5", "budget"},
            {"The run passed its deadline", "deadline"}
          ],
          locale <- ~w(et ru uk) do
        assert Gettext.with_locale(locale, fn -> StoredWords.error(message, kind) end) != message
      end
    end

    test "a sentence that opens like the engine's but has another kind stays whole" do
      in_ru(fn ->
        for message <- ["Not a list: the model said no", "The call failed: quota"] do
          assert StoredWords.error(message, "error") == message
          assert StoredWords.error(message, nil) == message
        end

        assert StoredWords.error("Not a list: 5", "not_a_list") == "Не список: 5"
      end)
    end

    test "the notes the engine gives versions" do
      run = "0190b8a4-7c1e-7b52-9d0a-2b5f4c1d9e77"

      in_ru(fn ->
        assert StoredWords.version_note("test run") == "тестовый запуск"
        again = StoredWords.version_note("re-run from d1 of run " <> run)
        assert again =~ "d1" and again =~ run and not (again =~ "re-run")
        assert StoredWords.version_note("my note") == "my note"

        node = %{"type" => "automation.manual", "id" => "rerun", "name" => "Re-run from d1"}
        assert StoredWords.node_name(node) =~ "d1"
        assert StoredWords.node_name(node) != node["name"]
      end)
    end

    test "what a person or another module wrote is shown as stored" do
      in_ru(fn ->
        assert StoredWords.error("The node took too long", "stopped") == "The node took too long"
        assert StoredWords.error("quota exceeded", "error") == "quota exceeded"
        assert StoredWords.run_title("Scheduled maintenance") == "Scheduled maintenance"
        assert StoredWords.run_title("My picture") == "My picture"

        assert StoredWords.run_title("Scheduled 2027-01-01T03:00") ==
                 "По расписанию 2027-01-01T03:00"

        assert StoredWords.node_name(%{"id" => "n1", "name" => "Re-run from n1"}) ==
                 "Re-run from n1"
      end)
    end

    test "a failed run reads in the viewer's language and stays English in the table", %{
      conn: conn
    } do
      wf =
        workflow(
          graph(
            [
              {"start", "automation.manual", %{}},
              {"h", "automation.http", %{"url" => "http://127.0.0.1/x"}}
            ],
            [{"start", "out", "h"}]
          )
        )

      {:ok, run} = Workflows.run_now(wf, %{})
      drain()

      stored = Workflows.get_run(run.uuid).error["error"]["message"]
      assert stored =~ "this server's own network"

      {_, ru} = page(conn, "ru", "/runs/" <> run.uuid)
      assert_words(ru, ["ведёт в сеть самого сервера"], ["own network"])

      {_, en} = page(conn, "en", "/runs/" <> run.uuid)
      assert en =~ "own network"

      assert Workflows.get_run(run.uuid).error["error"]["message"] == stored
    end

    test "an author's own failure message is not translated", %{conn: conn} do
      wf =
        workflow(
          graph(
            [
              {"start", "automation.manual", %{}},
              {"f", "automation.fail", %{"message" => "Stop: my own words"}}
            ],
            [{"start", "out", "f"}]
          )
        )

      {:ok, run} = Workflows.run_now(wf, %{})
      drain()

      {_, html} = page(conn, "ru", "/runs/" <> run.uuid)
      assert html =~ "Stop: my own words"
    end
  end

  describe "pages" do
    test "outputs are named as the canvas draws them", %{conn: conn} do
      wf =
        workflow(
          graph(
            [{"start", "automation.manual", %{}}, {"c", "automation.if", %{}}],
            [{"start", "out", "c"}]
          )
        )

      {:ok, run} = Workflows.run_now(wf, %{})
      drain()

      {view, _} = page(conn, "ru", "/runs/" <> run.uuid)
      html = render_click(view, "select_node", %{"node" => "c"})
      assert html =~ "→ true"
    end

    test "a problem under Advanced opens it", %{conn: conn} do
      {:ok, wf} = Workflows.create(%{name: "Draft"})
      graph = graph([{"f", "foreign.filter", %{"note" => ""}}], [])
      {:ok, wf} = Workflows.save_graph(wf, graph)

      assert Graph.problem_fields(Graph.node(graph, "f"), Registry.all()["foreign.filter"]) ==
               ["note"]

      {view, _} = page(conn, "ru", "/workflows/" <> wf.uuid)
      render_click(view, "flow:select", %{"nodes" => ["f"], "edges" => []})
      assert has_element?(view, "details#node-advanced-f[open]")
    end

    test "a default shown in the reader's language is not written down", %{conn: conn} do
      {:ok, wf} = Workflows.create(%{name: "Defaults"})

      {:ok, wf} =
        Workflows.save_graph(
          wf,
          graph(
            [
              {"ask", "automation.approval", %{"question" => "Approve this item?"}},
              {"f", "automation.fail", %{}}
            ],
            []
          )
        )

      {view, _} = page(conn, "ru", "/workflows/" <> wf.uuid)

      for {id, key, english, russian} <- [
            {"ask", "question", "Approve this item?", "Подтвердить этот элемент?"},
            {"f", "message", "Stopped", "Остановлено"}
          ] do
        html = render_click(view, "flow:select", %{"nodes" => [id], "edges" => []})
        assert html =~ russian
        refute html =~ english

        before = Graph.node(Workflows.get(wf.uuid).graph, id)["settings"]

        view
        |> form("#node-form-" <> id)
        |> render_change()

        assert Graph.node(Workflows.get(wf.uuid).graph, id)["settings"][key] == before[key]
      end
    end

    test "the node search also takes a node's key", %{conn: conn} do
      wf = workflow(line_graph())
      {view, _} = page(conn, "ru", "/workflows/" <> wf.uuid)
      html = render_change(view, "palette_search", %{"q" => "run_workflow"})

      assert html =~ "palette-automation.run_workflow" or
               html =~ ~s(phx-value-type="automation.run_workflow")

      refute html =~ ~s(phx-value-type="automation.wait")
    end

    test "an archived workflow's buttons", %{conn: conn} do
      {:ok, wf} = Workflows.create(%{name: "Old"})
      {:ok, _} = Workflows.archive(wf)

      {view, _} = page(conn, "ru", "")
      html = render_click(view, "switch_view", %{"tab" => "archived"})
      assert_words(html, ["Удалить навсегда", "Восстановить"], ["Delete forever", "Restore"])
    end

    test "a language with no catalogue reads English", %{conn: conn} do
      wf = workflow(line_graph())

      for rest <- ["", "/live", "/runs", "/records", "/workflows/" <> wf.uuid] do
        {_, html} = page(conn, "de", rest)
        assert is_binary(html)
      end

      {_, html} = page(conn, "de", "/records")
      assert html =~ "No records yet"
    end
  end

  test "a duration's seconds take the language's decimal mark" do
    from = ~N[2027-01-01 00:00:00.000]
    to = ~N[2027-01-01 00:00:01.500]
    assert Helpers.duration(from, to) == "1.5 s"
    assert in_ru(fn -> Helpers.duration(from, to) end) == "1,5 с"
  end

  test "schedules are said in the viewer's language" do
    in_ru(fn ->
      assert Cron.describe("0 3 * * *") == "Каждый день в 03:00"
      assert Cron.describe("30 9 * * 1") == "Каждый понедельник в 09:30"
      assert Cron.describe("0 */5 * * *") == "Каждые 5 часов"
    end)

    assert Cron.describe("0 */5 * * *") == "Every 5 hours"
  end
end
