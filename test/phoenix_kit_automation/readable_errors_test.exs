defmodule PhoenixKitAutomation.ReadableErrorsTest do
  use PhoenixKitAutomation.LiveCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Engine, Log, Workflows}
  alias PhoenixKitAutomation.Schemas.{Run, Step, Workflow}
  alias PhoenixKitAutomation.Test.Repo
  alias PhoenixKitAutomation.Web.{Helpers, WorkflowsLive}

  # The test repo, except that every transaction is refused with the reason
  # in the app env `:refused_transaction`.
  defmodule FailingRepo do
    for {name, arity} <- Repo.__info__(:functions), name != :transaction do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: Repo.unquote(name)(unquote_splicing(args))
    end

    def transaction(_fun_or_multi, _opts \\ []),
      do: {:error, Application.fetch_env!(:phoenix_kit_automation, :refused_transaction)}
  end

  @secret {:db_down, "detail-0f3a"}

  setup do
    on_exit(fn ->
      Application.put_env(:phoenix_kit, :repo, Repo)
      Application.delete_env(:phoenix_kit_automation, :refused_transaction)
      Application.delete_env(:phoenix_kit_automation, :refusal)
    end)
  end

  defp refuse_transactions(reason) do
    Application.put_env(:phoenix_kit_automation, :refused_transaction, reason)
    Application.put_env(:phoenix_kit, :repo, FailingRepo)
  end

  defp path(rest), do: Routes.path("/admin/automation" <> rest)

  defp line_graph(trigger \\ "automation.manual") do
    graph(
      [{"start", trigger, %{}}, {"d1", "test.double", %{}}, {"d2", "test.double", %{}}],
      [{"start", "out", "d1"}, {"d1", "out", "d2"}]
    )
  end

  defp flash_error(view), do: view |> element("#flash-error") |> render()

  defp delete_row!(wf), do: Repo.delete!(Repo.get!(Workflow, wf.uuid))

  # For what arrives from another process, when it arrives.
  defp await(view, text, tries \\ 100) do
    cond do
      render(view) =~ text -> :ok
      tries == 0 -> flunk("the page never showed #{inspect(text)}")
      true -> Process.sleep(20) && await(view, text, tries - 1)
    end
  end

  describe "switching on, in the editor" do
    setup %{conn: conn} do
      wf = workflow(line_graph())
      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
      %{view: view, wf: wf}
    end

    test "a workflow deleted meanwhile is said in words", %{view: view, wf: wf} do
      delete_row!(wf)

      render_click(view, "activate", %{})

      assert flash_error(view) =~ "switch it on: the workflow no longer exists."
      refute flash_error(view) =~ "not_found"
    end

    test "any other reason goes to the log, not the screen", %{view: view, wf: wf} do
      refuse_transactions(@secret)

      log = capture_log(fn -> render_click(view, "activate", %{}) end)

      assert flash_error(view) =~ "switch it on. The server log says what kind of failure it was."
      refute flash_error(view) =~ "detail-0f3a"
      assert log =~ ":db_down"
      refute log =~ "detail-0f3a"
      assert log =~ wf.uuid
    end
  end

  describe "editing the canvas of a deleted workflow" do
    @unsaved "The change could not be saved: the workflow may have been deleted."

    setup %{conn: conn} do
      wf = workflow(line_graph())
      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
      render_click(view, "node_delete", %{"node" => "d2"})
      %{view: view, wf: wf}
    end

    test "a change", %{view: view, wf: wf} do
      delete_row!(wf)

      render_click(view, "node_delete", %{"node" => "d1"})

      assert flash_error(view) =~ @unsaved
    end

    test "undo", %{view: view, wf: wf} do
      delete_row!(wf)

      render_hook(view, "flow:undo", %{})

      assert flash_error(view) =~ @unsaved
    end

    test "redo", %{view: view, wf: wf} do
      render_hook(view, "flow:undo", %{})
      delete_row!(wf)

      render_hook(view, "flow:redo", %{})

      assert flash_error(view) =~ @unsaved
    end
  end

  describe "writing from an open editor of a deleted workflow" do
    setup %{conn: conn} do
      wf = workflow(line_graph())
      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
      delete_row!(wf)
      %{view: view, wf: wf}
    end

    test "switching off", %{view: view} do
      render_click(view, "deactivate", %{})

      assert flash_error(view) =~ "switch it off: the workflow no longer exists."
    end

    test "renaming", %{view: view} do
      render_change(view, "workflow_meta", %{"name" => "Another name"})

      assert flash_error(view) =~ "save: the workflow no longer exists."
    end

    test "changing a setting", %{view: view, wf: wf} do
      render_change(view, "workflow_meta", %{"name" => wf.name, "max_concurrency" => "2"})

      assert flash_error(view) =~ "save: the workflow no longer exists."
    end

    test "the list says it in the same words", %{wf: wf} do
      {:error, changeset} = Workflows.archive(wf)

      assert WorkflowsLive.reason_text(changeset, "archiving") == "the workflow no longer exists"
    end
  end

  describe "Switch on, through its dialog, for a workflow whose row is gone" do
    defp open_dialog(conn, trigger) do
      {:ok, wf} = Workflows.create(%{name: "Not on yet"})
      {:ok, wf} = Workflows.save_graph(wf, line_graph(trigger))
      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
      render_click(view, "when_open", %{"activate" => "true"})
      delete_row!(wf)
      view
    end

    # Nothing to save first: the version insert is what meets the deletion.
    test "with a trigger run by hand", %{conn: conn} do
      view = open_dialog(conn, "automation.manual")

      render_submit(view, "when_apply", %{"w" => %{}})

      assert flash_error(view) =~ "switch it on: the workflow no longer exists."
    end

    # The dialog's choice is saved to the draft first.
    test "with a schedule to save", %{conn: conn} do
      view = open_dialog(conn, "automation.schedule")

      render_submit(view, "when_apply", %{"w" => %{}})

      assert flash_error(view) =~ "switch it on: the workflow no longer exists."
    end
  end

  describe "switching on, in the list" do
    defp switched_off do
      wf = workflow(line_graph())
      {:ok, wf} = Workflows.deactivate(wf)
      wf
    end

    defp click_switch_on(view, wf),
      do: render_click(view, "activate", %{"uuid" => wf.uuid})

    test "a version that is gone is said in words", %{conn: conn} do
      wf = switched_off()

      wf
      |> Ecto.Changeset.change(active_version_uuid: Ecto.UUID.generate())
      |> Repo.update!()

      {:ok, view, _} = live(conn, path(""))
      click_switch_on(view, wf)

      assert flash_error(view) =~ "the version it ran before is gone"
      refute flash_error(view) =~ "version_not_found"
    end

    test "any other reason goes to the log, not the screen", %{conn: conn} do
      wf = switched_off()
      {:ok, view, _} = live(conn, path(""))
      refuse_transactions(@secret)

      log = capture_log(fn -> click_switch_on(view, wf) end)

      assert flash_error(view) =~ "switch it on. The server log says what kind of failure it was."
      refute flash_error(view) =~ "detail-0f3a"
      assert log =~ ":db_down"
      refute log =~ "detail-0f3a"
      assert log =~ wf.uuid
    end
  end

  describe "a trigger that fails in the Test panel" do
    # The fetch runs in its own process.
    defp test_panel(conn, trigger) do
      {:ok, wf} = Workflows.create(%{name: "Fetching"})
      {:ok, wf} = Workflows.save_graph(wf, line_graph(trigger))
      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))

      log =
        capture_log(fn ->
          render_hook(view, "panel", %{"panel" => "test"})
          await(view, "The trigger failed")
        end)

      {render(view), log, wf}
    end

    test "its own message is shown as it is", %{conn: conn} do
      Application.put_env(:phoenix_kit_automation, :refusal, "the mailbox is closed")

      {html, _log, _wf} = test_panel(conn, "test.refusing_feed")

      assert html =~ "The trigger failed: the mailbox is closed"
      refute html =~ "{:error"
    end

    test "its own message is cut at 300 characters", %{conn: conn} do
      Application.put_env(:phoenix_kit_automation, :refusal, String.duplicate("y", 400))

      {html, _log, _wf} = test_panel(conn, "test.refusing_feed")

      assert html =~ "The trigger failed: " <> String.duplicate("y", 300)
      refute html =~ String.duplicate("y", 301)
    end

    test "bytes that are no text are not shown", %{conn: conn} do
      Application.put_env(:phoenix_kit_automation, :refusal, <<255, 254>>)

      {html, _log, _wf} = test_panel(conn, "test.refusing_feed")

      assert html =~ "The trigger failed. The server log says what kind of failure it was."
    end

    test "a crash is said as a step's crash is, and logged without its text", %{conn: conn} do
      {html, log, wf} = test_panel(conn, "test.raising_feed")

      assert html =~ "The trigger failed: ** (RuntimeError) a feed that breaks"
      assert log =~ "RuntimeError"
      # The exception's message can carry an item's values: not logged.
      refute log =~ "a feed that breaks"
      assert log =~ wf.uuid
      assert log =~ "test.raising_feed"
    end

    test "any other reason goes to the log, not the screen", %{conn: conn} do
      Application.put_env(:phoenix_kit_automation, :refusal, @secret)

      {html, log, wf} = test_panel(conn, "test.refusing_feed")

      assert html =~ "The trigger failed. The server log says what kind of failure it was."
      refute html =~ "detail-0f3a"
      assert log =~ "{:error, :db_down}"
      refute log =~ "detail-0f3a"
      assert log =~ wf.uuid
      assert log =~ "test.refusing_feed"
    end
  end

  describe "operating a run" do
    test "a trigger that is not in the version is said in words", %{conn: conn} do
      wf = workflow(line_graph())
      {:ok, run} = Engine.start_run(wf, %{"n" => 1})
      drain()
      Repo.get!(Run, run.uuid) |> Ecto.Changeset.change(trigger: "ghost") |> Repo.update!()

      {:ok, view, _} = live(conn, path("/runs/" <> run.uuid))
      render_click(view, "rerun", %{})

      assert flash_error(view) =~ "The trigger this run started from is not in that version."
      refute flash_error(view) =~ "not_a_trigger"
    end

    test "any other reason goes to the log, not the screen", %{conn: conn} do
      wf = workflow(line_graph())
      {:ok, run} = Engine.start_run(wf, %{"n" => 1})
      {:ok, view, _} = live(conn, path("/runs/" <> run.uuid))
      refuse_transactions(@secret)

      log = capture_log(fn -> render_click(view, "control", %{"action" => "pause"}) end)

      assert flash_error(view) =~ "work. The server log says what kind of failure it was."
      refute flash_error(view) =~ "detail-0f3a"
      assert log =~ ":db_down"
      refute log =~ "detail-0f3a"
      assert log =~ run.uuid
      assert log =~ wf.uuid
    end
  end

  describe "running, deleting and test runs" do
    test "a version that is gone, running from the list", %{conn: conn} do
      wf = workflow(line_graph())

      wf
      |> Ecto.Changeset.change(active_version_uuid: Ecto.UUID.generate())
      |> Repo.update!()

      {:ok, view, _} = live(conn, path(""))
      render_click(view, "run", %{"uuid" => wf.uuid})

      assert flash_error(view) =~ "start a run: the version it runs is gone"
    end

    test "a draft with problems, running from the list, names them", %{conn: conn} do
      {:ok, wf} = Workflows.create(%{name: "Loose"})
      loose = graph([{"s", "automation.manual", %{}}, {"d1", "test.gone", %{}}], [])
      {:ok, wf} = Workflows.save_graph(wf, loose)
      {:ok, view, _} = live(conn, path(""))

      render_click(view, "run", %{"uuid" => wf.uuid})

      assert flash_error(view) =~ "start a run: "
      refute flash_error(view) =~ "{"
      refute flash_error(view) =~ "has no trigger"
    end

    test "any other reason, deleting from the list", %{conn: conn} do
      wf = workflow(line_graph())
      {:ok, view, _} = live(conn, path(""))
      refuse_transactions(@secret)

      log = capture_log(fn -> render_click(view, "delete", %{"uuid" => wf.uuid}) end)

      assert flash_error(view) =~ "work: the server log says what kind of failure it was"
      refute flash_error(view) =~ "detail-0f3a"
      assert log =~ ":db_down"
      refute log =~ "detail-0f3a"
      assert log =~ wf.uuid
    end

    test "a test run of a deleted workflow", %{conn: conn} do
      wf = workflow(line_graph())
      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
      render_hook(view, "panel", %{"panel" => "test"})
      delete_row!(wf)

      render_click(view, "test_run", %{})

      assert render(view) =~ "start: the workflow no longer exists"
    end

    test "any other reason, starting a test run", %{conn: conn} do
      wf = workflow(line_graph())
      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
      render_hook(view, "panel", %{"panel" => "test"})
      refuse_transactions(@secret)

      log = capture_log(fn -> render_click(view, "test_run", %{}) end)

      assert render(view) =~ "start: the server log says what kind of failure it was"
      refute render(view) =~ "detail-0f3a"
      assert log =~ ":db_down"
      refute log =~ "detail-0f3a"
    end

    test "a held trigger does not show the tag it has no words for", %{conn: conn} do
      wf = workflow(line_graph())
      held = %{"key" => "k1", "reason" => "RuntimeError", "since" => "2026-01-01T00:00:00Z"}

      wf
      |> Ecto.Changeset.change(trigger_state: %{"start" => %{"stuck" => held}})
      |> Repo.update!()

      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
      html = render_click(view, "panel", %{"panel" => "problems"})

      assert html =~ "starting it failed; see the server log"
      refute html =~ "RuntimeError"
    end
  end

  describe "the remaining branches of an action on a run" do
    defp run_view(conn) do
      wf = workflow(line_graph())
      {:ok, run} = Engine.start_run(wf, %{"n" => 1})
      drain()
      {:ok, view, _} = live(conn, path("/runs/" <> run.uuid))
      view
    end

    test "a version that is gone", %{conn: conn} do
      view = run_view(conn)
      refuse_transactions(:version_not_found)

      render_click(view, "control", %{"action" => "pause"})

      assert flash_error(view) =~ "The version it ran is gone."
    end

    test "saving an edit, refused for a reason with no words", %{conn: conn} do
      view = run_view(conn)
      step = Repo.get_by!(Step, node_id: "d1")
      render_hook(view, "flow:select", %{"nodes" => ["d1"], "edges" => []})
      render_click(view, "edit", %{"uuid" => step.uuid})
      refuse_transactions(@secret)

      log =
        capture_log(fn ->
          render_submit(view, "save_edit", %{"input" => "{}", "override" => "{}"})
        end)

      assert render(view) =~
               "That didn&#39;t work. The server log says what kind of failure it was."

      refute render(view) =~ "detail-0f3a"
      assert log =~ ":db_down"
      refute log =~ "detail-0f3a"
    end

    test "a reason of the list page: a trigger not in the version, a changeset" do
      assert WorkflowsLive.reason_text({:not_a_trigger, "start"}, "running") ==
               "its trigger is not in that version"

      changeset = %Ecto.Changeset{errors: [name: {"can't be blank", []}]}

      assert WorkflowsLive.reason_text(changeset, "running") == "name can't be blank"
    end
  end

  describe "why a step failed" do
    defp one_node(type),
      do:
        workflow(
          graph([{"start", "automation.manual", %{}}, {"x", type, %{}}], [{"start", "out", "x"}])
        )

    defp failing_workflow, do: one_node("test.refusing")

    test "a provider's sentence is kept as it is" do
      assert Engine.describe_error("the mailbox is closed")["message"] == "the mailbox is closed"
    end

    test "the reasons that arrive have words" do
      assert Engine.describe_error({:fatal, {:bad_return, ":huh"}})["message"] ==
               "The node returned something that is not a result"

      assert Engine.describe_error({:fatal, {:not_a_trigger, "t"}})["message"] ==
               "The workflow's version has no such trigger"
    end

    test "any other reason is general on the page, its kind and place in the log" do
      Application.put_env(:phoenix_kit_automation, :refusal, @secret)
      wf = failing_workflow()
      {:ok, run} = Engine.start_run(wf, %{})

      log = capture_log(fn -> drain() end)

      step = Repo.get_by!(Step, run_uuid: run.uuid, node_id: "x")

      assert step.error["message"] ==
               "The node failed. The server log says what kind of failure it was."

      assert log =~ ":db_down"
      refute log =~ "detail-0f3a"
      assert log =~ step.uuid
      assert log =~ run.uuid
      assert log =~ wf.uuid
      assert log =~ "test.refusing"
    end

    test "a node's answer that is no result is logged by its kind" do
      for {answer, kind} <- [
            {{:weird, "secret-91c"}, ":weird"},
            {%URI{path: "secret-91c"}, "URI"},
            {"secret-91c", "a string"}
          ] do
        Application.put_env(:phoenix_kit_automation, :answer, answer)
        wf = one_node("test.answering")
        {:ok, run} = Engine.start_run(wf, %{})

        log = capture_log(fn -> drain() end)

        step = Repo.get_by!(Step, run_uuid: run.uuid, node_id: "x")
        assert step.error["message"] == "The node returned something that is not a result"
        assert log =~ "returned " <> kind
        assert log =~ step.uuid
        refute log =~ "secret-91c"
      end

      Application.delete_env(:phoenix_kit_automation, :answer)
    end

    test "an output the node does not have is named by its kind when it is no text" do
      # A result beside a meta map with a key that is none of its own is read
      # as `{port, result}`: the port is then the whole result.
      Application.put_env(
        :phoenix_kit_automation,
        :answer,
        {:ok, %{"k" => "secret-91c"}, %{extra: 1}}
      )

      wf = one_node("test.answering")
      {:ok, run} = Engine.start_run(wf, %{})
      drain()
      Application.delete_env(:phoenix_kit_automation, :answer)

      step = Repo.get_by!(Step, run_uuid: run.uuid, node_id: "x")

      assert step.error["message"] ==
               "The node answered on an output it does not have: a map"
    end

    test "a provider's sentence is cut at 500 characters" do
      message = Engine.describe_error(String.duplicate("x", 2_000))["message"]

      assert String.length(message) == 500
    end

    test "a sentence with a NUL, which the database refuses, is not kept" do
      assert Engine.describe_error("broken \0 here")["message"] ==
               "The node failed. The server log says what kind of failure it was."
    end

    test "a catalogue that raises leaves the general sentence" do
      Code.compile_string("""
      defmodule PhoenixKitAI.Errors do
        def message(_), do: raise("no words")
      end
      """)

      on_exit(fn ->
        :code.purge(PhoenixKitAI.Errors)
        :code.delete(PhoenixKitAI.Errors)
      end)

      assert Engine.describe_error(:anything)["message"] ==
               "The node failed. The server log says what kind of failure it was."
    end

    test "a value that is not a list is bounded on the page" do
      long = String.duplicate("x", 2_000)

      for value <- [long, %{"k" => long}] do
        message = Engine.describe_error({:fatal, {:not_a_list, value}})["message"]
        assert String.length(message) <= 512
      end
    end

    test "the AI module's words are used, not its answer for a reason it does not know" do
      Code.compile_string("""
      defmodule PhoenixKitAI.Errors do
        def message(:no_media), do: "The item has no picture"
        def message(other), do: "Unexpected error: " <> inspect(other)
      end
      """)

      on_exit(fn ->
        :code.purge(PhoenixKitAI.Errors)
        :code.delete(PhoenixKitAI.Errors)
      end)

      assert Engine.describe_error(:no_media)["message"] == "The item has no picture"

      assert Engine.describe_error(@secret)["message"] ==
               "The node failed. The server log says what kind of failure it was."
    end

    test "the run screen does not show a term an earlier release stored", %{conn: conn} do
      wf = workflow(line_graph())
      {:ok, run} = Engine.start_run(wf, %{"n" => 1})
      drain()
      old = %{"kind" => "db_down", "message" => ~s({:db_down, "detail-0f3a"})}

      Repo.get_by!(Step, run_uuid: run.uuid, node_id: "d1")
      |> Ecto.Changeset.change(status: "failed", error: old)
      |> Repo.update!()

      Repo.get!(Run, run.uuid)
      |> Ecto.Changeset.change(status: "failed", error: %{"node" => "d1", "error" => old})
      |> Repo.update!()

      {:ok, view, _} = live(conn, path("/runs/" <> run.uuid))
      html = render_hook(view, "flow:select", %{"nodes" => ["d1"], "edges" => []})

      assert html =~ "The node failed. The reason was not recorded in words."
      refute html =~ "detail-0f3a"
    end

    test "old terms of each shape are told from text worth reading" do
      for {kind, message} <- [
            {"temporary", ":temporary"},
            {"api_error", ~s({:api_error, 500})},
            {"error", ~s({:api_error, 500, "body"})},
            {"error", ~s(%Mint.TransportError{reason: :closed})},
            {"error", ~s(%{"code" => 1})},
            {"error", ~s(Unexpected error: {:odd, 1})},
            {"error", ~s(Unexpected error: :odd)},
            {"error", ~s(#Ecto.Changeset<action: nil, changes: %{token: "t"}, valid?: false>)},
            {"error", ~s([email: {"taken", []}])},
            {"error", ~s({"a", 1})},
            {"error", ~s(#PID<0.123.0>)},
            {"Elixir.MyMod", ~s({MyMod, :x})},
            {"Elixir.MyMod", ~s(MyMod)},
            {"error", ~s({"a}", %{"b" => "{"}})},
            {"error", "{:api_error, 500, \"" <> String.duplicate("x", 481)}
          ] do
        assert Helpers.error_words(%{"kind" => kind, "message" => message}) ==
                 "The node failed. The reason was not recorded in words.",
               message
      end

      for {kind, message} <- [
            {"stopped", "{rejected} by hand"},
            {"raised", "** (RuntimeError) kaboom"},
            {"http_error", "The call failed: %Mint.TransportError{reason: :econnrefused}"},
            {"error", "[ollama] the model is not there"},
            {"error", "the mailbox is closed"},
            {"error", ~s(Unexpected error: "model" is not available)},
            {"error", "{:name} is not filled in"},
            {"error", "%{name} is missing"},
            {"error", "[1/3] the step failed [retry]"},
            {"error", ~s({"error": "rate limited"})},
            {"error", ~s({"error":{"code":429}})},
            {"error", ~s([{"code": 429}])},
            {"error", ~s(Unexpected error: {"error": "rate limited"})}
          ] do
        assert Helpers.error_words(%{"kind" => kind, "message" => message}) == message
      end
    end

    test "the log names the kind of a reason, never what it holds" do
      secret = "secret-91c"

      changeset = %Ecto.Changeset{
        changes: %{name: secret},
        errors: [name: {secret, []}],
        data: %Workflow{},
        types: %{name: :string}
      }

      for {reason, kept} <- [
            {:gone_away, ":gone_away"},
            {secret, "a string"},
            {%{"body" => secret}, "a map"},
            {[secret], "a list"},
            {{secret, 1}, "a tuple"},
            {{:api_down, secret}, ":api_down"},
            {{:http, %ArgumentError{message: secret}}, ":http"},
            {{:error, {:api_error, 500, secret}}, "{:error, :api_error}"},
            {{:error, secret}, "{:error, a string}"},
            {{:error, {:raised, "** (ArgumentError) " <> secret}},
             "{:error, {:raised, ArgumentError}}"},
            {{:raised, secret}, "{:raised, unnamed}"},
            {{:fatal, {:exit, secret}}, "{:fatal, :exit}"},
            {{:fatal, {:api_down, secret}}, "{:fatal, :api_down}"},
            {{:error, {:throw, secret}}, "{:error, :throw}"},
            {{:error, %RuntimeError{message: secret}}, "{:error, RuntimeError}"},
            {changeset, "Ecto.Changeset"}
          ] do
        log = capture_log(fn -> Log.failure("a probe", reason) end)

        assert log =~ "a probe failed: " <> kept
        refute log =~ secret
      end
    end

    test "the editor's test run says a failed step in words", %{conn: conn} do
      Application.put_env(:phoenix_kit_automation, :refusal, @secret)
      wf = failing_workflow()
      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
      render_hook(view, "panel", %{"panel" => "test"})

      capture_log(fn ->
        render_click(view, "test_run", %{})
        drain()
        await(view, "The node failed. The server log says what kind of failure it was.")
      end)

      refute render(view) =~ "detail-0f3a"
    end
  end
end
