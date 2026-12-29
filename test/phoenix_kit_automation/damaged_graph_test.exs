defmodule PhoenixKitAutomation.DamagedGraphTest do
  # A graph column holding no object (edited by hand) is said to be damaged,
  # and nothing quotes what it holds.
  use PhoenixKitAutomation.LiveCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Engine, Triggers, Workflows}
  alias PhoenixKitAutomation.Schemas.{Event, Run, Step, StoredGraph, Workflow}
  alias PhoenixKitAutomation.Test.Repo
  alias PhoenixKitAutomation.Triggers.Listener

  @leak "sk-leak-77f"
  @damaged [%{"settings" => %{"api_key" => @leak}}]
  @message "The workflow's saved graph is damaged"

  setup do
    on_exit(fn -> Application.delete_env(:phoenix_kit_automation, :test_feed) end)
  end

  defp line(settings \\ %{}) do
    workflow(
      graph([{"start", "automation.manual", %{}}, {"d1", "test.double", %{}}], [
        {"start", "out", "d1"}
      ]),
      settings
    )
  end

  defp damage(table, uuid, value \\ @damaged) do
    Repo.query!("UPDATE phoenix_kit_automation_#{table} SET graph = $1 WHERE uuid = $2", [
      value,
      Ecto.UUID.dump!(uuid)
    ])
  end

  defp damage_version(wf, value \\ @damaged),
    do: damage("versions", wf.active_version_uuid, value)

  defp everything do
    inspect(
      [Repo.all(Run), Repo.all(Step), Repo.all(Event), Enum.map(Repo.all(Oban.Job), & &1.errors)],
      limit: :infinity,
      printable_limit: :infinity
    )
  end

  test "a running run fails saying so, its next step not run" do
    for value <- [@damaged, @leak, 7] do
      wf = line()
      {:ok, run} = Engine.start_run(wf, %{"n" => 1})
      damage_version(wf, value)

      log = capture_log(fn -> drain() end)

      run = Repo.get!(Run, run.uuid)
      assert run.status == "failed"
      assert run.error["error"] == %{"kind" => "damaged_graph", "message" => @message}
      refute log =~ @leak
      refute everything() =~ @leak
    end
  end

  test "a queued run fails when its turn comes, it does not succeed" do
    wf = line(%{"max_concurrency" => 1})
    {:ok, first} = Engine.start_run(wf, %{"n" => 1})
    {:ok, second} = Engine.start_run(wf, %{"n" => 2})
    assert second.status == "queued"
    damage_version(wf)

    log = capture_log(fn -> drain() end)

    assert Repo.get!(Run, first.uuid).status == "failed"
    second = Repo.get!(Run, second.uuid)
    assert second.status == "failed"
    assert second.error["error"]["message"] == @message
    refute log =~ @leak
  end

  test "no run is started on it, none from a node of an old one" do
    wf = line()
    {:ok, run} = Engine.start_run(wf, %{"n" => 1})
    drain()
    damage_version(wf)

    assert Engine.start_run(wf, %{}) == {:error, :damaged_graph}
    assert Engine.rerun_from(run, "d1") == {:error, :damaged_graph}
    assert Repo.aggregate(Run, :count) == 1
  end

  test "a damaged draft never switched on is frozen into no version" do
    {:ok, wf} = Workflows.create(%{name: "Never on"})
    damage("workflows", wf.uuid)

    assert Engine.start_run(wf.uuid, %{}) == {:error, :damaged_graph}
    assert Workflows.versions(wf) == []
    assert Repo.all(Run) == []
  end

  # What the run, its steps, its log and the queue hold, to see that a
  # refused action wrote nothing.
  defp written,
    do:
      for(
        schema <- [Run, Step, Event, Oban.Job],
        do: Repo.all(schema) |> Enum.sort_by(&inspect/1)
      )

  defp asking do
    workflow(
      graph(
        [
          {"start", "automation.manual", %{}},
          {"ask", "automation.approval", %{}},
          {"yes", "test.double", %{}}
        ],
        [{"start", "out", "ask"}, {"ask", "approved", "yes"}]
      )
    )
  end

  defp broken_line do
    workflow(
      graph(
        [{"start", "automation.manual", %{}}, {"b", "test.boom", %{}}, {"d", "test.double", %{}}],
        [{"start", "out", "b"}, {"b", "out", "d"}]
      )
    )
  end

  for {name, make, node, action} <- [
        {"Approve", :asking, "ask", quote(do: &Engine.decide(&1, "approved"))},
        {"Pass on", :asking, "ask", quote(do: &Engine.skip_step(&1, nil, pass: true))},
        {"Skip", :broken_line, "b", quote(do: &Engine.skip_step(&1))},
        {"Retry", :broken_line, "b", quote(do: &Engine.retry_step(&1))}
      ] do
    test "#{name} on a damaged version is refused, and works once it is repaired" do
      wf = unquote(make)()
      {:ok, run} = Engine.start_run(wf, %{"n" => 1})
      capture_log(fn -> drain() end)
      step = Repo.get_by!(Step, run_uuid: run.uuid, node_id: unquote(node))
      good = Workflows.get_version(wf.active_version_uuid).graph
      damage_version(wf)
      before = written()

      assert unquote(action).(step.uuid) == {:error, :damaged_graph}
      assert written() == before

      damage("versions", wf.active_version_uuid, good)
      assert {:ok, _} = unquote(action).(step.uuid)
    end
  end

  test "a run on a damaged version can still be cancelled" do
    wf = asking()
    {:ok, run} = Engine.start_run(wf, %{"n" => 1})
    drain()
    damage_version(wf)

    assert {:ok, %{status: "cancelled"}} = Engine.cancel(run)
  end

  test "the editor says when only the running version is damaged", %{conn: conn} do
    said = "saved graph is damaged: nothing starts from it"
    wf = line()
    path = Routes.path("/admin/automation/workflows/" <> wf.uuid)

    {:ok, view, html} = live(conn, path)
    refute html =~ "Running version damaged"
    refute render_hook(view, "panel", %{"panel" => "problems"}) =~ said

    damage_version(wf)

    {:ok, view, html} = live(conn, path)
    assert html =~ "Running version damaged"
    panel = render_hook(view, "panel", %{"panel" => "problems"})
    assert panel =~ said
    refute panel =~ "Nothing: the workflow is ready."
    refute panel =~ @leak

    # Publishing the draft replaces it, and the warning goes.
    published = render_click(view, "activate", %{})
    refute published =~ "Running version damaged"
    refute published =~ said
  end

  test "a page opened before the damage does not write over it" do
    wf = line()
    open = Workflows.get(wf.uuid)
    damage("workflows", wf.uuid)

    assert Workflows.save_graph(open, Map.put(open.graph, "nodes", [])) ==
             {:error, :damaged_graph}

    assert stored(wf) == @damaged
  end

  test "an editor opened before the damage says it could not save", %{conn: conn} do
    wf = line()
    {:ok, view, _} = live(conn, Routes.path("/admin/automation/workflows/" <> wf.uuid))

    render_hook(view, "flow:move", %{"moves" => [%{"id" => "d1", "x" => 500, "y" => 500}]})

    damage("workflows", wf.uuid)

    render_hook(view, "flow:undo", %{})

    assert flash_error(view) =~ "saved graph is damaged"
    assert stored(wf) == @damaged
  end

  test "an update of the workflow's other fields never takes a graph" do
    wf = line()
    open = Workflows.get(wf.uuid)
    damage("workflows", wf.uuid)

    assert {:ok, %{name: "Renamed"}} =
             Workflows.update(open, %{name: "Renamed", graph: %{"nodes" => []}})

    assert stored(wf) == @damaged
  end

  test "a stored JSON null is damaged too" do
    wf = line()

    for table <- ["versions", "workflows"] do
      uuid = if table == "versions", do: wf.active_version_uuid, else: wf.uuid

      Repo.query!(
        "UPDATE phoenix_kit_automation_#{table} SET graph = 'null'::jsonb WHERE uuid = $1",
        [Ecto.UUID.dump!(uuid)]
      )
    end

    assert Engine.start_run(Workflows.get(wf.uuid), %{}) == {:error, :damaged_graph}
    assert Workflows.save_graph(Workflows.get(wf.uuid), %{}) == {:error, :damaged_graph}
    assert Workflows.duplicate(Workflows.get(wf.uuid)) == {:error, :damaged_graph}
    assert capture_log(fn -> Triggers.poll(wf.uuid) end) =~ "the saved graph is damaged"
  end

  test "a damaged version keeps the holds of its triggers" do
    wf =
      workflow(
        graph([{"start", "test.feed", %{}}, {"d1", "test.double", %{}}], [{"start", "out", "d1"}])
      )

    hold = %{"start" => %{"stuck" => %{"key" => "k1", "reason" => "error"}}}

    wf.uuid
    |> Workflows.get()
    |> Ecto.Changeset.change(trigger_state: hold)
    |> Repo.update!()

    damage_version(wf)
    capture_log(fn -> Triggers.poll(wf.uuid) end)

    assert Workflows.get(wf.uuid).trigger_state == hold
  end

  defp stored(wf) do
    %{rows: [[stored]]} =
      Repo.query!("SELECT graph FROM phoenix_kit_automation_workflows WHERE uuid = $1", [
        Ecto.UUID.dump!(wf.uuid)
      ])

    stored
  end

  test "only the mark itself and a loaded null stand for a damaged value" do
    assert StoredGraph.damaged?(%{"damaged" => true})
    assert StoredGraph.damaged?(nil)
    refute StoredGraph.damaged?(%{})
    refute StoredGraph.damaged?(%{"damaged" => true, "nodes" => [], "edges" => []})
  end

  test "a poll and the listener say the same of it, without what it holds" do
    Application.put_env(:phoenix_kit_automation, :test_feed, [1])

    feed = fn ->
      workflow(
        graph([{"start", "test.feed", %{}}, {"d1", "test.double", %{}}], [{"start", "out", "d1"}])
      )
    end

    broken = feed.()
    fine = feed.()
    damage_version(broken)
    said = "workflow #{broken.uuid}: the saved graph is damaged"

    log = capture_log(fn -> Triggers.poll_all() end)
    assert log =~ said
    refute log =~ @leak
    assert Repo.aggregate(from(r in Run, where: r.workflow_uuid == ^fine.uuid), :count) == 1

    log = capture_log(fn -> Listener.handle_info(:refresh, %{topics: %{}}) end)
    assert log =~ said
    refute log =~ @leak
  end

  test "a damaged draft is not written over" do
    wf = line()
    damage("workflows", wf.uuid)
    wf = Workflows.get(wf.uuid)

    assert Workflows.save_graph(wf, Map.put(wf.graph, "nodes", [])) == {:error, :damaged_graph}

    %{rows: [[stored]]} =
      Repo.query!("SELECT graph FROM phoenix_kit_automation_workflows WHERE uuid = $1", [
        Ecto.UUID.dump!(wf.uuid)
      ])

    assert stored == @damaged
  end

  test "an ordinary graph, an empty one and none are read and written as before" do
    graph = graph([{"start", "automation.manual", %{"a" => [1, %{}]}}], [])

    for value <- [graph, %{"damaged" => true, "nodes" => []}, %{}, nil] do
      assert Ecto.Type.load(StoredGraph, value) == Ecto.Type.load(:map, value)
      assert Ecto.Type.dump(StoredGraph, value) == Ecto.Type.dump(:map, value)
    end

    wf = line()

    for value <- [graph, %{}] do
      {:ok, _} = Workflows.save_graph(Workflows.get(wf.uuid), value)
      assert Workflows.get(wf.uuid).graph == value

      assert %{rows: [[true]]} =
               Repo.query!(
                 "SELECT graph::text = $1::jsonb::text FROM phoenix_kit_automation_workflows WHERE uuid = $2",
                 [value, Ecto.UUID.dump!(wf.uuid)]
               )
    end
  end

  test "a damaged workflow is not copied", %{conn: conn} do
    wf = line()
    damage("workflows", wf.uuid)

    assert Workflows.duplicate(Workflows.get(wf.uuid)) == {:error, :damaged_graph}

    {:ok, view, _} = live(conn, Routes.path("/admin/automation"))
    render_click(view, "duplicate", %{"uuid" => wf.uuid})

    assert flash_error(view) =~ "its saved graph is damaged"
    refute render(view) =~ @leak
    assert Repo.aggregate(Workflow, :count) == 1
  end

  test "a damaged version is listed, and is not loaded over the draft", %{conn: conn} do
    wf = line()
    damage_version(wf)

    {:ok, view, _} = live(conn, Routes.path("/admin/automation/workflows/" <> wf.uuid))
    assert render_hook(view, "panel", %{"panel" => "workflow"}) =~ "v1"

    render_hook(view, "restore_version", %{"uuid" => wf.active_version_uuid})

    assert flash_error(view) =~ "saved graph is damaged"
    refute render(view) =~ @leak
    assert Workflows.get(wf.uuid).graph == wf.graph
  end

  test "switching on says that the graph is damaged" do
    said = [{nil, "The saved graph is damaged"}]

    wf = line()
    {:ok, off} = Workflows.deactivate(wf)
    damage_version(off)
    assert Workflows.reactivate(off) == {:error, said}

    damage("workflows", wf.uuid)
    assert Workflows.activate(Workflows.get(wf.uuid)) == {:error, said}
  end

  defp flash_error(view), do: view |> element("#flash-error") |> render()

  test "the list, the editor and a run page still open", %{conn: conn} do
    wf = line()
    {:ok, run} = Engine.start_run(wf, %{"n" => 1})
    capture_log(fn -> drain() end)
    damage_version(wf)
    damage("workflows", wf.uuid)

    pages = ["", "/workflows/" <> wf.uuid, "/runs/" <> run.uuid]

    for rest <- pages do
      {:ok, _view, html} = live(conn, Routes.path("/admin/automation" <> rest))
      refute html =~ @leak
    end

    for table <- ["versions", "workflows"] do
      Repo.query!("UPDATE phoenix_kit_automation_#{table} SET graph = 'null'::jsonb")
    end

    for rest <- pages do
      assert {:ok, _view, _html} = live(conn, Routes.path("/admin/automation" <> rest))
    end

    assert Repo.get!(Workflow, wf.uuid).status == "active"
  end
end
