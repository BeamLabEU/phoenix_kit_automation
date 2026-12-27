defmodule PhoenixKitAutomation.ReviewFixesTest do
  use PhoenixKitAutomation.DataCase, async: false

  alias PhoenixKitAutomation.{Cron, Engine, Triggers, UrlGuard, Workflows}

  @manual "automation.manual"

  test "cron: @reboot is refused, and a late look still catches a missed minute" do
    refute Cron.valid?("@reboot")
    refute Cron.due?("@reboot")

    now = ~U[2026-12-21 03:04:00Z]
    # Last look at 02:58 (site clock is UTC in tests): 03:00 was missed.
    assert Cron.due_slots("0 3 * * *", "2026-12-21T02:58", now) == ["2026-12-21T03:00"]
    # Looked at 03:00 already: nothing new.
    assert Cron.due_slots("0 3 * * *", "2026-12-21T03:00", now) == []
    # Never looked: only the current minute counts.
    assert Cron.due_slots("0 3 * * *", nil, now) == []
    # No more than a quarter of an hour back.
    assert Cron.due_slots("0 3 * * *", "2026-12-20T00:00", ~U[2026-12-21 03:30:00Z]) == []
    assert Cron.build({:daily, ""}) == nil
    assert Cron.build({:daily, "09:30:00"}) == "30 9 * * *"
  end

  test "IPv6 forms outside global unicast are refused" do
    for url <- [
          "http://[64:ff9b:1::a9fe:a9fe]/",
          "http://[::ffff:0:7f00:1]/",
          "http://[::2]/",
          "http://[100::1]/",
          "http://[2001:2::1]/",
          "http://[2001:10::1]/"
        ] do
      assert UrlGuard.check(url) == {:error, :internal_address}, url
    end
  end

  test "an expired deadline fails the live run, cancels its wait, and admits a queued run" do
    wf =
      workflow(
        graph([{"s", @manual, %{}}, {"w", "automation.wait", %{"minutes" => 60}}], [
          {"s", "out", "w"}
        ]),
        %{"max_concurrency" => 1}
      )

    # A Wait keeps its slot (one waiting for a person would not).
    {:ok, first} = Engine.start_run(wf)
    {:ok, second} = Engine.start_run(wf)
    drain()
    assert Workflows.get_run(second.uuid).status == "queued"

    expired = NaiveDateTime.utc_now() |> NaiveDateTime.add(-60) |> NaiveDateTime.truncate(:second)
    first |> Ecto.Changeset.change(deadline_at: expired) |> Repo.update!()

    assert :ok = Engine.tick()

    first = Workflows.get_run(first.uuid)
    assert first.status == "failed"
    assert first.error["error"]["kind"] == "deadline"
    assert Enum.any?(Workflows.steps(first), &(&1.node_id == "w" and &1.status == "cancelled"))
    assert Workflows.get_run(second.uuid).status == "running"
  end

  test "Run a workflow starts a linked child with the current item" do
    child =
      workflow(
        graph([{"s", @manual, %{}}, {"double", "test.double", %{}}], [{"s", "out", "double"}])
      )

    parent =
      workflow(
        graph(
          [
            {"s", @manual, %{}},
            {"child", "automation.run_workflow", %{"workflow" => child.uuid}}
          ],
          [{"s", "out", "child"}]
        )
      )

    {:ok, parent_run} = Engine.start_run(parent, %{"n" => 3})
    drain()

    assert Workflows.get_run(parent_run.uuid).status == "succeeded"
    assert [child_run] = Workflows.runs(workflow: child.uuid)
    assert child_run.status == "succeeded"
    assert child_run.parent_run_uuid == parent_run.uuid
    assert child_run.input == %{"n" => 3}
  end

  test "a retried failed run takes its item back, unless the item started again" do
    Application.put_env(:phoenix_kit_automation, :test_feed, [1])
    on_exit(fn -> Application.delete_env(:phoenix_kit_automation, :test_feed) end)

    wf =
      workflow(
        graph([{"feed", "test.feed", %{}}, {"b", "test.boom", %{}}], [{"feed", "out", "b"}]),
        %{"retry_failed_items" => true}
      )

    assert Triggers.poll(wf.uuid, :tick) == 1
    drain()
    [run] = Workflows.runs(workflow: wf.uuid)
    assert run.status == "failed"
    assert "failed:" <> _ = run.dedupe_key

    failed = Enum.find(Workflows.steps(run), &(&1.status == "failed"))
    assert {:ok, _} = Engine.retry_step(failed)
    assert Workflows.get_run(run.uuid).dedupe_key == "feed:1"
    drain()

    # Freed again; the trigger starts the item again; a retry of the old run is refused.
    run = Workflows.get_run(run.uuid)
    assert run.status == "failed"
    reset_cursor(wf)
    assert Triggers.poll(wf.uuid, :tick) == 1
    failed = Enum.find(Workflows.steps(run), &(&1.status == "failed"))
    assert {:error, {:not_allowed, :item_started_again}} = Engine.retry_step(failed)
  end

  defp reset_cursor(wf) do
    wf = Workflows.get(wf.uuid)
    state = put_in(wf.trigger_state || %{}, ["feed"], %{})
    wf |> Ecto.Changeset.change(trigger_state: state) |> Repo.update!()
  end
end
