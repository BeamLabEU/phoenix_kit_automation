defmodule PhoenixKitAutomation.TriggersTest do
  use PhoenixKitAutomation.DataCase, async: false

  alias PhoenixKitAutomation.{Cron, Triggers}

  setup do
    Application.put_env(:phoenix_kit_automation, :test_feed, [1, 2, 3, 4, 5])
    on_exit(fn -> Application.delete_env(:phoenix_kit_automation, :test_feed) end)
    :ok
  end

  defp feed_workflow(settings) do
    workflow(
      graph(
        [{"feed", "test.feed", settings}, {"e", "test.echo", %{"text" => "hi"}}],
        [{"feed", "out", "e"}]
      )
    )
  end

  defp runs(wf), do: length(PhoenixKitAutomation.Workflows.runs(workflow: wf.uuid, limit: 100))

  test "as things arrive: a wake-up or the tick polls, a batch per poll" do
    wf = feed_workflow(%{})
    assert Triggers.poll(wf.uuid, :wake) == 2
    assert Triggers.poll(wf.uuid, :tick) == 2
    assert Triggers.poll(wf.uuid, :tick) == 1
    assert Triggers.poll(wf.uuid, :tick) == 0
    assert runs(wf) == 5
  end

  test "on a schedule: wake-ups are ignored; a due minute starts a batch drained tick by tick" do
    # "* * * * *" is due every minute.
    wf = feed_workflow(%{"when" => "schedule", "when_cron" => "* * * * *"})

    assert Triggers.poll(wf.uuid, :wake) == 0
    assert Triggers.poll(wf.uuid, :tick) == 2
    # Same minute: not started again, but the batch goes on until empty.
    assert Triggers.poll(wf.uuid, :tick) == 2
    assert Triggers.poll(wf.uuid, :tick) == 1
    assert Triggers.poll(wf.uuid, :tick) == 0
    assert runs(wf) == 5

    state = PhoenixKitAutomation.Workflows.get(wf.uuid).trigger_state["feed"]
    assert state["draining"] == false
    assert state["cursor"] == 5
  end

  test "on a schedule that is not due, nothing is polled" do
    # 29 February at 00:00 on a Monday: rarely due.
    wf = feed_workflow(%{"when" => "schedule", "when_cron" => "0 0 29 2 1"})
    assert Triggers.poll(wf.uuid, :tick) == 0
    assert runs(wf) == 0
  end

  test "cron lines in words and back" do
    assert Cron.describe("0 3 * * *") == "Every day at 03:00"
    assert Cron.describe("30 9 * * 1") == "Every Monday at 09:30"
    assert Cron.describe("0 */6 * * *") == "Every 6 hours"
    assert Cron.describe("0 * * * *") == "Every hour"
    assert Cron.describe("*/5 * * * *") == "On the schedule */5 * * * *"
    assert Cron.build({:daily, "03:00"}) == "0 3 * * *"
    assert Cron.build({:weekly, 1, "09:30"}) == "30 9 * * 1"
    assert Cron.build({:hours, 6}) == "0 */6 * * *"
    assert Cron.valid?("0 3 * * *")
    refute Cron.valid?("not a cron")
  end
end
