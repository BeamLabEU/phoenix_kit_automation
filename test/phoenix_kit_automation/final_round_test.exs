defmodule PhoenixKitAutomation.FinalRoundTest do
  @moduledoc "Decisions of the 2026-12-26 final round (AU1, DEL9)."
  use PhoenixKitAutomation.LiveCase, async: false

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Editing, Engine, Graph, Registry, Workflows}

  @manual "automation.manual"

  defp path(rest), do: Routes.path("/admin/automation" <> rest)

  defp keeper_graph(settings) do
    graph([{"s", @manual, %{}}, {"k", "test.keeper", settings}], [{"s", "out", "k"}])
  end

  describe "AU1: a field's `absent` value for nodes saved before the field existed" do
    test "a node with nothing stored gets `absent`; a stored value and a new node get theirs" do
      spec = Registry.get("test.keeper")

      assert Graph.settings(%{"settings" => %{"label" => "x"}}, spec)["keep"] == "inline"
      assert Graph.settings(%{"settings" => %{"keep" => "files"}}, spec)["keep"] == "files"

      {:ok, g, id} = Editing.add_node(%{"nodes" => [], "edges" => []}, spec, 0, 0)
      assert Graph.node(g, id)["settings"]["keep"] == "files"
    end

    test "the engine runs a legacy node with `absent`" do
      wf = workflow(keeper_graph(%{"label" => "old"}))
      {:ok, run} = Engine.start_run(wf, %{})
      drain()

      step = run |> Workflows.steps() |> Enum.find(&(&1.node_id == "k"))
      assert step.output["k"] == %{"keep" => "inline"}
    end

    test "the editor shows `absent` for a legacy node, and a rename keeps it", %{conn: conn} do
      wf = workflow(keeper_graph(%{"label" => "old"}))
      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))

      render_hook(view, "flow:select", %{"nodes" => ["k"], "edges" => []})

      assert has_element?(
               view,
               ~s|#node-form-k select[name="s[keep]"] option[value="inline"][selected]|
             )

      view
      |> form("#node-form-k", %{"name" => "Renamed"})
      |> render_change()

      node = Graph.node(Workflows.get(wf.uuid).graph, "k")
      assert node["name"] == "Renamed"
      assert node["settings"]["keep"] == "inline"
    end
  end

  describe "DEL9: deleting finished runs is opted into per workflow" do
    defp finished_workflow(settings) do
      wf = workflow(keeper_graph(%{"keep" => "files"}), settings)
      {:ok, _} = Engine.start_run(wf, %{})
      drain()
      assert [_] = Workflows.runs(workflow: wf.uuid)
      wf
    end

    defp later, do: NaiveDateTime.add(NaiveDateTime.utc_now(), 400 * 86_400)

    test "a stored keep_days without the box deletes nothing" do
      wf = finished_workflow(%{"keep_days" => 7})
      assert Workflows.prune_runs(now: later()) == 0
      assert [_] = Workflows.runs(workflow: wf.uuid)
    end

    test "with no settings at all nothing is deleted" do
      wf = finished_workflow(%{})
      assert Workflows.prune_runs(now: later()) == 0
      assert [_] = Workflows.runs(workflow: wf.uuid)
    end

    test "ticked, runs older than keep_days (30 when blank) are deleted" do
      wf = finished_workflow(%{"delete_old_runs" => true, "keep_days" => 7})

      assert Workflows.prune_runs(now: NaiveDateTime.add(NaiveDateTime.utc_now(), 6 * 86_400)) ==
               0

      assert Workflows.prune_runs(now: NaiveDateTime.add(NaiveDateTime.utc_now(), 8 * 86_400)) ==
               1

      assert [] = Workflows.runs(workflow: wf.uuid)

      blank = finished_workflow(%{"delete_old_runs" => true})

      assert Workflows.prune_runs(now: NaiveDateTime.add(NaiveDateTime.utc_now(), 29 * 86_400)) ==
               0

      assert Workflows.prune_runs(now: NaiveDateTime.add(NaiveDateTime.utc_now(), 31 * 86_400)) ==
               1

      assert [] = Workflows.runs(workflow: blank.uuid)
    end

    test "the settings panel's box is off by default and ticking it opts in", %{conn: conn} do
      wf = finished_workflow(%{"keep_days" => 7})
      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
      render_click(view, "panel", %{"panel" => "workflow"})

      refute has_element?(view, ~s|#workflow-meta input[name="delete_old_runs"][checked]|)
      refute has_element?(view, ~s|#workflow-meta input[name="keep_days"]|)

      # Saving another setting keeps the box off and the stored days.
      view |> form("#workflow-meta", %{"max_concurrency" => "2"}) |> render_change()
      settings = Workflows.get(wf.uuid).settings
      assert settings["delete_old_runs"] == false
      assert settings["keep_days"] == 7
      assert Workflows.prune_runs(now: later()) == 0

      view |> form("#workflow-meta", %{"delete_old_runs" => "true"}) |> render_change()
      assert Workflows.get(wf.uuid).settings["delete_old_runs"] == true
      assert has_element?(view, ~s|#workflow-meta input[name="keep_days"]|)
      assert Workflows.prune_runs(now: later()) == 1
    end
  end
end
