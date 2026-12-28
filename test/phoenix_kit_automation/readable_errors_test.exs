defmodule PhoenixKitAutomation.ReadableErrorsTest do
  use PhoenixKitAutomation.LiveCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Engine, Log, Workflows}
  alias PhoenixKitAutomation.Schemas.{Run, Step, Workflow}
  alias PhoenixKitAutomation.Test.Repo
  alias PhoenixKitAutomation.Web.Helpers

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

      assert flash_error(view) =~ "switch it on. The details are in the server log."
      refute flash_error(view) =~ "detail-0f3a"
      assert log =~ "detail-0f3a"
      assert log =~ wf.uuid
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

      assert flash_error(view) =~ "switch it on. The details are in the server log."
      refute flash_error(view) =~ "detail-0f3a"
      assert log =~ "detail-0f3a"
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

    test "bytes that are no text are not shown", %{conn: conn} do
      Application.put_env(:phoenix_kit_automation, :refusal, <<255, 254>>)

      {html, _log, _wf} = test_panel(conn, "test.refusing_feed")

      assert html =~ "The trigger failed. The details are in the server log."
    end

    test "a crash is said in words and logged", %{conn: conn} do
      {html, log, wf} = test_panel(conn, "test.raising_feed")

      assert html =~ "The trigger failed: it crashed. The details are in the server log."
      refute html =~ "RuntimeError"
      assert log =~ "RuntimeError"
      # The exception's message can carry an item's values: not logged.
      refute log =~ "a feed that breaks"
      assert log =~ wf.uuid
    end

    test "any other reason goes to the log, not the screen", %{conn: conn} do
      Application.put_env(:phoenix_kit_automation, :refusal, @secret)

      {html, log, _wf} = test_panel(conn, "test.refusing_feed")

      assert html =~ "The trigger failed. The details are in the server log."
      refute html =~ "detail-0f3a"
      assert log =~ "detail-0f3a"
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

      assert flash_error(view) =~ "work. The details are in the server log."
      refute flash_error(view) =~ "detail-0f3a"
      assert log =~ "detail-0f3a"
      assert log =~ run.uuid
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

      assert flash_error(view) =~ "work: the details are in the server log"
      refute flash_error(view) =~ "detail-0f3a"
      assert log =~ "detail-0f3a"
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

      assert render(view) =~ "start: the details are in the server log"
      refute render(view) =~ "detail-0f3a"
      assert log =~ "detail-0f3a"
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

  describe "why a step failed" do
    defp failing_workflow,
      do:
        workflow(
          graph([{"start", "automation.manual", %{}}, {"x", "test.refusing", %{}}], [
            {"start", "out", "x"}
          ])
        )

    test "a provider's sentence is kept as it is" do
      assert Engine.describe_error("the mailbox is closed")["message"] == "the mailbox is closed"
    end

    test "the reasons that arrive have words" do
      assert Engine.describe_error({:fatal, {:bad_return, ":huh"}})["message"] ==
               "The node returned something that is not a result"

      assert Engine.describe_error({:fatal, {:not_a_trigger, "t"}})["message"] ==
               "The workflow's version has no such trigger"
    end

    test "any other reason is general on the page and whole in the log" do
      Application.put_env(:phoenix_kit_automation, :refusal, @secret)
      wf = failing_workflow()
      {:ok, run} = Engine.start_run(wf, %{})

      log = capture_log(fn -> drain() end)

      step = Repo.get_by!(Step, run_uuid: run.uuid, node_id: "x")
      assert step.error["message"] == "The node failed. The details are in the server log."
      assert log =~ "detail-0f3a"
      assert log =~ step.uuid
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
               "The node failed. The details are in the server log."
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
            {"error", ~s(Unexpected error: {:odd, 1})}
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
            {"error", "the mailbox is closed"}
          ] do
        assert Helpers.error_words(%{"kind" => kind, "message" => message}) == message
      end
    end

    test "a crash is logged by its class or kind, not by what it quotes" do
      for {reason, kept} <- [
            {{:error, {:raised, "** (ArgumentError) secret-91c"}}, "ArgumentError"},
            {{:fatal, {:exit, "secret-91c"}}, ":exit"},
            {{:error, {:throw, "secret-91c"}}, ":throw"},
            {{:error, %RuntimeError{message: "secret-91c"}}, "RuntimeError"},
            {{:http, %ArgumentError{message: "secret-91c"}}, "ArgumentError"}
          ] do
        log = capture_log(fn -> Log.failure("a probe", reason) end)

        assert log =~ kept
        refute log =~ "secret-91c"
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
        await(view, "The node failed. The details are in the server log.")
      end)

      refute render(view) =~ "detail-0f3a"
    end
  end
end
