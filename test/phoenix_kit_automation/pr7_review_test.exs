defmodule PhoenixKitAutomation.Pr7ReviewTest do
  # What the review of PR #7 fixed.
  use PhoenixKitAutomation.LiveCase, async: false

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Engine, Workflows}
  alias PhoenixKitAutomation.Schemas.Record
  alias PhoenixKitAutomation.Test.Repo

  @manual "automation.manual"

  defp path(rest), do: Routes.path("/admin/automation" <> rest)

  defp tuned(settings) do
    {:ok, wf} = Workflows.create(%{name: "Tuned"})

    {:ok, wf} =
      Workflows.save_graph(
        wf,
        graph(
          [{"start", @manual, %{}}, {"t", "test.tuned", settings}],
          [{"start", "out", "t"}]
        )
      )

    wf
  end

  defp settings_panel(conn, wf) do
    {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
    render_click(view, "panel", %{"panel" => "workflow"})
    view
  end

  describe "workflow settings" do
    test "a value that is no text is refused without ending the page", %{conn: conn} do
      wf = tuned(%{})
      {:ok, wf} = Workflows.update_settings(wf, %{"budget" => "5"})
      view = settings_panel(conn, wf)

      render_change(view, "workflow_meta", %{"name" => "Tuned", "budget" => %{"a" => "1"}})
      render_change(view, "workflow_meta", %{"name" => "Tuned", "budget" => [%{"a" => "1"}]})

      assert has_element?(view, "#meta-error-budget", "Not saved")
      assert Workflows.get(wf.uuid).settings["budget"] == "5"
    end

    test "nothing is said to be saved when the save failed", %{conn: conn} do
      view = settings_panel(conn, tuned(%{}))
      render_change(view, "workflow_meta", %{"name" => "", "max_concurrency" => "500"})

      refute has_element?(view, "#meta-error-max_concurrency")
    end

    test "the words are gone when the panel is opened again", %{conn: conn} do
      view = settings_panel(conn, tuned(%{}))
      render_change(view, "workflow_meta", %{"name" => "Tuned", "budget" => "abc"})
      assert has_element?(view, "#meta-error-budget")

      render_click(view, "panel", %{"panel" => "workflow"})
      render_click(view, "panel", %{"panel" => "workflow"})
      assert has_element?(view, "#workflow-meta")
      refute has_element?(view, "#meta-error-budget")
    end
  end

  test "an advanced switch saved as off does not open the Advanced group", %{conn: conn} do
    for {settings, open?} <- [{%{"strict" => false}, false}, {%{"strict" => true}, true}] do
      wf = tuned(settings)
      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
      render_hook(view, "flow:select", %{"nodes" => ["t"], "edges" => []})

      assert has_element?(view, "#node-advanced-t[open]") == open?
    end
  end

  describe "the note on queued runs in Live threads" do
    setup do
      wf =
        workflow(
          graph([{"start", @manual, %{}}, {"d", "test.double", %{}}], [{"start", "out", "d"}]),
          %{"max_concurrency" => 1}
        )

      {:ok, _} = Engine.start_run(wf, %{"n" => 1}, title: "going")
      {:ok, wf: wf}
    end

    test "is not shown while every queued run is held", %{conn: conn, wf: wf} do
      {:ok, _} = Engine.start_run(wf, %{"n" => 2}, title: "next", dedupe_key: "k2")
      {:ok, view, _} = live(conn, path("/live"))
      assert has_element?(view, "#threads-queued-note")

      {:ok, _} = Workflows.update(Workflows.get(wf.uuid), %{status: "paused"})
      {:ok, view, html} = live(conn, path("/live"))
      assert html =~ "Held: the workflow is switched off"
      refute has_element?(view, "#threads-queued-note")
    end

    test "does not promise that switching off holds a run started by hand", %{conn: conn, wf: wf} do
      {:ok, _} = Engine.start_run(wf, %{"n" => 2}, title: "by hand")
      {:ok, _} = Workflows.update(Workflows.get(wf.uuid), %{status: "paused"})

      {:ok, view, _} = live(conn, path("/live"))
      assert has_element?(view, "#threads-queued-note", "started by hand")
    end
  end

  test "Load older counts the records again", %{conn: conn} do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    row = fn i ->
      %{
        uuid: UUIDv7.generate(),
        collection: "many",
        key: "k#{i}",
        data: %{"i" => i},
        inserted_at: now,
        updated_at: now
      }
    end

    Repo.insert_all(Record, Enum.map(1..401, row))
    {:ok, view, _} = live(conn, path("/records?c=many"))
    assert has_element?(view, "#records-shown", "200 of 401")

    Repo.insert_all(Record, Enum.map(402..410, row))
    view |> element("#records-load-older") |> render_click()
    assert has_element?(view, "#records-shown", "400 of 410")
  end

  test "Runs reads the versions of the page at once", %{conn: conn} do
    for i <- 1..3 do
      wf =
        workflow(
          graph([{"start", @manual, %{}}], [])
          |> update_in(["nodes"], fn [t] -> [Map.put(t, "name", "Trigger #{i}")] end)
        )

      {:ok, _} = Engine.start_run(wf, %{}, title: "run #{i}")
    end

    test = self()
    handler = "pr7-versions-#{System.unique_integer()}"

    :telemetry.attach(
      handler,
      [:phoenix_kit_automation, :test, :repo, :query],
      fn _, _, meta, _ ->
        if meta[:source] == "phoenix_kit_automation_versions", do: send(test, :versions_read)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    {:ok, _view, html} = live(conn, path("/runs"))
    for i <- 1..3, do: assert(html =~ "Trigger #{i}")

    # The page loads twice: once for the request, once connected.
    assert_received :versions_read
    assert_received :versions_read
    refute_received :versions_read
  end
end
