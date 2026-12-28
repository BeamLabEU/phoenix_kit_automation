defmodule PhoenixKitAutomation.CrashTextsTest do
  # What a raise, an exit or a throw leaves behind: many exceptions print the
  # whole term they failed on, credentials and all.
  use PhoenixKitAutomation.LiveCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Crash, Engine, Log, Triggers, Workflows}
  alias PhoenixKitAutomation.Nodes.Builtin
  alias PhoenixKitAutomation.Schemas.{Event, Run, Step}
  alias PhoenixKitAutomation.Test.Repo
  alias PhoenixKitAutomation.Triggers.Listener
  alias PhoenixKitAutomation.Web.Helpers
  alias PhoenixKitAutomation.Workers

  @leak "sk-leak-77f"
  @unrecorded "The node failed. The reason was not recorded in words."

  defmodule FailingRepo do
    for {name, arity} <- Repo.__info__(:functions), name != :transaction do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: Repo.unquote(name)(unquote_splicing(args))
    end

    def transaction(_fun_or_multi, _opts \\ []),
      do: {:error, {:db_down, "sk-leak-77f"}}
  end

  setup do
    on_exit(fn ->
      Application.put_env(:phoenix_kit, :repo, Repo)
      Application.delete_env(:phoenix_kit_automation, :req_options)
    end)
  end

  defp path(rest), do: Routes.path("/admin/automation" <> rest)

  defp failing(type, extra_nodes \\ [], extra_edges \\ []) do
    workflow(
      graph(
        [{"start", "automation.manual", %{}}, {"x", type, %{}}] ++ extra_nodes,
        [{"start", "out", "x"}] ++ extra_edges
      )
    )
  end

  # Everything a run wrote to the database, as text.
  defp stored(run) do
    inspect(
      [
        Repo.get!(Run, run.uuid),
        Repo.all(Step),
        Repo.all(Event),
        Enum.map(Repo.all(Oban.Job), & &1.errors)
      ],
      limit: :infinity,
      printable_limit: :infinity
    )
  end

  defp run_and_drain(wf) do
    log =
      capture_log(fn ->
        {:ok, run} = Engine.start_run(wf, %{})
        send(self(), {:run, run})
        drain()
      end)

    assert_received {:run, run}
    {run, log}
  end

  test "an exception that quotes a node's settings leaves only its class", %{conn: conn} do
    wf = failing("test.leaking")
    {run, log} = run_and_drain(wf)

    step = Repo.get_by!(Step, run_uuid: run.uuid, node_id: "x")
    assert step.error == %{"kind" => "raised", "message" => "** (KeyError)"}
    assert Enum.any?(Repo.all(Event), &(&1.kind == "run_failed"))
    refute stored(run) =~ @leak

    assert log =~ "** (KeyError)"
    assert log =~ "test.leaking"
    assert log =~ step.uuid
    assert log =~ "test_nodes.ex"
    refute log =~ @leak

    {:ok, view, _} = live(conn, path("/runs/" <> run.uuid))
    html = render_hook(view, "flow:select", %{"nodes" => ["x"], "edges" => []})
    assert html =~ "** (KeyError)"
    refute html =~ @leak
  end

  test "the error output carries the class alone" do
    wf =
      failing("test.leaking", [{"h", "test.echo", %{"text" => "{{ error.message }}"}}], [
        {"x", "error", "h"}
      ])

    {run, _log} = run_and_drain(wf)

    assert Repo.get_by!(Step, run_uuid: run.uuid, node_id: "h").output["h"] == "** (KeyError)"
    refute stored(run) =~ @leak
  end

  test "an author's own exception text is kept, addresses masked" do
    {run, log} = run_and_drain(failing("test.addressed"))

    assert Repo.get_by!(Step, run_uuid: run.uuid, node_id: "x").error["message"] ==
             "** (RuntimeError) call https://••••@example.test/a?api_key=•••• failed"

    refute log =~ @leak
  end

  test "the stack in the log has no arguments" do
    {run, log} = run_and_drain(failing("test.clause"))

    assert log =~ "** (FunctionClauseError)"
    assert log =~ "String.upcase/2"
    refute log =~ @leak
    refute stored(run) =~ @leak
  end

  test "an exit and a throw say their kind, not their value" do
    for {type, message} <- [
          {"test.exiting", "The node crashed: boom"},
          {"test.exiting_raise", "The node crashed: ** (KeyError)"},
          {"test.throwing", "The node threw: a map"}
        ] do
      {run, log} = run_and_drain(failing(type))

      assert Repo.get_by!(Step, run_uuid: run.uuid, node_id: "x").error["message"] == message
      assert log =~ type
      refute log =~ @leak
      refute stored(run) =~ @leak
    end
  end

  test "a trigger whose poll raises keeps the term out of the log" do
    wf =
      workflow(
        graph([{"start", "test.leaking_feed", %{}}, {"d1", "test.double", %{}}], [
          {"start", "out", "d1"}
        ])
      )

    log = capture_log(fn -> Triggers.poll(wf.uuid, :tick) end)

    assert log =~ "trigger start"
    assert log =~ "KeyError"
    refute log =~ @leak
  end

  test "topics the listener cannot read leave only the class in the log" do
    wf =
      workflow(
        graph([{"start", "automation.manual", %{}}, {"d1", "test.double", %{}}], [
          {"start", "out", "d1"}
        ])
      )

    # A stored graph that is no object: loading it fails and quotes all of it.
    Repo.query!(
      "UPDATE phoenix_kit_automation_versions SET graph = $1 WHERE uuid = $2",
      [[%{"settings" => %{"api_key" => @leak}}], Ecto.UUID.dump!(wf.active_version_uuid)]
    )

    Logger.put_module_level(Listener, :debug)
    on_exit(fn -> Logger.delete_module_level(Listener) end)

    log = capture_log(fn -> Listener.handle_info(:refresh, %{topics: %{}}) end)

    assert log =~ "trigger topics not read: ArgumentError"
    refute log =~ @leak
  end

  test "the Test panel says a crashed trigger as a step's crash is said", %{conn: conn} do
    {:ok, wf} = Workflows.create(%{name: "Leaking"})

    {:ok, wf} =
      Workflows.save_graph(
        wf,
        graph([{"start", "test.leaking_feed", %{}}, {"d1", "test.double", %{}}], [
          {"start", "out", "d1"}
        ])
      )

    {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))

    log =
      capture_log(fn ->
        render_hook(view, "panel", %{"panel" => "test"})
        await(view, "The trigger failed: ** (KeyError)")
      end)

    refute render(view) =~ @leak
    refute log =~ @leak
  end

  test "a failure to complete a step stays a kind, in the log and in the job" do
    wf = failing("test.double")
    {:ok, run} = Engine.start_run(wf, %{})
    step = Repo.get_by!(Step, run_uuid: run.uuid, node_id: "x")
    Application.put_env(:phoenix_kit, :repo, FailingRepo)

    log =
      capture_log(fn ->
        send(self(), {:result, Workers.Step.perform(%Oban.Job{args: %{"step" => step.uuid}})})
      end)

    assert_received {:result, {:error, reason}}
    assert reason == ":db_down"
    refute log =~ @leak
  end

  test "the HTTP node keeps a transport's words and nothing of another exception" do
    Application.put_env(:phoenix_kit_automation, :allow_internal_urls, true)
    on_exit(fn -> Application.delete_env(:phoenix_kit_automation, :allow_internal_urls) end)

    call = fn exception ->
      Application.put_env(:phoenix_kit_automation, :req_options,
        adapter: fn req -> {req, exception} end
      )

      Builtin.run_http(%{}, %{"url" => "http://localhost/x", "method" => "get"}, %{})
    end

    assert call.(%Req.TransportError{reason: :econnrefused}) ==
             {:error, {:http_error, "connection refused"}}

    assert call.(%Req.HTTPError{protocol: :http1, reason: {:invalid_header_value, "a", @leak}}) ==
             {:error, {:http_error, "Req.HTTPError"}}
  end

  test "what is stored today is shown as it is" do
    for reason <- [:killed, :ok?, URI, self(), make_ref(), {self(), 1}, "s", 42, %{}, [1]] do
      for {kind, message} <- [
            {"exit", "The node crashed: " <> Crash.exit_text(reason)},
            {"throw", "The node threw: " <> Log.kind_of(reason)}
          ] do
        assert Helpers.error_words(%{"kind" => kind, "message" => message}) == message
      end
    end

    for exception <- [%RuntimeError{message: "see https://u:p@h.test/?token=t"}, %KeyError{}] do
      message = Crash.banner(exception)

      assert Helpers.error_words(%{"kind" => "raised", "message" => message}) == message
    end
  end

  describe "a crash an earlier release stored" do
    test "keeps the author's and the transport's words" do
      for {kind, message} <- [
            {"raised", "** (RuntimeError) kaboom"},
            {"raised", "** (Req.TransportError) connection refused"},
            {"exit", "The node crashed: :killed"},
            {"throw", "The node threw: :oops"}
          ] do
        assert Helpers.error_words(%{"kind" => kind, "message" => message}) == message
      end
    end

    test "shows the class alone of anything else" do
      for {kind, message, shown} <- [
            {"raised", ~s|** (KeyError) key "a" not found in: %{"k" => "#{@leak}"}|,
             "** (KeyError)"},
            {"raised", ~s|** (RuntimeError) see https://u:#{@leak}@example.test/|,
             "** (RuntimeError) see https://••••@example.test/"},
            {"exit", ~s|The node crashed: {%KeyError{key: "#{@leak}"}, [{M, :f, 1, []}]}|,
             "The node crashed: ** (KeyError)"},
            {"exit", ~s|The node crashed: {{:badmatch, "#{@leak}"}, []}|,
             "The node crashed: badmatch"},
            {"exit", ~s|The node crashed: {:timeout, {GenServer, :call, ["#{@leak}"]}}|,
             "The node crashed: timeout"}
          ] do
        assert Helpers.error_words(%{"kind" => kind, "message" => message}) == shown
      end
    end

    test "says nothing was recorded when no class can be told" do
      for {kind, message} <- [
            {"raised", "something about #{@leak}"},
            {"exit", ~s|The node crashed: {"#{@leak}", 1}|},
            {"exit", ~s|The node crashed: "#{@leak}"|},
            {"throw", ~s|The node threw: "#{@leak}"|},
            {"throw", ~s|The node threw: %{"k" => "#{@leak}"}|}
          ] do
        assert Helpers.error_words(%{"kind" => kind, "message" => message}) == @unrecorded
      end
    end
  end

  defp await(view, text, tries \\ 100) do
    cond do
      render(view) =~ text -> :ok
      tries == 0 -> flunk("the page never showed #{inspect(text)}")
      true -> Process.sleep(20) && await(view, text, tries - 1)
    end
  end
end
