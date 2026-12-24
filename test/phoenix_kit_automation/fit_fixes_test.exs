defmodule PhoenixKitAutomation.FitFixesTest do
  @moduledoc """
  Fixes from running THE BANK's indexing pipeline on the modules: a node
  gets the run's whole budget beside what is left of it, and a trigger's
  cursor does not move past an item whose run could not start.
  """

  use PhoenixKitAutomation.DataCase, async: false

  @moduletag :capture_log

  import Ecto.Query

  alias PhoenixKitAutomation.{Engine, Triggers, Workflows}
  alias PhoenixKitAutomation.Schemas.Version

  @manual "automation.manual"

  test "a node gets the run's whole budget and what is left of it" do
    wf =
      workflow(
        graph(
          [{"s", @manual, %{}}, {"c", "test.costly", %{}}, {"b", "test.ctx_budget", %{}}],
          [{"s", "out", "c"}, {"c", "out", "b"}]
        ),
        %{"budget" => "2.00"}
      )

    {:ok, run} = Engine.start_run(wf, %{})
    drain()
    run = Workflows.get_run(run.uuid)
    assert run.status == "succeeded"

    out = run |> Workflows.steps() |> Enum.find(&(&1.node_id == "b")) |> Map.get(:output)
    assert Decimal.equal?(Decimal.new(out["b"]["budget"]), Decimal.new("2.00"))
    assert Decimal.equal?(Decimal.new(out["b"]["left"]), Decimal.new("1.25"))
  end

  test "without a budget both are nil" do
    wf =
      workflow(graph([{"s", @manual, %{}}, {"b", "test.ctx_budget", %{}}], [{"s", "out", "b"}]))

    {:ok, run} = Engine.start_run(wf, %{})
    drain()
    out = run |> Workflows.steps() |> Enum.find(&(&1.node_id == "b")) |> Map.get(:output)
    assert out["b"] == %{"budget" => nil, "left" => nil}
  end

  describe "a trigger whose run cannot start" do
    setup do
      Application.put_env(:phoenix_kit_automation, :test_feed, [1, 2, 3])

      on_exit(fn ->
        Application.delete_env(:phoenix_kit_automation, :test_feed)
        Application.delete_env(:phoenix_kit_automation, :break_start)
      end)

      wf =
        workflow(
          graph(
            [{"feed", "test.breaking_feed", %{}}, {"e", "test.echo", %{"text" => "hi"}}],
            [{"feed", "out", "e"}]
          )
        )

      %{wf: wf}
    end

    test "keeps its cursor, and the items start once runs can start again", %{wf: wf} do
      # The workflow's version disappears between the poll and the start:
      # `start_run/3` answers `{:error, :version_not_found}`.
      Application.put_env(:phoenix_kit_automation, :break_start, fn ctx ->
        Engine.repo().delete_all(from(v in Version, where: v.workflow_uuid == ^ctx.workflow_uuid))
      end)

      assert Triggers.poll(wf.uuid, :tick) == 0
      refute get_in(Workflows.get(wf.uuid).trigger_state, ["feed", "cursor"])

      Application.delete_env(:phoenix_kit_automation, :break_start)
      {:ok, wf} = Workflows.activate(Workflows.get(wf.uuid))

      assert Triggers.poll(wf.uuid, :tick) == 2
      assert Triggers.poll(wf.uuid, :tick) == 1
      assert length(Workflows.runs(workflow: wf.uuid, limit: 10)) == 3
      assert Workflows.get(wf.uuid).trigger_state["feed"]["cursor"] == 3
    end

    test "the hold is recorded for the editor, and cleared once the items start", %{wf: wf} do
      Application.put_env(:phoenix_kit_automation, :break_start, fn ctx ->
        Engine.repo().delete_all(from(v in Version, where: v.workflow_uuid == ^ctx.workflow_uuid))
      end)

      assert Triggers.poll(wf.uuid, :tick) == 0

      assert %{"feed" => %{"key" => "feed:1", "reason" => reason, "since" => since}} =
               Triggers.stuck(Workflows.get(wf.uuid))

      assert is_binary(reason) and is_binary(since)

      # Held again by the same item: the time it started is kept.
      {:ok, _} = Workflows.activate(Workflows.get(wf.uuid))
      assert Triggers.poll(wf.uuid, :tick) == 0
      assert %{"feed" => %{"since" => ^since}} = Triggers.stuck(Workflows.get(wf.uuid))

      Application.delete_env(:phoenix_kit_automation, :break_start)
      {:ok, wf} = Workflows.activate(Workflows.get(wf.uuid))
      assert Triggers.poll(wf.uuid, :tick) == 2
      assert Triggers.stuck(Workflows.get(wf.uuid)) == %{}
    end

    test "an item seen before does not hold the cursor back", %{wf: wf} do
      assert Triggers.poll(wf.uuid, :tick) == 2
      # Back to the start: items 1 and 2 already have runs.
      wf = Workflows.get(wf.uuid)
      state = put_in(wf.trigger_state, ["feed", "cursor"], nil)
      wf |> Ecto.Changeset.change(trigger_state: state) |> Engine.repo().update!()

      assert Triggers.poll(wf.uuid, :tick) == 0
      assert Workflows.get(wf.uuid).trigger_state["feed"]["cursor"] == 2
      assert Triggers.poll(wf.uuid, :tick) == 1
    end
  end

  test "Try failed items again gives an item three runs, not one per poll for ever" do
    Application.put_env(:phoenix_kit_automation, :test_feed, ["a_%"])
    on_exit(fn -> Application.delete_env(:phoenix_kit_automation, :test_feed) end)

    wf =
      workflow(
        graph([{"feed", "test.feed", %{}}, {"b", "test.boom", %{}}], [{"feed", "out", "b"}]),
        %{"retry_failed_items" => true}
      )

    starts =
      for _ <- 1..5 do
        n = Triggers.poll(wf.uuid, :tick)
        drain()
        wf = Workflows.get(wf.uuid)
        state = put_in(wf.trigger_state, ["feed", "cursor"], nil)
        wf |> Ecto.Changeset.change(trigger_state: state) |> Engine.repo().update!()
        n
      end

    assert starts == [1, 1, 1, 0, 0]
  end

  test "the engine's own reasons read as words" do
    for reason <- [
          {:fatal, {:stopped, "No picture"}},
          :lease_expired,
          {:fatal, :unknown_node_type},
          {:fatal, {:unknown_port, "maybe"}},
          {:fatal, {:not_a_list, "x"}},
          {:exit, ":killed"},
          {:throw, ":oops"},
          {:fatal, :workflow_not_found}
        ] do
      message = Engine.describe_error(reason)["message"]
      refute message =~ "Unexpected error", inspect(reason)
      refute message =~ "{", inspect(reason)
    end

    assert Engine.describe_error({:fatal, {:stopped, "No picture"}})["message"] == "No picture"

    # A node's own `{:not_a_list, value}` with a value that is no text still reads.
    assert Engine.describe_error({:fatal, {:not_a_list, %{"x" => 1}}})["message"] ==
             ~s(Not a list: %{"x" => 1})
  end
end
