defmodule PhoenixKitAutomation.EngineTest do
  use PhoenixKitAutomation.DataCase, async: false

  alias PhoenixKitAutomation.{Engine, Workflows}
  alias PhoenixKitAutomation.Schemas.Run

  @manual "automation.manual"

  defp run!(wf, input \\ %{}, opts \\ []) do
    {:ok, run} = Engine.start_run(wf, input, opts)
    drain()
    Workflows.get_run(run.uuid)
  end

  defp line, do: graph([{"s", @manual, %{}}, {"d", "test.double", %{}}], [{"s", "out", "d"}])

  defp asking,
    do: graph([{"s", @manual, %{}}, {"ask", "automation.approval", %{}}], [{"s", "out", "ask"}])

  defp waiting,
    do:
      graph([{"s", @manual, %{}}, {"w", "automation.wait", %{"minutes" => 60}}], [
        {"s", "out", "w"}
      ])

  defp step(run, node, occ \\ ""),
    do: run |> Workflows.steps() |> Enum.find(&(&1.node_id == node and &1.occurrence == occ))

  test "a straight line runs to the end, each node's result on the item" do
    wf =
      workflow(
        graph(
          [
            {"start", @manual, %{}},
            {"d1", "test.double", %{}},
            {"d2", "test.double", %{"field" => "d1"}}
          ],
          [{"start", "out", "d1"}, {"d1", "out", "d2"}]
        )
      )

    run = run!(wf, %{"n" => 5})
    assert run.status == "succeeded"
    assert step(run, "d2").output == %{"n" => 5, "d1" => 10, "d2" => 20}
    assert run.current_nodes == []
  end

  test "an If's untaken branch is skipped and a Merge below still fires" do
    rules = [%{"path" => "n", "op" => "gte", "value" => "7"}]

    wf =
      workflow(
        graph(
          [
            {"start", @manual, %{}},
            {"if", "automation.if", %{"rules" => rules}},
            {"big", "test.echo", %{"text" => "big {{ n }}"}},
            {"small", "test.echo", %{"text" => "small"}},
            {"m", "automation.merge", %{}}
          ],
          [
            {"start", "out", "if"},
            {"if", "true", "big"},
            {"if", "false", "small"},
            {"big", "out", "m"},
            {"small", "out", "m"}
          ]
        )
      )

    run = run!(wf, %{"n" => 9})
    assert run.status == "succeeded"
    assert step(run, "small").status == "skipped"
    assert step(run, "big").output["big"] == "big 9"
    assert step(run, "m").output["big"] == "big 9"

    # A missing value never passes a numeric rule (nil sorts above numbers in Erlang).
    run = run!(wf, %{})
    assert step(run, "big").status == "skipped"
    assert step(run, "small").status == "succeeded"
  end

  test "For each runs per element; Collect keeps live results in order, dropped ones out" do
    rules = [%{"path" => "element", "op" => "gt", "value" => "1"}]

    wf =
      workflow(
        graph(
          [
            {"start", @manual, %{}},
            {"each", "automation.for_each", %{"list" => "{{ nums }}", "as" => "element"}},
            {"keep", "automation.filter", %{"rules" => rules}},
            {"dbl", "test.double", %{"field" => "element"}},
            {"col", "automation.collect", %{"field" => "doubled", "pick" => "dbl"}},
            {"after", "test.echo", %{"text" => "{{ doubled | join: \",\" }}"}}
          ],
          [
            {"start", "out", "each"},
            {"each", "item", "keep"},
            {"keep", "out", "dbl"},
            {"dbl", "out", "col"},
            {"col", "out", "after"}
          ]
        )
      )

    run = run!(wf, %{"nums" => [3, 1, 2]})
    assert run.status == "succeeded"
    assert step(run, "dbl", "1").status == "skipped"
    assert step(run, "col").output["doubled"] == [6, 4]
    assert step(run, "after").output["after"] == "6,4"
    assert step(run, "col").output["nums"] == [3, 1, 2]

    run = run!(wf, %{"nums" => []})
    assert run.status == "succeeded"
    assert step(run, "col").output["doubled"] == []
  end

  test "a retryable error is tried again up to max_attempts" do
    wf = workflow(graph([{"s", @manual, %{}}, {"f", "test.flaky", %{}}], [{"s", "out", "f"}]))
    run = run!(wf)
    assert run.status == "succeeded"
    assert step(run, "f").attempt == 3
    assert step(run, "f").output["f"] == "worked on attempt 3"
  end

  test "a failure fails the run; retry_step and skip_step take it on" do
    wf =
      workflow(
        graph(
          [
            {"s", @manual, %{}},
            {"b", "test.boom", %{}},
            {"after", "test.echo", %{"text" => "x"}}
          ],
          [{"s", "out", "b"}, {"b", "out", "after"}]
        )
      )

    run = run!(wf)
    assert run.status == "failed"
    assert run.error["node"] == "b"
    assert step(run, "b").error["message"] =~ "kaboom"

    {:ok, _} = Engine.skip_step(step(run, "b"), nil, pass: true)
    drain()
    run = Workflows.get_run(run.uuid)
    assert run.status == "succeeded"
    assert step(run, "after").status == "succeeded"
    assert Enum.any?(Workflows.events(run), &(&1.kind == "step_skipped"))
  end

  test "a wired error port catches the failure and the run goes on" do
    wf =
      workflow(
        graph(
          [
            {"s", @manual, %{}},
            {"b", "test.boom", %{}},
            {"h", "test.echo", %{"text" => "{{ error.kind }}"}}
          ],
          [{"s", "out", "b"}, {"b", "error", "h"}]
        )
      )

    run = run!(wf)
    assert run.status == "succeeded"
    assert step(run, "h").output["h"] == "raised"
  end

  test "pause holds, step releases one, resume releases all" do
    wf =
      workflow(
        graph(
          [
            {"s", @manual, %{}},
            {"a", "test.double", %{}},
            {"b", "test.double", %{"field" => "a"}}
          ],
          [{"s", "out", "a"}, {"a", "out", "b"}]
        )
      )

    {:ok, run} = Engine.start_run(wf, %{"n" => 1})
    {:ok, _} = Engine.pause(run)
    drain()
    run = Workflows.get_run(run.uuid)
    assert run.status == "paused"
    assert step(run, "a").status == "ready"

    {:ok, _} = Engine.step(run)
    drain()
    run = Workflows.get_run(run.uuid)
    assert step(run, "a").status == "succeeded"
    assert step(run, "b").status == "ready"
    assert run.status == "paused"

    # Edit the held step before it runs.
    {:ok, _} =
      Engine.edit_step(step(run, "b"), %{override: %{"field" => "n"}, input: %{"n" => 50}})

    {:ok, _} = Engine.resume(run)
    drain()
    run = Workflows.get_run(run.uuid)
    assert run.status == "succeeded"
    assert step(run, "b").output["b"] == 100
  end

  test "Ask a person waits for a decision" do
    wf =
      workflow(
        graph(
          [
            {"s", @manual, %{}},
            {"ask", "automation.approval", %{}},
            {"yes", "test.echo", %{"text" => "approved"}},
            {"no", "test.echo", %{"text" => "rejected"}}
          ],
          [{"s", "out", "ask"}, {"ask", "approved", "yes"}, {"ask", "rejected", "no"}]
        )
      )

    run = run!(wf)
    assert run.status == "running"
    assert step(run, "ask").status == "waiting"
    assert run.current_nodes == ["ask"]

    {:ok, _} = Engine.decide(step(run, "ask"), "rejected", nil, "not this one")
    drain()
    run = Workflows.get_run(run.uuid)
    assert run.status == "succeeded"
    assert step(run, "no").status == "succeeded"
    assert step(run, "yes").status == "skipped"
    assert step(run, "no").input["decision"]["note"] == "not this one"
  end

  test "costs add up on the run and a budget stops it" do
    g =
      graph(
        [{"s", @manual, %{}}, {"c1", "test.costly", %{}}, {"c2", "test.costly", %{}}],
        [{"s", "out", "c1"}, {"c1", "out", "c2"}]
      )

    run = run!(workflow(g))
    assert Decimal.equal?(run.cost, Decimal.new("1.5"))

    run = run!(workflow(g, %{"budget" => "1.00"}))
    assert run.status == "failed"
    assert run.error["error"]["kind"] == "budget"
  end

  test "a failed step's cost is the step's and the run's" do
    Application.put_env(:phoenix_kit_automation, :test_pid, self())
    on_exit(fn -> Application.delete_env(:phoenix_kit_automation, :test_pid) end)

    g =
      graph(
        [{"s", @manual, %{}}, {"c1", "test.costly", %{}}, {"f", "test.costly_fail", %{}}],
        [{"s", "out", "c1"}, {"c1", "out", "f"}]
      )

    run = run!(workflow(g))
    assert_received {:error_cost, true}
    assert run.status == "failed"
    assert Decimal.equal?(step(run, "f").cost, Decimal.new("0.25"))
    assert Decimal.equal?(run.cost, Decimal.new("1.0"))
  end

  test "a failed attempt's cost stays counted when a later attempt succeeds" do
    g = graph([{"s", @manual, %{}}, {"c", "test.costly_flaky", %{}}], [{"s", "out", "c"}])

    run = run!(workflow(g))
    assert run.status == "succeeded"
    assert Decimal.equal?(run.cost, Decimal.new("0.75"))
    # The step's cost is its attempts' together, as the run's is.
    assert Decimal.equal?(step(run, "c").cost, Decimal.new("0.75"))
  end

  test "an error with more than a cost beside it is a bad return, not retried" do
    g = graph([{"s", @manual, %{}}, {"o", "test.odd_error_meta", %{}}], [{"s", "out", "o"}])

    run = run!(workflow(g))
    assert run.status == "failed"
    assert step(run, "o").attempt == 1
  end

  test "a node that takes too long fails by its timeout" do
    wf =
      workflow(graph([{"s", @manual, %{}}, {"slow", "test.slow", %{}}], [{"s", "out", "slow"}]))

    run = run!(wf)
    assert run.status == "failed"
    assert step(run, "slow").error["kind"] == "timeout"
  end

  describe "max_concurrency" do
    test "queues runs that would work while the slots are taken" do
      wf = workflow(line(), %{"max_concurrency" => 1})

      # Not drained: the first run's step is ready, so it is working.
      {:ok, first} = Engine.start_run(wf, %{"n" => 1})
      {:ok, second} = Engine.start_run(wf, %{"n" => 2})
      assert Workflows.get_run(first.uuid).status == "running"
      assert Workflows.get_run(second.uuid).status == "queued"

      drain()
      assert Workflows.get_run(first.uuid).status == "succeeded"
      assert Workflows.get_run(second.uuid).status == "succeeded"
    end

    test "a run at a Wait keeps its slot" do
      wf = workflow(waiting(), %{"max_concurrency" => 1})
      {:ok, first} = Engine.start_run(wf, %{})
      {:ok, second} = Engine.start_run(wf, %{})
      drain()
      assert step(first, "w").status == "waiting"
      assert Workflows.get_run(second.uuid).status == "queued"
      assert :ok = Engine.tick()
      assert Workflows.get_run(second.uuid).status == "queued"
    end

    test "a run waiting for a person frees its slot, and the queued run starts" do
      wf = workflow(asking(), %{"max_concurrency" => 1})
      {:ok, first} = Engine.start_run(wf, %{})
      {:ok, second} = Engine.start_run(wf, %{})
      assert Workflows.get_run(second.uuid).status == "queued"

      # The first reaches "Ask a person": the second starts then, not at
      # the next tick.
      drain()
      assert step(first, "ask").status == "waiting"
      assert Workflows.get_run(second.uuid).status == "running"
      assert step(second, "ask").status == "waiting"
      assert Engine.waiting_for_person?(Workflows.get_run(first.uuid))
    end

    test "an answered run carries on at once, over the limit, and finishes" do
      g =
        graph(
          [{"s", @manual, %{}}, {"ask", "automation.approval", %{}}, {"d", "test.double", %{}}],
          [{"s", "out", "ask"}, {"ask", "approved", "d"}]
        )

      wf = workflow(g, %{"max_concurrency" => 1})
      {:ok, first} = Engine.start_run(wf, %{"n" => 1})
      {:ok, second} = Engine.start_run(wf, %{"n" => 2})
      drain()

      # Working (not drained), so the fourth queues.
      {:ok, third} = Engine.start_run(wf, %{"n" => 3})
      {:ok, fourth} = Engine.start_run(wf, %{"n" => 4})
      assert Workflows.get_run(fourth.uuid).status == "queued"

      {:ok, _} = Engine.decide(step(first, "ask"), "approved")
      {:ok, _} = Engine.decide(step(second, "ask"), "approved")
      assert step(first, "d").status == "ready"
      assert step(second, "d").status == "ready"
      assert Workflows.get_run(fourth.uuid).status == "queued"

      drain()
      assert Workflows.get_run(first.uuid).status == "succeeded"
      assert step(first, "d").output["d"] == 2
      assert Workflows.get_run(second.uuid).status == "succeeded"
      assert step(third, "ask").status == "waiting"
      assert Workflows.get_run(fourth.uuid).status == "running"
    end

    test "a run whose last working branch ends while another waits for a person frees its slot" do
      g =
        graph(
          [{"s", @manual, %{}}, {"ask", "automation.approval", %{}}, {"d", "test.double", %{}}],
          [{"s", "out", "ask"}, {"s", "out", "d"}]
        )

      wf = workflow(g, %{"max_concurrency" => 1})
      {:ok, first} = Engine.start_run(wf, %{"n" => 1})
      {:ok, second} = Engine.start_run(wf, %{"n" => 2})
      drain()
      assert step(first, "d").status == "succeeded"
      assert step(first, "ask").status == "waiting"
      assert Workflows.get_run(second.uuid).status == "running"
    end

    test "a branch still working holds the slot while another waits for a person" do
      g =
        graph(
          [
            {"s", @manual, %{}},
            {"ask", "automation.approval", %{}},
            {"w", "automation.wait", %{"minutes" => 60}}
          ],
          [{"s", "out", "ask"}, {"s", "out", "w"}]
        )

      wf = workflow(g, %{"max_concurrency" => 1})
      {:ok, first} = Engine.start_run(wf, %{})
      {:ok, second} = Engine.start_run(wf, %{})
      drain()
      assert step(first, "ask").status == "waiting"
      refute Engine.waiting_for_person?(Workflows.get_run(first.uuid))
      assert Workflows.get_run(second.uuid).status == "queued"
    end

    test "max_waiting stops admission while that many wait for a person" do
      wf = workflow(asking(), %{"max_concurrency" => 1, "max_waiting" => 2})
      runs = for _ <- 1..4, do: elem(Engine.start_run(wf, %{}), 1)
      drain()

      assert Enum.map(runs, &Workflows.get_run(&1.uuid).status) ==
               ["running", "running", "queued", "queued"]

      assert :ok = Engine.tick()
      assert Workflows.get_run(Enum.at(runs, 2).uuid).status == "queued"

      {:ok, _} = Engine.decide(step(hd(runs), "ask"), "approved")
      drain()
      assert Workflows.get_run(hd(runs).uuid).status == "succeeded"
      assert Workflows.get_run(Enum.at(runs, 2).uuid).status == "running"
      assert Workflows.get_run(Enum.at(runs, 3).uuid).status == "queued"
    end

    test "the tick starts runs queued behind ones that wait for a person (a stuck install)" do
      wf = workflow(asking(), %{"max_concurrency" => 1})
      {:ok, first} = Engine.start_run(wf, %{})
      drain()

      # As older code left it: queued behind a run waiting for a person,
      # with nothing calling admit/1 since.
      now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

      stuck =
        Repo.insert!(%Run{
          workflow_uuid: wf.uuid,
          version_uuid: first.version_uuid,
          status: "queued",
          trigger: first.trigger,
          input: %{},
          inserted_at: now,
          updated_at: now
        })

      assert :ok = Engine.tick()
      assert Workflows.get_run(stuck.uuid).status == "running"
    end
  end

  test "a dedupe key starts one run" do
    wf = workflow(graph([{"s", @manual, %{}}], []))
    assert {:ok, _} = Engine.start_run(wf, %{}, dedupe_key: "media:1")
    assert {:error, :duplicate} = Engine.start_run(wf, %{}, dedupe_key: "media:1")
  end

  test "rerun_from starts a new run at a node with the item it got" do
    wf =
      workflow(
        graph(
          [
            {"s", @manual, %{}},
            {"a", "test.double", %{}},
            {"b", "test.double", %{"field" => "a"}}
          ],
          [{"s", "out", "a"}, {"a", "out", "b"}]
        )
      )

    run = run!(wf, %{"n" => 2})
    {:ok, again} = Engine.rerun_from(run, "b")
    drain()
    again = Workflows.get_run(again.uuid)
    assert again.status == "succeeded"
    assert again.parent_run_uuid == run.uuid
    assert step(again, "a") == nil
    assert step(again, "b").output["b"] == 8
  end

  test "rerun_from with override changes that node's settings in the new run" do
    wf =
      workflow(
        graph(
          [
            {"s", @manual, %{}},
            {"a", "test.double", %{}},
            {"b", "test.double", %{"field" => "a"}}
          ],
          [{"s", "out", "a"}, {"a", "out", "b"}]
        )
      )

    run = run!(wf, %{"n" => 2})
    {:ok, again} = Engine.rerun_from(run, "b", override: %{"field" => "n"})
    drain()
    again = Workflows.get_run(again.uuid)
    assert step(again, "b").output["b"] == 4
  end

  test "a breakpoint pauses the run before the node; step and resume go on" do
    g =
      graph(
        [
          {"s", @manual, %{}},
          {"a", "test.double", %{}},
          {"b", "test.double", %{"field" => "a"}},
          {"c", "test.double", %{"field" => "b"}}
        ],
        [{"s", "out", "a"}, {"a", "out", "b"}, {"b", "out", "c"}]
      )

    # Marked in the graph: every run of it stops there.
    nodes =
      Enum.map(g["nodes"], &if(&1["id"] == "b", do: Map.put(&1, "breakpoint", true), else: &1))

    wf = workflow(%{g | "nodes" => nodes})

    run = run!(wf, %{"n" => 1})
    assert run.status == "paused"
    assert run.breakpoints == ["b"]
    assert step(run, "a").status == "succeeded"
    assert step(run, "b").status == "ready"

    # Set on a live run: pause at c too.
    {:ok, _} = Engine.set_breakpoints(run, ["b", "c"])
    {:ok, _} = Engine.resume(Workflows.get_run(run.uuid))
    drain()
    run = Workflows.get_run(run.uuid)
    assert run.status == "paused"
    assert step(run, "b").status == "succeeded"
    assert step(run, "c").status == "ready"

    {:ok, _} = Engine.step(run)
    drain()
    run = Workflows.get_run(run.uuid)
    assert run.status == "succeeded"
    assert step(run, "c").output["c"] == 8
    assert Enum.any?(Workflows.events(run), &(&1.kind == "breakpoint"))
  end

  test "cancel stops a run and frees its slot" do
    wf =
      workflow(
        graph([{"s", @manual, %{}}, {"ask", "automation.approval", %{}}], [{"s", "out", "ask"}])
      )

    run = run!(wf)
    {:ok, run} = Engine.cancel(run)
    assert run.status == "cancelled"
    assert step(run, "ask").status == "cancelled"
    assert {:error, {:not_allowed, "cancelled"}} = Engine.pause(run)
  end

  test "json_safe turns a bitstring that is not whole bytes into text" do
    assert Engine.json_safe(%{"payload" => <<1::1>>, "b" => <<255, 1::3>>}) ==
             %{"payload" => "<1 bits>", "b" => "<11 bits>"}

    assert is_binary(JSON.encode!(Engine.json_safe(%{"payload" => <<1::1>>})))
  end

  test "json_safe turns a key that is no text, or not UTF-8, into text" do
    safe = Engine.json_safe(%{<<255>> => 1, {:a, 1} => 2, "a\u0000b" => 3, 7 => 4})
    assert safe == %{"0xff" => 1, "{:a, 1}" => 2, "ab" => 3, "7" => 4}
    assert is_binary(JSON.encode!(safe))

    # Two keys of bytes stay two keys, and a key with a text form keeps it.
    assert Engine.json_safe(%{<<255>> => 1, <<254>> => 2}) == %{"0xff" => 1, "0xfe" => 2}

    assert Engine.json_safe(%{~D[2026-12-24] => 1, Decimal.new("1.5") => 2, a: 3}) ==
             %{"2026-12-24" => 1, "1.5" => 2, "a" => 3}
  end

  test "a trigger item's key becomes text its run can store" do
    assert PhoenixKitAutomation.Triggers.key_text("feed:1") == "feed:1"
    assert PhoenixKitAutomation.Triggers.key_text("a\u0000b") == "ab"
    assert PhoenixKitAutomation.Triggers.key_text(<<255, 1>>) == "0xff01"
    assert PhoenixKitAutomation.Triggers.key_text(42) == "42"
    assert PhoenixKitAutomation.Triggers.key_text(%{id: 1}) == "%{id: 1}"
    # A key with a text form keeps it: it is the key it was under `to_string/1`.
    assert PhoenixKitAutomation.Triggers.key_text(~D[2026-12-24]) == "2026-12-24"
    assert PhoenixKitAutomation.Triggers.key_text(Decimal.new("1.5")) == "1.5"
    assert PhoenixKitAutomation.Triggers.key_text(:a) == "a"
    assert PhoenixKitAutomation.Triggers.key_text(~c"abc") == "abc"
    assert PhoenixKitAutomation.Triggers.key_text({:a, 1}) == "{:a, 1}"
    assert PhoenixKitAutomation.Triggers.key_text(<<1::1>>) == "<<1::size(1)>>"
  end

  test "json_safe keeps what JSON can hold" do
    assert Engine.json_safe(%{a: {:ok, 1}, b: <<255, 0>>, c: Decimal.new("1.5"), d: :x}) ==
             %{"a" => ["ok", 1], "b" => "<2 bytes>", "c" => "1.5", "d" => "x"}
  end

  test "runs are listed live and finished" do
    wf =
      workflow(
        graph([{"s", @manual, %{}}, {"ask", "automation.approval", %{}}], [{"s", "out", "ask"}])
      )

    run = run!(wf)
    assert [%Run{uuid: uuid}] = Workflows.live_runs(workflow: wf.uuid)
    assert uuid == run.uuid
  end

  test "carrying on a failed run brings back the branches its failure cancelled" do
    wf =
      workflow(
        graph(
          [{"s", @manual, %{}}, {"ask", "automation.approval", %{}}, {"b", "test.boom", %{}}],
          [{"s", "out", "ask"}, {"s", "out", "b"}]
        )
      )

    run = run!(wf)
    assert run.status == "failed"
    assert step(run, "ask").status == "cancelled"

    {:ok, _} = Engine.skip_step(step(run, "b"), nil, pass: true)
    drain()
    run = Workflows.get_run(run.uuid)

    # Not "succeeded" with a branch never run: the approval waits again.
    assert run.status == "running"
    assert step(run, "ask").status == "waiting"
  end

  test "rerun_from refuses a node that isn't there or runs inside a For each" do
    wf =
      workflow(
        graph(
          [
            {"start", @manual, %{}},
            {"each", "automation.for_each", %{"list" => "{{ nums }}", "as" => "element"}},
            {"dbl", "test.double", %{"field" => "element"}},
            {"col", "automation.collect", %{"field" => "doubled", "pick" => "dbl"}}
          ],
          [{"start", "out", "each"}, {"each", "item", "dbl"}, {"dbl", "out", "col"}]
        )
      )

    run = run!(wf, %{"nums" => [1, 2]})
    assert {:error, :no_such_node} = Engine.rerun_from(run, "nope")
    assert {:error, :inside_loop} = Engine.rerun_from(run, "dbl")
    assert {:ok, _} = Engine.rerun_from(run, "each")
  end

  test "a Collect straight after its For each is refused" do
    g =
      graph(
        [
          {"start", @manual, %{}},
          {"each", "automation.for_each", %{"list" => "{{ nums }}"}},
          {"col", "automation.collect", %{}}
        ],
        [{"start", "out", "each"}, {"each", "item", "col"}]
      )

    assert {:error, [{"col", "Put at least one node between" <> _}]} =
             PhoenixKitAutomation.Graph.validate(g)
  end
end
