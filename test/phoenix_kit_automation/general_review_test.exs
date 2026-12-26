defmodule PhoenixKitAutomation.GeneralReviewTest do
  use PhoenixKitAutomation.LiveCase, async: false

  import Ecto.Query

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Engine, Graph, Node, Registry, Template, Triggers, UrlGuard}
  alias PhoenixKitAutomation.Schemas.{Run, Version}
  alias PhoenixKitAutomation.Test.Repo
  alias PhoenixKitAutomation.Workflows

  @manual "automation.manual"

  defp path(rest), do: Routes.path("/admin/automation" <> rest)

  defp line do
    graph([{"s", @manual, %{}}, {"d", "test.double", %{}}], [{"s", "out", "d"}])
  end

  defp step(run, node),
    do: run |> Workflows.steps() |> Enum.find(&(&1.node_id == node))

  defp run!(wf, input, opts \\ []) do
    {:ok, run} = Engine.start_run(wf, input, opts)
    drain()
    Workflows.get_run(run.uuid)
  end

  describe "deleting a workflow" do
    test "one with runs is refused and keeps its history; one without is deleted" do
      wf = workflow(line())
      run = run!(wf, %{"n" => 1})
      {:ok, wf} = Workflows.archive(wf)

      assert {:error, :has_runs} = Workflows.delete(wf)
      assert Workflows.get(wf.uuid)
      assert Workflows.get_run(run.uuid)

      empty = workflow(line())
      assert {:ok, _} = Workflows.delete(empty)
      assert Workflows.get(empty.uuid) == nil
    end

    test "the page says why, and deletes nothing", %{conn: conn} do
      wf = workflow(line())
      run!(wf, %{"n" => 1})
      {:ok, wf} = Workflows.archive(wf)

      {:ok, view, _} = live(conn, path(""))
      render_click(view, "switch_view", %{"tab" => "archived"})
      html = render_click(view, "delete", %{"uuid" => wf.uuid})

      assert html =~ "has runs, so it stays archived"
      assert Workflows.get(wf.uuid)
    end
  end

  describe "a workflow that is not on" do
    test "holds its queued trigger runs through archiving and taking out of the archive" do
      wf = workflow(line())
      {:ok, wf} = Workflows.deactivate(wf)
      {:ok, held} = Engine.start_run(wf, %{"n" => 1}, dedupe_key: "item:1")
      assert held.status == "queued"

      {:ok, wf} = Workflows.archive(wf)
      assert Engine.admit(wf.uuid) == 0
      assert Workflows.get_run(held.uuid).status == "queued"
      assert Engine.held?(Workflows.get_run(held.uuid), wf)

      {:ok, wf} = Workflows.update(wf, %{status: "draft"})
      assert Engine.admit(wf.uuid) == 0
      assert Workflows.get_run(held.uuid).status == "queued"

      # A run a person starts still goes, as while it is switched off.
      {:ok, by_hand} = Engine.start_run(wf, %{"n" => 2})
      assert by_hand.status == "running"

      {:ok, wf} = Workflows.activate(wf)
      Engine.admit(wf.uuid)
      assert Workflows.get_run(held.uuid).status == "running"
      refute Engine.held?(Workflows.get_run(held.uuid), wf)
    end

    test "Live threads says a held run is held, not waiting for a slot", %{conn: conn} do
      wf = workflow(line())
      {:ok, wf} = Workflows.deactivate(wf)
      {:ok, _} = Engine.start_run(wf, %{"n" => 1}, dedupe_key: "item:1")

      {:ok, _view, html} = live(conn, path("/live"))
      assert html =~ "Held: the workflow is switched off"
      refute html =~ "Waiting for a free slot"
    end

    test "its badge reads Off, as its menu does", %{conn: conn} do
      wf = workflow(line())
      {:ok, _} = Workflows.deactivate(wf)

      {:ok, view, _} = live(conn, path(""))
      badge = view |> element("#wf-#{wf.uuid} [title='Change status'] .badge") |> render()
      assert badge =~ "Off"
      refute badge =~ "Paused"
    end
  end

  describe "running again from a node" do
    test "the run's own start is refused, and a node with nothing to run fails cleanly" do
      wf = workflow(line())
      run = run!(wf, %{"n" => 1})

      assert {:error, :is_trigger} = Engine.rerun_from(run, "s")

      spec = Registry.all()[@manual]
      assert Node.call(spec, %{}, %{}, %{}) == {:error, {:fatal, :no_run}}
    end

    test "the run page offers it on a step, not on the start", %{conn: conn} do
      wf = workflow(line())
      run = run!(wf, %{"n" => 1})

      {:ok, view, _} = live(conn, path("/runs/" <> run.uuid))

      render_hook(view, "flow:select", %{"nodes" => ["d"], "edges" => []})
      assert render(view) =~ "Run again from here"

      render_hook(view, "flow:select", %{"nodes" => ["s"], "edges" => []})
      refute render(view) =~ "Run again from here"
    end

    test "a Merge gets its sources' items again, not a list of the list" do
      wf =
        workflow(
          graph(
            [
              {"s", @manual, %{}},
              {"a", "test.echo", %{"text" => "A"}},
              {"b", "test.double", %{}},
              {"m", "automation.merge", %{}}
            ],
            [{"s", "out", "a"}, {"s", "out", "b"}, {"a", "out", "m"}, {"b", "out", "m"}]
          )
        )

      run = run!(wf, %{"n" => 2})
      first = step(run, "m").output
      assert first["b"] == 4

      {:ok, again} = Engine.rerun_from(run, "m")
      drain()

      assert step(Workflows.get_run(again.uuid), "m").output == first
    end
  end

  describe "Run a workflow" do
    test "a workflow that starts itself stops after a few runs instead of going on for ever" do
      {:ok, wf} = Workflows.create(%{name: "Loop"})

      {:ok, wf} =
        Workflows.save_graph(
          wf,
          graph(
            [{"s", @manual, %{}}, {"again", "automation.run_workflow", %{"workflow" => wf.uuid}}],
            [{"s", "out", "again"}]
          )
        )

      {:ok, wf} = Workflows.update_settings(wf, %{"max_concurrency" => 50})
      {:ok, wf} = Workflows.activate(wf)

      {:ok, _} = Engine.start_run(wf, %{})
      drain(200)

      runs = Workflows.runs(workflow: wf.uuid, limit: 100)
      assert length(runs) == 11
      assert [last] = Enum.filter(runs, &(&1.status == "failed"))
      assert step(last, "again").error["message"] =~ "more than 10 deep"
    end

    test "a target never switched on is refused, and gets no new version" do
      {:ok, target} = Workflows.create(%{name: "Draft target"})
      {:ok, target} = Workflows.save_graph(target, line())

      caller =
        workflow(
          graph(
            [
              {"s", @manual, %{}},
              {"go", "automation.run_workflow", %{"workflow" => target.uuid}}
            ],
            [{"s", "out", "go"}]
          )
        )

      run = run!(caller, %{"n" => 1})

      assert run.status == "failed"
      assert step(run, "go").error["message"] =~ "never been switched on"
      assert Workflows.runs(workflow: target.uuid) == []

      assert Repo.aggregate(from(v in Version, where: v.workflow_uuid == ^target.uuid), :count) ==
               0
    end
  end

  test "two schedules of one workflow due in the same minute each start their run" do
    wf =
      workflow(
        graph(
          [
            {"t1", "automation.schedule", %{"cron" => "* * * * *"}},
            {"t2", "automation.schedule", %{"cron" => "* * * * *"}},
            {"a", "test.double", %{}},
            {"b", "test.double", %{}}
          ],
          [{"t1", "out", "a"}, {"t2", "out", "b"}]
        )
      )

    assert Triggers.poll(wf.uuid, :tick) == 2

    triggers =
      Repo.all(from(r in Run, where: r.workflow_uuid == ^wf.uuid, select: r.trigger))

    assert Enum.sort(triggers) == ["t1", "t2"]
  end

  describe "Save record" do
    defp save_graph(settings) do
      graph(
        [{"s", @manual, %{}}, {"save", "automation.save_record", settings}],
        [{"s", "out", "save"}]
      )
    end

    test "a key that comes out empty fails the step instead of sharing one record" do
      wf = workflow(save_graph(%{"collection" => "gr_keys", "key" => "{{ media_uuid }}"}))

      run = run!(wf, %{"uuid" => "abc"})

      assert run.status == "failed"
      assert step(run, "save").error["message"] =~ "key came out empty"
      assert Workflows.records("gr_keys") == []

      ok = workflow(save_graph(%{"collection" => "gr_keys", "key" => "{{ uuid }}"}))
      assert run!(ok, %{"uuid" => "abc"}).status == "succeeded"
      assert [%{key: "abc"}] = Workflows.records("gr_keys")
    end

    test "a required setting cleared over its default is asked for when switching on" do
      graph = save_graph(%{"collection" => "", "key" => "{{ uuid }}"})

      assert {:error, [{"save", msg}]} = Graph.validate(graph, strict: true)
      assert msg =~ "Collection is required"

      # Never stored: the default stands.
      assert {:ok, _} = Graph.validate(save_graph(%{"key" => "{{ uuid }}"}), strict: true)
    end
  end

  test "a filter argument may hold a pipe inside quotes" do
    scope = Template.scope(%{"tags" => ["a", "b", "c"]})

    assert Template.render(~s({{ tags | join: " | " }}), scope) == "a | b | c"
    assert Template.render(~s({{ tags | join: ' | ' | upcase }}), scope) == "A | B | C"
    assert Template.render(~s({{ none | default: "x|y" }}), scope) == "x|y"
    # A quote that is never closed quotes nothing.
    assert Template.render(~s({{ none | default: it's | upcase }}), scope) == "IT'S"
  end

  test "a connection to a node that is not there is a named problem, not a crash" do
    graph = graph([{"s", @manual, %{}}, {"d", "test.double", %{}}], [{"s", "out", "d"}])
    broken = update_in(graph["edges"], &(&1 ++ [%{"id" => "x", "from" => "d", "to" => "gone"}]))

    assert {:error, problems} = Graph.validate(broken)
    assert Enum.any?(problems, fn {_, msg} -> msg =~ "does not exist" end)
    refute Enum.any?(problems, fn {_, msg} -> msg =~ "form a loop" end)
    assert {:ok, ["s", "d"]} = Graph.topo_sort(broken)
  end

  test "only 192.0.0.0/24 and 192.0.2.0/24 of 192.0.0.0/16 are refused" do
    assert UrlGuard.check("https://192.0.78.1/") == :ok
    assert UrlGuard.check("https://192.0.0.1/") == {:error, :internal_address}
    assert UrlGuard.check("https://192.0.2.1/") == {:error, :internal_address}
    assert UrlGuard.check("https://192.168.0.1/") == {:error, :internal_address}
  end

  test "live counts are per workflow, however many runs are going" do
    a = workflow(line(), %{"max_concurrency" => 1})
    b = workflow(line())

    for n <- 1..3, do: {:ok, _} = Engine.start_run(a, %{"n" => n})
    {:ok, _} = Engine.start_run(b, %{"n" => 1})

    counts = Workflows.live_counts()
    assert counts[a.uuid] == 3
    assert counts[b.uuid] == 1
  end
end
