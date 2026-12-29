defmodule PhoenixKitAutomation.IsolationTest do
  # A node's or a trigger's code can start linked processes of its own. One
  # that crashes must not take the job, or the tick, down with its reason.
  use PhoenixKitAutomation.LiveCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Engine, Triggers, Workflows}
  alias PhoenixKitAutomation.Schemas.{Event, Run, Step}
  alias PhoenixKitAutomation.Test.Repo

  @leak "sk-leak-77f"

  setup do
    Application.put_env(:phoenix_kit_automation, :probe, self())

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_automation, :probe)
      Application.delete_env(:phoenix_kit_automation, :test_feed)
    end)
  end

  defp one(type, settings \\ %{}) do
    workflow(
      graph([{"start", "automation.manual", %{}}, {"x", type, settings}], [{"start", "out", "x"}])
    )
  end

  defp feeding(type) do
    workflow(graph([{"start", type, %{}}, {"d1", "test.double", %{}}], [{"start", "out", "d1"}]))
  end

  defp run_to_end(wf) do
    {:ok, run} = Engine.start_run(wf, %{})
    capture_log(fn -> drain() end)
    {Repo.get!(Run, run.uuid), Repo.get_by!(Step, run_uuid: run.uuid, node_id: "x")}
  end

  defp ran(count \\ 0) do
    receive do
      {:ran, _} -> ran(count + 1)
    after
      0 -> count
    end
  end

  test "a crash in a node's linked process fails the step with its class alone" do
    {run, step} = run_to_end(one("test.linked"))

    assert run.status == "failed"
    assert step.status == "failed"
    assert step.error == %{"kind" => "exit", "message" => "The node crashed: badkey"}

    jobs = Repo.all(Oban.Job)
    assert Enum.all?(jobs, &(&1.state == "completed" and &1.errors == []))

    stored = [run, step, Repo.all(Event), jobs]
    refute inspect(stored, limit: :infinity, printable_limit: :infinity) =~ @leak
  end

  test "a raise in the linked process leaves no text, the author's either" do
    {_run, step} = run_to_end(one("test.linked_raise"))

    assert step.error == %{"kind" => "exit", "message" => "The node crashed: RuntimeError"}
  end

  test "such a node is tried as many times as it asks for, and no more" do
    for {type, attempts} <- [{"test.linked", 1}, {"test.linked_retry", 3}] do
      {run, step} = run_to_end(one(type))

      assert run.status == "failed"
      assert step.attempt == attempts
      assert ran() == attempts
    end
  end

  test "a job that is killed or cancelled takes the node's task with it" do
    for reason <- [:kill, :shutdown, :timeout_error], trap <- [false, true] do
      wf = one("test.sleeping", %{"trap" => trap})
      {:ok, _} = Engine.start_run(wf, %{})

      {job, job_ref} = spawn_monitor(fn -> drain() end)
      assert_receive {:ran, node}, 2_000
      node_ref = Process.monitor(node)

      Process.exit(job, reason)

      assert_receive {:DOWN, ^job_ref, :process, ^job, _}, 1_000
      assert_receive {:DOWN, ^node_ref, :process, ^node, _}, 1_000, "#{reason}, trap: #{trap}"
    end
  end

  test "a node over its time is stopped, one that traps exits too" do
    for trap <- [false, true] do
      {_run, step} = run_to_end(one("test.sleeping_briefly", %{"trap" => trap}))

      assert step.error == %{"kind" => "timeout", "message" => "The node took too long"}
      assert_received {:ran, node}
      refute Process.alive?(node)
    end
  end

  test "a node that waits is left waiting, on its first attempt, and wakes" do
    wf = one("test.napping")
    {:ok, run} = Engine.start_run(wf, %{"n" => 1})
    for _ <- 1..2, do: Oban.drain_queue(queue: :automation)

    step = Repo.get_by!(Step, run_uuid: run.uuid, node_id: "x")
    assert {step.status, step.attempt} == {"waiting", 1}
    assert step.wake_at

    past = NaiveDateTime.add(NaiveDateTime.utc_now(:second), -1)
    step |> Ecto.Changeset.change(wake_at: past) |> Repo.update!()
    {:ok, _} = Engine.execute(step.uuid)
    drain()

    step = Repo.get!(Step, step.uuid)
    assert {step.status, step.attempt} == {"succeeded", 1}
    assert Repo.get!(Run, run.uuid).status == "succeeded"
  end

  test "a node that traps exits still hears of its own process" do
    {run, step} = run_to_end(one("test.linked_trapping"))

    assert run.status == "succeeded"
    assert step.output["x"] == "survived"
  end

  test "cancelling a run lets the running node finish, as before" do
    wf = one("test.gated")
    {:ok, run} = Engine.start_run(wf, %{})
    {_job, job_ref} = spawn_monitor(fn -> drain() end)
    assert_receive {:ran, node}, 2_000

    {:ok, _} = Engine.cancel(run)
    assert Process.alive?(node)
    send(node, :go)

    assert_receive {:DOWN, ^job_ref, :process, _, :normal}, 2_000
    step = Repo.get_by!(Step, run_uuid: run.uuid, node_id: "x")
    assert step.status == "cancelled"
    assert step.output["x"] == "done"
  end

  test "a trigger's linked crash does not stop the other polls of the tick" do
    Application.put_env(:phoenix_kit_automation, :test_feed, [1])
    broken = feeding("test.linked_feed")
    fine = feeding("test.feed")

    log = capture_log(fn -> Triggers.poll_all() end)

    assert Repo.aggregate(from(r in Run, where: r.workflow_uuid == ^fine.uuid), :count) == 1
    assert log =~ "trigger start of #{broken.uuid} failed: The node crashed: badkey"
  end

  test "the Test panel says a trigger's linked crash", %{conn: conn} do
    {:ok, wf} = Workflows.create(%{name: "Linked"})

    {:ok, wf} =
      Workflows.save_graph(
        wf,
        graph([{"start", "test.linked_feed", %{}}, {"d1", "test.double", %{}}], [
          {"start", "out", "d1"}
        ])
      )

    {:ok, view, _} = live(conn, Routes.path("/admin/automation/workflows/" <> wf.uuid))

    capture_log(fn ->
      render_hook(view, "panel", %{"panel" => "test"})
      await(view, "The trigger failed: it crashed: badkey")
    end)

    refute render(view) =~ @leak
  end

  defp await(view, text, tries \\ 100) do
    cond do
      render(view) =~ text -> :ok
      tries == 0 -> flunk("the page never showed #{inspect(text)}")
      true -> Process.sleep(20) && await(view, text, tries - 1)
    end
  end
end

defmodule PhoenixKitAutomation.IsolateTest do
  use PhoenixKitAutomation.DataCase, async: true

  alias PhoenixKitAutomation.Isolate
  alias PhoenixKitAutomation.Schemas.Workflow

  test "the code run has the caller's callers, and so its database connection" do
    me = self()

    assert {:ok, [^me | _]} = Isolate.run(fn -> Process.get(:"$callers") end)
    assert {:ok, count} = Isolate.run(fn -> Repo.aggregate(Workflow, :count) end)
    assert is_integer(count)
  end
end
