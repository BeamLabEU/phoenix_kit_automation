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

  # Writes a hold into the workflow's trigger state, as a poll would have.
  defp put_hold(wf, node_id, hold) do
    wf = Workflows.get(wf.uuid)
    node_state = Map.put(wf.trigger_state[node_id] || %{}, "stuck", hold)
    state = Map.put(wf.trigger_state || %{}, node_id, node_state)
    wf |> Ecto.Changeset.change(trigger_state: state) |> Engine.repo().update!()
  end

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

      # A tag, never the reason itself (a reason can carry the item's values).
      assert reason == "version_not_found"
      assert {:ok, _, _} = DateTime.from_iso8601(since)

      # Held again by the same item: the time it started is kept.
      {:ok, _} = Workflows.activate(Workflows.get(wf.uuid))
      assert Triggers.poll(wf.uuid, :tick) == 0
      assert %{"feed" => %{"since" => ^since}} = Triggers.stuck(Workflows.get(wf.uuid))

      Application.delete_env(:phoenix_kit_automation, :break_start)
      {:ok, wf} = Workflows.activate(Workflows.get(wf.uuid))
      assert Triggers.poll(wf.uuid, :tick) == 2
      assert Triggers.stuck(Workflows.get(wf.uuid)) == %{}
    end

    test "the same item held for another reason keeps its time; another item starts a new one",
         %{wf: wf} do
      break = fn ctx ->
        Engine.repo().delete_all(from(v in Version, where: v.workflow_uuid == ^ctx.workflow_uuid))
      end

      Application.put_env(:phoenix_kit_automation, :break_start, break)
      long_ago = "2020-01-01T00:00:00Z"

      put_hold(wf, "feed", %{"key" => "feed:1", "reason" => "other", "since" => long_ago})
      assert Triggers.poll(wf.uuid, :tick) == 0

      assert Triggers.stuck(Workflows.get(wf.uuid)) ==
               %{
                 "feed" => %{
                   "key" => "feed:1",
                   "reason" => "version_not_found",
                   "since" => long_ago
                 }
               }

      {:ok, _} = Workflows.activate(Workflows.get(wf.uuid))
      put_hold(wf, "feed", %{"key" => "feed:0", "reason" => "other", "since" => long_ago})
      assert Triggers.poll(wf.uuid, :tick) == 0

      assert %{"feed" => %{"key" => "feed:1", "since" => since}} =
               Triggers.stuck(Workflows.get(wf.uuid))

      assert since != long_ago
    end

    test "a poll whose items all start leaves a hold another poll recorded meanwhile", %{wf: wf} do
      put_hold(wf, "feed", %{
        "key" => "feed:9",
        "reason" => "a",
        "since" => "2020-01-01T00:00:00Z"
      })

      newer = %{"key" => "feed:8", "reason" => "b", "since" => "2021-01-01T00:00:00Z"}

      # Between this poll's read of the workflow and its starts, another poll records its own hold.
      Application.put_env(:phoenix_kit_automation, :break_start, fn _ctx ->
        put_hold(wf, "feed", newer)
      end)

      assert Triggers.poll(wf.uuid, :tick) == 2
      assert Triggers.stuck(Workflows.get(wf.uuid)) == %{"feed" => newer}

      # The next poll reads that hold, starts its items, and clears it.
      Application.delete_env(:phoenix_kit_automation, :break_start)
      assert Triggers.poll(wf.uuid, :tick) == 1
      assert Triggers.stuck(Workflows.get(wf.uuid)) == %{}
    end

    test "a hold of a trigger that is no longer polled goes, and a paused workflow shows none",
         %{wf: wf} do
      hold = %{"key" => "k", "reason" => "a", "since" => "2020-01-01T00:00:00Z"}
      put_hold(wf, "gone", hold)
      put_hold(wf, "feed", hold)

      paused = %{Workflows.get(wf.uuid) | status: "paused"}
      assert Triggers.stuck(paused) == %{}
      assert Map.keys(Triggers.stuck(Workflows.get(wf.uuid))) == ["feed", "gone"]

      # Nothing to start (the feed is empty), so the polled trigger's own hold is
      # cleared the usual way; "gone" is no trigger of the graph any more.
      Application.put_env(:phoenix_kit_automation, :test_feed, [])

      assert Triggers.poll(wf.uuid, :tick) == 0
      state = Workflows.get(wf.uuid).trigger_state
      assert Triggers.stuck(Workflows.get(wf.uuid)) == %{}
      assert Map.has_key?(state, "gone")
    end

    test "on a schedule, a start that fails keeps the batch open and counts the failed poll" do
      wf =
        workflow(
          graph(
            [
              {"feed", "test.breaking_feed", %{"when" => "schedule", "when_cron" => "* * * * *"}},
              {"e", "test.echo", %{"text" => "hi"}}
            ],
            [{"feed", "out", "e"}]
          )
        )

      Application.put_env(:phoenix_kit_automation, :break_start, fn ctx ->
        Engine.repo().delete_all(from(v in Version, where: v.workflow_uuid == ^ctx.workflow_uuid))
      end)

      assert Triggers.poll(wf.uuid, :tick) == 0
      state = Workflows.get(wf.uuid).trigger_state["feed"]
      assert state["fails"] == 1
      assert state["draining"] == true
      refute state["cursor"]
      assert %{"feed" => %{"key" => "feed:1"}} = Triggers.stuck(Workflows.get(wf.uuid))

      Application.delete_env(:phoenix_kit_automation, :break_start)
      {:ok, wf} = Workflows.activate(Workflows.get(wf.uuid))
      assert Triggers.poll(wf.uuid, :tick) == 2
      assert Workflows.get(wf.uuid).trigger_state["feed"]["cursor"] == 2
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
    # Two items, one's key a LIKE pattern for the other's: each is counted by its
    # own key alone, so each gets its three runs.
    Application.put_env(:phoenix_kit_automation, :test_feed, ["a_%", "abc"])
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

    assert starts == [2, 2, 2, 0, 0]

    assert Workflows.runs(workflow: wf.uuid, limit: 10) |> Enum.frequencies_by(& &1.title) ==
             %{"Item a_%" => 3, "Item abc" => 3}
  end

  describe "a trigger item of any shape" do
    setup do
      on_exit(fn -> Application.delete_env(:phoenix_kit_automation, :raw_items) end)

      wf =
        workflow(
          graph(
            [{"feed", "test.raw_feed", %{}}, {"e", "test.echo", %{"text" => "hi"}}],
            [{"feed", "out", "e"}]
          )
        )

      %{wf: wf}
    end

    defp raw(items), do: Application.put_env(:phoenix_kit_automation, :raw_items, items)

    defp runs_by_key(wf),
      do: Map.new(Workflows.runs(workflow: wf.uuid, limit: 50), &{&1.dedupe_key, &1})

    test "starts its run whatever its key, title and data are", %{wf: wf} do
      family = String.duplicate("\u{1F468}\u200D\u{1F469}\u200D\u{1F467}", 300)

      raw([
        %{key: <<255, 1>>, data: %{}},
        %{key: ~D[2026-12-24], data: %{}},
        %{key: Decimal.new("1.5"), data: %{}},
        %{key: "nul", title: "re\u0000port", data: %{}},
        %{key: "bytes", title: <<255, 1>>, data: %{}},
        %{key: "map", title: %{a: 1}, data: %{}},
        %{key: "long", title: family, data: %{}},
        %{key: "text", data: "just text"},
        %{key: "list", data: [1, 2]},
        %{key: "odd", data: %{"p" => <<1::1>>, {:a, 1} => 2, ~D[2026-12-24] => 3}}
      ])

      assert Triggers.poll(wf.uuid, :tick) == 10
      assert Triggers.stuck(Workflows.get(wf.uuid)) == %{}
      runs = runs_by_key(wf)

      # A key with a text form keeps it (it is the key it was before); bytes are hex.
      assert Map.has_key?(runs, "0xff01")
      assert Map.has_key?(runs, "2026-12-24")
      assert Map.has_key?(runs, to_string(Decimal.new("1.5")))

      assert runs["nul"].title == "report"
      assert runs["bytes"].title == "<2 bytes>"
      assert runs["map"].title == "%{a: 1}"
      assert length(String.codepoints(runs["long"].title)) == 300

      assert runs["text"].input == %{"value" => "just text"}
      assert runs["list"].input == %{"value" => [1, 2]}
      assert runs["odd"].input == %{"p" => "<1 bits>", "{:a, 1}" => 2, "2026-12-24" => 3}
    end

    test "whose start raises is held like any other, and starts once it can", %{wf: wf} do
      # An improper list is nothing JSON can carry: the run's start raises.
      # (A port did this before json_safe/1 learned ports.)
      raw([%{key: "p1", data: %{"bad" => [1 | 2]}}, %{key: "p2", data: %{}}])

      assert Triggers.poll(wf.uuid, :tick) == 1
      state = Workflows.get(wf.uuid)
      refute get_in(state.trigger_state, ["feed", "cursor"])
      assert %{"feed" => %{"key" => "p1", "reason" => reason}} = Triggers.stuck(state)
      # The kind of what was raised, not its message.
      assert reason =~ ~r/^[A-Z][A-Za-z.]+$/

      raw([%{key: "p1", data: %{}}, %{key: "p2", data: %{}}])
      assert Triggers.poll(wf.uuid, :tick) == 1
      assert Triggers.stuck(Workflows.get(wf.uuid)) == %{}
      assert Workflows.get(wf.uuid).trigger_state["feed"]["cursor"] == 2
    end
  end

  test "the engine's own reasons read as words" do
    for {reason, words} <- [
          {{:fatal, {:stopped, "No picture"}}, "No picture"},
          {{:fatal, {:stopped, ""}}, "Stopped by a Fail node"},
          {:lease_expired, "The step stopped answering (its worker was lost)"},
          {{:fatal, :unknown_node_type}, "This kind of node is not installed"},
          {{:fatal, {:unknown_port, "maybe"}},
           "The node answered on an output it does not have: maybe"},
          {{:fatal, {:not_a_list, "x"}}, "Not a list: x"},
          {{:exit, ":killed"}, "The node crashed: :killed"},
          {{:throw, ":oops"}, "The node threw: :oops"},
          {{:fatal, :workflow_not_found}, "The workflow to run does not exist"},
          {:duplicate, "This item already has a run"},
          {:no_trigger, "The workflow has no trigger"},
          {:version_not_found, "The workflow's version is gone"}
        ] do
      assert Engine.describe_error(reason)["message"] == words
    end

    assert Engine.describe_error({:fatal, {:stopped, "No picture"}})["message"] == "No picture"

    # A node's own `{:not_a_list, value}` with a value that is no text still reads.
    assert Engine.describe_error({:fatal, {:not_a_list, %{"x" => 1}}})["message"] ==
             ~s(Not a list: %{"x" => 1})
  end
end
