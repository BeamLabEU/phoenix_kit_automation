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

  test "only the mark itself stands for a damaged value" do
    assert StoredGraph.damaged?(%{"damaged" => true})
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

    for rest <- ["", "/workflows/" <> wf.uuid, "/runs/" <> run.uuid] do
      {:ok, _view, html} = live(conn, Routes.path("/admin/automation" <> rest))
      refute html =~ @leak
    end

    assert Repo.get!(Workflow, wf.uuid).status == "active"
  end
end
