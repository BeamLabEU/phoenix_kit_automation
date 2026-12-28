defmodule PhoenixKitAutomation.ReadableErrorsTest do
  use PhoenixKitAutomation.LiveCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Engine, Workflows}
  alias PhoenixKitAutomation.Schemas.Run
  alias PhoenixKitAutomation.Test.Repo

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

  describe "switching on, in the editor" do
    setup %{conn: conn} do
      wf = workflow(line_graph())
      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
      %{view: view, wf: wf}
    end

    test "a workflow deleted meanwhile is said in words", %{view: view} do
      refuse_transactions(:not_found)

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
    # The fetch runs in its own process; the answer arrives when it arrives.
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

    defp await(view, text, tries \\ 100) do
      cond do
        render(view) =~ text -> :ok
        tries == 0 -> flunk("the page never showed #{inspect(text)}")
        true -> Process.sleep(20) && await(view, text, tries - 1)
      end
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
      assert log =~ "a feed that breaks"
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
end
