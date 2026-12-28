defmodule PhoenixKitAutomation.FollowupReviewTest do
  @moduledoc "What the check of the second 0.1.0 review's fixes corrected."
  use PhoenixKitAutomation.LiveCase, async: false

  import Ecto.Query

  alias PhoenixKitAutomation.{Engine, Paths, Workflows}
  alias PhoenixKitAutomation.Schemas.Step

  @manual "automation.manual"

  test "a rule row stays while its operator is picked before its field", %{conn: conn} do
    {:ok, wf} = Workflows.create(%{name: "Rules"})
    {:ok, wf} = Workflows.save_graph(wf, graph([{"i", "automation.if", %{}}], []))
    {:ok, view, _} = live(conn, Paths.workflow(wf))

    render_hook(view, "flow:select", %{"nodes" => ["i"], "edges" => []})
    render_hook(view, "rule_add", %{"field" => "rules"})

    render_hook(view, "node_settings", %{
      "node" => "i",
      "s" => %{"rules" => %{"0" => %{"path" => "", "op" => "gt", "value" => ""}}}
    })

    [node] = Workflows.get(wf.uuid).graph["nodes"]
    assert [%{"op" => "gt"}] = node["settings"]["rules"]
  end

  test "an item's key shaped like another run's mark is left alone on a retry" do
    wf = workflow(graph([{"s", @manual, %{}}, {"b", "test.boom", %{}}], [{"s", "out", "b"}]))
    key = "failed:0123456789ab:order"
    {:ok, run} = Engine.start_run(wf, %{}, dedupe_key: key)
    drain()

    step =
      Engine.repo().one(from(s in Step, where: s.run_uuid == ^run.uuid and s.node_id == "b"))

    assert {:ok, _} = Engine.retry_step(step.uuid)
    assert Workflows.get_run(run.uuid).dedupe_key == key
  end

  test "the limit of runs waiting for a person is the number that was set" do
    assert Engine.max_waiting(%{"max_waiting" => 500}) == 500
  end

  test "the editor saves no more runs at once than the engine allows", %{conn: conn} do
    {:ok, wf} = Workflows.create(%{name: "Many"})
    {:ok, view, _} = live(conn, Paths.workflow(wf))
    render_hook(view, "workflow_meta", %{"name" => "Many", "max_concurrency" => "5000"})
    assert Workflows.get(wf.uuid).settings["max_concurrency"] == Engine.max_runs()
  end

  test "fetching samples again keeps the mark on the picked item, not on its place", %{conn: conn} do
    Application.put_env(:phoenix_kit_automation, :test_feed, [1, 2])
    on_exit(fn -> Application.delete_env(:phoenix_kit_automation, :test_feed) end)

    {:ok, wf} = Workflows.create(%{name: "Samples"})
    {:ok, wf} = Workflows.save_graph(wf, graph([{"t", "test.feed", %{}}], []))
    {:ok, view, _} = live(conn, Paths.workflow(wf))
    key = {"t", "test.feed", %{}}
    items = fn ns -> for n <- ns, do: %{title: "Item #{n}", data: %{"n" => n}} end
    picked = fn -> :sys.get_state(view.pid).socket.assigns.sample_pick end

    render_hook(view, "panel", %{"panel" => "test"})
    send(view.pid, {:sample, key, {:ok, items.([1, 2]), nil}})
    render_hook(view, "pick_sample", %{"i" => "0"})
    assert picked.() == 0

    send(view.pid, {:sample, key, {:ok, items.([3, 1]), nil}})
    render(view)
    assert picked.() == 1

    send(view.pid, {:sample, key, {:ok, items.([3, 4]), nil}})
    render(view)
    assert picked.() == nil
  end
end
