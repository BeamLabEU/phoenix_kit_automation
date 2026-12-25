defmodule PhoenixKitAutomation.PR1ReviewTest do
  @moduledoc "Regressions found reviewing PR #1 (dev_docs/pull_requests/2026/1-automation-module)."
  use PhoenixKitAutomation.LiveCase, async: false

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Engine, Graph, Triggers, Workflows}
  alias PhoenixKitAutomation.Test.Repo
  alias PhoenixKitAutomation.Workers.{Poll, Tick}

  @manual "automation.manual"

  defp reload(run), do: Workflows.get_run(run.uuid)

  defp step(run, node),
    do: run |> Workflows.steps() |> Enum.find(&(&1.node_id == node))

  defp feed(items) do
    Application.put_env(:phoenix_kit_automation, :test_feed, items)
    on_exit(fn -> Application.delete_env(:phoenix_kit_automation, :test_feed) end)
  end

  defp feed_graph(node \\ "test.echo"),
    do: graph([{"feed", "test.feed", %{}}, {"n", node, %{}}], [{"feed", "out", "n"}])

  defp past(seconds),
    do: NaiveDateTime.utc_now() |> NaiveDateTime.add(-seconds) |> NaiveDateTime.truncate(:second)

  defp error_routed_run do
    wf =
      workflow(
        graph(
          [
            {"s", @manual, %{}},
            {"b", "test.boom", %{}},
            {"h", "automation.approval", %{}},
            {"ok", "test.echo", %{"text" => "ok"}}
          ],
          [{"s", "out", "b"}, {"b", "error", "h"}, {"b", "out", "ok"}]
        )
      )

    {:ok, run} = Engine.start_run(wf)
    drain()
    reload(run)
  end

  test "the same item failing twice within a minute fails both runs" do
    feed([1])
    wf = workflow(feed_graph("test.boom"), %{"retry_failed_items" => true})

    for _ <- 1..2 do
      wf = Workflows.get(wf.uuid)
      wf |> Ecto.Changeset.change(trigger_state: %{}) |> Repo.update!()
      assert Triggers.poll(wf.uuid, :tick) == 1
      drain()
    end

    runs = Workflows.runs(workflow: wf.uuid)
    assert Enum.map(runs, & &1.status) == ["failed", "failed"]
    assert runs |> Enum.map(& &1.dedupe_key) |> Enum.uniq() |> length() == 2
  end

  test "a long item key survives being freed and taken back" do
    key = String.duplicate("k", 300)
    wf = workflow(feed_graph("test.boom"), %{"retry_failed_items" => true})
    {:ok, run} = Engine.start_run(wf, %{}, dedupe_key: key)
    drain()
    assert reload(run).status == "failed"
    assert {:ok, _} = Engine.retry_step(step(run, "n"))
    assert reload(run).dedupe_key == key
  end

  test "switched off: a person's run starts, a trigger's waits" do
    wf = workflow(graph([{"s", @manual, %{}}, {"d", "test.double", %{}}], [{"s", "out", "d"}]))
    {:ok, wf} = Workflows.deactivate(wf)

    {:ok, by_hand} = Workflows.run_now(wf, %{"n" => 1}, draft: true)
    {:ok, by_trigger} = Engine.start_run(wf, %{}, dedupe_key: "item:1")
    {:ok, by_workflow} = Engine.start_run(wf, %{}, parent: by_hand.uuid)
    drain()

    assert reload(by_hand).status == "succeeded"
    assert reload(by_trigger).status == "queued"
    assert reload(by_workflow).status == "queued"

    {:ok, _} = Workflows.activate(wf)
    Engine.tick()
    drain()
    assert reload(by_trigger).status == "succeeded"
  end

  test "an empty For each settles a join that also takes its error output" do
    wf =
      workflow(
        graph(
          [
            {"s", @manual, %{}},
            {"each", "automation.for_each", %{"list" => "{{ nums }}"}},
            {"dbl", "test.double", %{"field" => "element"}},
            {"col", "automation.collect", %{}},
            {"m", "automation.merge", %{}},
            {"after", "test.echo", %{"text" => "reached"}}
          ],
          [
            {"s", "out", "each"},
            {"each", "item", "dbl"},
            {"dbl", "out", "col"},
            {"col", "out", "m"},
            {"each", "error", "m"},
            {"m", "out", "after"}
          ]
        )
      )

    for nums <- [[1], []] do
      {:ok, run} = Engine.start_run(wf, %{"nums" => nums})
      drain()
      assert reload(run).status == "succeeded"
      assert %{status: "succeeded"} = step(run, "after")
    end
  end

  test "a failure sent on along the error output can't be skipped or passed on" do
    run = error_routed_run()
    failed = step(run, "b")
    assert Engine.error_routed?(failed)
    assert {:error, {:not_allowed, :error_routed}} = Engine.skip_step(failed)
    assert {:error, {:not_allowed, :error_routed}} = Engine.skip_step(failed, nil, pass: true)
    assert step(run, "b").status == "failed"
  end

  test "carrying on a failed run past its deadline starts the deadline over" do
    wf =
      workflow(
        graph(
          [{"s", @manual, %{}}, {"b", "test.boom", %{}}, {"ask", "automation.approval", %{}}],
          [{"s", "out", "b"}, {"b", "out", "ask"}]
        ),
        %{"deadline_minutes" => 10}
      )

    {:ok, run} = Engine.start_run(wf)
    drain()
    run |> reload() |> Ecto.Changeset.change(deadline_at: past(60)) |> Repo.update!()

    {:ok, _} = Engine.skip_step(step(run, "b"), nil, pass: true)
    drain()
    Engine.tick()

    run = reload(run)
    assert run.status == "running"
    assert NaiveDateTime.compare(run.deadline_at, NaiveDateTime.utc_now()) == :gt
  end

  test "a budget lowered while the workflow is on holds without publishing" do
    wf = workflow(graph([{"s", @manual, %{}}, {"c", "test.costly", %{}}], [{"s", "out", "c"}]))
    {:ok, wf} = Workflows.update_settings(wf, %{"budget" => "0.50"})
    {:ok, run} = Engine.start_run(wf)
    drain()
    assert reload(run).error["error"]["kind"] == "budget"
  end

  test "a ready step whose job was lost gets one again, once" do
    wf = workflow(graph([{"s", @manual, %{}}, {"d", "test.double", %{}}], [{"s", "out", "d"}]))
    {:ok, run} = Engine.start_run(wf, %{"n" => 1})
    Repo.delete_all(Oban.Job)

    Engine.tick()
    assert Repo.aggregate(Oban.Job, :count) == 0

    long_ago = NaiveDateTime.add(NaiveDateTime.utc_now(), -3600)
    run |> step("d") |> Ecto.Changeset.change(updated_at: long_ago) |> Repo.update!()
    Engine.tick()
    Engine.tick()
    assert Repo.aggregate(Oban.Job, :count) == 1

    drain()
    assert reload(run).status == "succeeded"
  end

  test "a timer keeps the settings it ran with" do
    wf =
      workflow(
        graph([{"s", @manual, %{}}, {"w", "automation.wait", %{"minutes" => 0}}], [
          {"s", "out", "w"}
        ])
      )

    {:ok, run} = Engine.start_run(wf)
    drain()
    run |> step("w") |> Ecto.Changeset.change(wake_at: past(5)) |> Repo.update!()
    Engine.tick()
    drain()
    assert %{status: "succeeded", settings: %{"minutes" => 0}} = step(run, "w")
  end

  test "one trigger offering nonsense doesn't stop the others" do
    feed([1])
    good = workflow(feed_graph())

    # A trigger whose poll raises starts nothing, and the tick goes on.
    raising =
      workflow(
        graph([{"bad", "test.raising_feed", %{}}, {"n", "test.echo", %{}}], [{"bad", "out", "n"}])
      )

    assert Triggers.poll(raising.uuid, :tick) == 0
    assert Triggers.poll_all() == :ok
    assert length(Workflows.runs(workflow: good.uuid)) == 1
  end

  test "an item whose key is no text starts its run, under the key written out" do
    bad =
      workflow(
        graph([{"bad", "test.bad_feed", %{}}, {"n", "test.echo", %{}}], [{"bad", "out", "n"}])
      )

    assert Triggers.poll(bad.uuid, :tick) == 1
    assert [%{dedupe_key: "%{}"}] = Workflows.runs(workflow: bad.uuid)
    assert Triggers.stuck(Workflows.get(bad.uuid)) == %{}
    # Offered again (this feed keeps its cursor): the same key, no second run.
    assert Triggers.poll(bad.uuid, :tick) == 0
  end

  test "with the module switched off no trigger starts anything" do
    feed([1])
    wf = workflow(feed_graph())

    {:ok, _} = PhoenixKitAutomation.disable_system()
    assert :ok = Tick.perform(%Oban.Job{})
    assert :ok = Poll.perform(%Oban.Job{args: %{"workflow" => wf.uuid}})
    assert Workflows.runs(workflow: wf.uuid) == []

    {:ok, _} = PhoenixKitAutomation.enable_system()
    assert :ok = Poll.perform(%Oban.Job{args: %{"workflow" => wf.uuid}})
    assert [_] = Workflows.runs(workflow: wf.uuid)
  end

  test "a join fed by a node no trigger reaches is a problem; a loose node is not" do
    nodes = [
      {"s", @manual, %{}},
      {"stray", "test.echo", %{}},
      {"m", "automation.merge", %{}}
    ]

    assert {:error, [{"stray", "No trigger leads to stray" <> _}]} =
             Graph.validate(graph(nodes, [{"s", "out", "m"}, {"stray", "out", "m"}]))

    assert {:ok, _} = Graph.validate(graph(nodes, [{"s", "out", "m"}]))
  end

  test "a disabled For each is a problem" do
    g =
      graph(
        [
          {"s", @manual, %{}},
          {"each", "automation.for_each", %{"list" => "{{ nums }}"}},
          {"d", "test.double", %{}}
        ],
        [{"s", "out", "each"}, {"each", "item", "d"}]
      )

    off =
      Map.update!(g, "nodes", fn nodes ->
        Enum.map(nodes, &if(&1["id"] == "each", do: Map.put(&1, "disabled", true), else: &1))
      end)

    assert {:ok, _} = Graph.validate(g)
    assert {:error, [{"each", _}]} = Graph.validate(off)
  end

  test "the inspector edits settings as written, so a changed input reaches them", %{conn: conn} do
    wf =
      workflow(
        graph([{"s", @manual, %{}}, {"e", "test.echo", %{"text" => "got {{ n }}"}}], [
          {"s", "out", "e"}
        ])
      )

    {:ok, run} = Engine.start_run(wf, %{"n" => 1})
    drain()
    done = step(run, "e")
    assert done.output["e"] == "got 1"

    {:ok, view, _} = live(conn, Routes.path("/admin/automation/runs/" <> run.uuid))
    render_hook(view, "flow:select", %{"nodes" => ["e"]})
    render_click(view, "edit", %{"uuid" => done.uuid})
    assert has_element?(view, "textarea[name=override]", "got {{ n }}")

    override = JSON.encode!(%{"text" => "got {{ n }}"})

    render_submit(view, "save_edit", %{
      "input" => ~s({"n": 2}),
      "override" => override,
      "then" => "rerun"
    })

    drain()
    [again] = Enum.reject(Workflows.runs(workflow: wf.uuid), &(&1.uuid == run.uuid))
    assert step(again, "e").output["e"] == "got 2"
  end

  test "retrying an error-routed step is refused in words, not with a crash", %{conn: conn} do
    run = error_routed_run()
    failed = step(run, "b")
    {:ok, view, _} = live(conn, Routes.path("/admin/automation/runs/" <> run.uuid))
    render_hook(view, "flow:select", %{"nodes" => ["b"]})
    refute has_element?(view, "button[phx-click=retry]")
    refute has_element?(view, "button[phx-click=skip]")

    render_click(view, "retry", %{"uuid" => failed.uuid})
    assert Process.alive?(view.pid)
    assert step(run, "b").status == "failed"
  end
end
