defmodule PhoenixKitAutomation.WebTest do
  use PhoenixKitAutomation.LiveCase, async: false

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Engine, Graph, Workflows}

  @manual "automation.manual"

  defp line_graph do
    graph(
      [
        {"start", @manual, %{"sample" => %{"n" => 3}}},
        {"d1", "test.double", %{}},
        {"d2", "test.double", %{"field" => "d1"}}
      ],
      [{"start", "out", "d1"}, {"d1", "out", "d2"}]
    )
  end

  defp path(rest), do: Routes.path("/admin/automation" <> rest)

  test "the list shows workflows; creating one opens the editor", %{conn: conn} do
    wf = workflow(line_graph())
    {:ok, view, html} = live(conn, path(""))
    assert html =~ wf.name

    view |> element("button", "New workflow") |> render_click()

    assert {:error, {:live_redirect, %{to: to}}} =
             view
             |> form("#automation-create-form", %{name: "Judge pictures", description: ""})
             |> render_submit()

    assert to =~ "/admin/automation/workflows/"
    assert Enum.any?(Workflows.list(), &(&1.name == "Judge pictures"))
  end

  test "the editor adds, connects, configures and undoes, saving the draft each time", %{
    conn: conn
  } do
    {:ok, wf} = Workflows.create(%{name: "Draft"})
    {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))

    render_hook(view, "flow:add", %{"type" => @manual, "x" => 0, "y" => 0})
    render_hook(view, "flow:add", %{"type" => "test.double", "x" => 300, "y" => 0})
    g = Workflows.get(wf.uuid).graph
    [t, d] = Graph.nodes(g)
    assert t["type"] == @manual and d["type"] == "test.double"

    render_hook(view, "flow:connect", %{
      "from" => t["id"],
      "from_port" => "out",
      "to" => d["id"],
      "to_port" => "in"
    })

    assert [%{"from" => from}] = Workflows.get(wf.uuid).graph["edges"]
    assert from == t["id"]

    # A loop is refused with a message, nothing saved.
    html =
      render_hook(view, "flow:connect", %{
        "from" => d["id"],
        "from_port" => "out",
        "to" => t["id"],
        "to_port" => "in"
      })

    assert html =~ "trigger starts the workflow"

    # Settings through the side panel's form.
    render_hook(view, "flow:select", %{"nodes" => [d["id"]], "edges" => []})

    view
    |> form("#node-form-" <> d["id"], %{"name" => "Doubler", "s" => %{"field" => "n"}})
    |> render_change()

    node = Graph.node(Workflows.get(wf.uuid).graph, d["id"])
    assert node["name"] == "Doubler"
    assert node["settings"]["field"] == "n"

    render_hook(view, "flow:move", %{"moves" => [%{"id" => d["id"], "x" => 600, "y" => 40}]})

    assert Graph.node(Workflows.get(wf.uuid).graph, d["id"])["position"] == %{
             "x" => 600,
             "y" => 40
           }

    render_hook(view, "flow:undo", %{})
    assert Graph.node(Workflows.get(wf.uuid).graph, d["id"])["position"]["x"] != 600
    render_hook(view, "flow:redo", %{})
    assert Graph.node(Workflows.get(wf.uuid).graph, d["id"])["position"]["x"] == 600

    render_hook(view, "flow:delete", %{"nodes" => [d["id"]], "edges" => []})
    assert length(Graph.nodes(Workflows.get(wf.uuid).graph)) == 1
  end

  test "the editor shows a trigger held back by an item that cannot start", %{conn: conn} do
    wf = workflow(line_graph())

    held = %{
      "key" => "feed:1",
      "reason" => "version_not_found",
      "since" => "2026-12-24T03:00:00Z"
    }

    wf
    |> Ecto.Changeset.change(trigger_state: %{"start" => %{"cursor" => 0, "stuck" => held}})
    |> Engine.repo().update!()

    {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
    assert has_element?(view, "#trigger-stuck-start", "Trigger held back")

    # The badge opens the problems panel, which says it in words.
    view |> element("#trigger-stuck-start") |> render_click()
    assert has_element?(view, "#held-start", "feed:1")
    assert has_element?(view, "#held-start", "the version the workflow runs is missing")
    refute has_element?(view, "#held-start", "version_not_found")
  end

  test "a test run from the editor shows each node's output", %{conn: conn} do
    {:ok, wf} = Workflows.create(%{name: "T"})
    {:ok, wf} = Workflows.save_graph(wf, line_graph())
    {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))

    view |> element("button", "Test") |> render_click()
    view |> element("button", "Run test") |> render_click()
    drain()
    send(view.pid, :reload_test)

    render_hook(view, "flow:select", %{"nodes" => ["d2"], "edges" => []})
    html = render(view)
    assert html =~ "Last test run"
    assert html =~ "&quot;d2&quot;: 12"
  end

  test "a card's status menu switches the workflow off; the current status is not offered", %{
    conn: conn
  } do
    {:ok, wf} = Workflows.create(%{name: "Menu"})

    {:ok, wf} =
      wf |> Ecto.Changeset.change(status: "active") |> PhoenixKit.RepoHelper.repo().update()

    {:ok, view, _} = live(conn, path(""))
    assert has_element?(view, "#wf-status-menu-#{wf.uuid}-active[disabled]")
    refute has_element?(view, "button", "Test run")
    view |> element("#wf-status-menu-#{wf.uuid}-paused") |> render_click()
    assert Workflows.get(wf.uuid).status == "paused"
  end

  test "switching on asks when the trigger runs and saves a nightly batch", %{conn: conn} do
    {:ok, wf} = Workflows.create(%{name: "Nightly"})

    {:ok, wf} =
      Workflows.save_graph(
        wf,
        graph(
          [{"feed", "test.feed", %{}}, {"e", "test.echo", %{"text" => "x"}}],
          [{"feed", "out", "e"}]
        )
      )

    {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
    html = view |> element("button", "Switch on") |> render_click()
    assert html =~ "As soon as something new arrives"
    assert Workflows.get(wf.uuid).status == "draft"

    view |> form("#when-form", w: %{mode: "schedule"}) |> render_change()

    view
    |> form("#when-form", w: %{mode: "schedule", freq: "daily", time: "02:30"})
    |> render_submit()

    wf = Workflows.get(wf.uuid)
    assert wf.status == "active"
    feed = Enum.find(wf.graph["nodes"], &(&1["id"] == "feed"))
    assert feed["settings"]["when"] == "schedule"
    assert feed["settings"]["when_cron"] == "30 2 * * *"
    assert render(view) =~ "Every day at 02:30"
  end

  test "the workflows page's On for a never-switched-on workflow opens that question", %{
    conn: conn
  } do
    {:ok, wf} = Workflows.create(%{name: "Fresh"})
    {:ok, wf} = Workflows.save_graph(wf, line_graph())
    {:ok, view, _} = live(conn, path(""))

    assert {:error, {:live_redirect, %{to: to}}} =
             view |> element("#wf-status-menu-#{wf.uuid}-active") |> render_click()

    assert to =~ "switch_on=1"
  end

  test "switching on refuses a graph with problems and names them", %{conn: conn} do
    {:ok, wf} = Workflows.create(%{name: "Broken"})
    {:ok, wf} = Workflows.save_graph(wf, graph([{"d1", "test.double", %{}}], []))
    {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
    html = view |> element("button", "Switch on") |> render_click()
    assert html =~ "Fix these first"
    assert Workflows.get(wf.uuid).status == "draft"
  end

  test "the inspector pauses, steps, edits a held step and resumes", %{conn: conn} do
    wf = workflow(line_graph())
    {:ok, run} = Engine.start_run(wf, %{"n" => 1})
    {:ok, _} = Engine.pause(run)
    drain()

    {:ok, view, html} = live(conn, path("/runs/" <> run.uuid))
    assert html =~ "Paused"

    view |> element("button", "Step") |> render_click()
    drain()
    send(view.pid, :reload)

    render_hook(view, "flow:select", %{"nodes" => ["d2"], "edges" => []})
    html = render(view)
    assert html =~ "Input (what it will get)"

    step = Workflows.steps(run) |> Enum.find(&(&1.node_id == "d2"))
    view |> element("button", "Edit") |> render_click()

    view
    |> form("form[phx-submit=save_edit]", %{
      "input" => ~s({"n": 50, "d1": 7}),
      "override" => ~s({"field": "n"})
    })
    |> render_submit(%{"then" => "here"})

    assert Workflows.get_step(step.uuid).input["n"] == 50

    view |> element("button", "Resume") |> render_click()
    drain()
    run = Workflows.get_run(run.uuid)
    assert run.status == "succeeded"
    assert Workflows.get_step(step.uuid).output["d2"] == 100
  end

  test "the inspector sets a breakpoint on a live run", %{conn: conn} do
    wf = workflow(line_graph())
    {:ok, run} = Engine.start_run(wf, %{"n" => 1})
    {:ok, view, _} = live(conn, path("/runs/" <> run.uuid))
    render_hook(view, "flow:select", %{"nodes" => ["d2"], "edges" => []})
    view |> element("input[phx-click=breakpoint]") |> render_click()
    assert Workflows.get_run(run.uuid).breakpoints == ["d2"]
    drain()
    run = Workflows.get_run(run.uuid)
    assert run.status == "paused"
  end

  test "live threads lists running runs and pauses them all", %{conn: conn} do
    wf = workflow(line_graph())
    {:ok, r1} = Engine.start_run(wf, %{"n" => 1}, title: "first item")
    {:ok, r2} = Engine.start_run(wf, %{"n" => 2}, title: "second item")

    {:ok, view, html} = live(conn, path("/live"))
    assert html =~ "first item" and html =~ "second item"

    view |> element("button", "Pause running") |> render_click()
    assert Workflows.get_run(r1.uuid).status == "paused"
    assert Workflows.get_run(r2.uuid).status == "paused"
  end

  test "runs and records list what happened", %{conn: conn} do
    wf =
      workflow(
        graph(
          [
            {"s", @manual, %{}},
            {"save", "automation.save_record", %{"collection" => "judged", "key" => "{{ id }}"}}
          ],
          [{"s", "out", "save"}]
        )
      )

    {:ok, _} = Engine.start_run(wf, %{"id" => "p1", "score" => 8}, title: "post p1")
    drain()

    {:ok, _, html} = live(conn, path("/runs"))
    assert html =~ "post p1"

    {:ok, _, html} = live(conn, path("/records"))
    assert html =~ "judged"
    assert html =~ "p1"
  end

  test "a viewer sees but cannot change", %{conn: conn} do
    wf = workflow(line_graph())
    conn = as_viewer(conn)
    {:ok, view, html} = live(conn, path(""))
    refute html =~ "New workflow"

    {:ok, view2, _} = live(conn, path("/workflows/" <> wf.uuid))
    html = render_hook(view2, "flow:add", %{"type" => "test.double", "x" => 0, "y" => 0})
    assert html =~ "not change it"
    assert length(Graph.nodes(Workflows.get(wf.uuid).graph)) == 3
    _ = view
  end

  test "junk from the browser or the URL does not crash a page", %{conn: conn} do
    {:ok, wf} = Workflows.create(%{name: "Junk"})
    {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))

    render_hook(view, "flow:add", %{"type" => @manual, "x" => "abc", "y" => nil})

    render_hook(view, "flow:paste", %{
      "nodes" => ["x", %{"id" => 5}],
      "edges" => "e",
      "x" => "1",
      "y" => []
    })

    render_hook(view, "flow:wire_dropped", %{
      "from" => "a",
      "from_port" => "out",
      "x" => "q",
      "y" => %{}
    })

    render_click(view, "panel", %{"panel" => "nonsense"})
    assert render(view) =~ "Junk"

    {:ok, _, _} = live(conn, path("/runs?workflow=not-a-uuid&status[]=x"))
    {:ok, _, _} = live(conn, path("/records?c[]=x"))
  end
end
