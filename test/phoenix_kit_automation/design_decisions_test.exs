defmodule PhoenixKitAutomation.DesignDecisionsTest do
  use PhoenixKitAutomation.LiveCase, async: false

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Engine, Workflows}

  @manual "automation.manual"

  defp path(rest), do: Routes.path("/admin/automation" <> rest)

  defp line do
    graph([{"s", @manual, %{}}, {"d", "test.double", %{}}], [{"s", "out", "d"}])
  end

  describe "json_safe" do
    test "turns a port into text, so a run holding one can be stored" do
      port = Port.open({:spawn, "cat"}, [:binary])

      try do
        assert Engine.json_safe(%{"p" => port}) == %{"p" => "<port>"}
        assert is_binary(JSON.encode!(Engine.json_safe(%{"p" => port})))
      after
        Port.close(port)
      end
    end
  end

  describe "Run on the workflows page" do
    test "starts a run of the running version and opens it", %{conn: conn} do
      wf = workflow(line())
      {:ok, view, _} = live(conn, path(""))

      assert {:error, {:live_redirect, %{to: to}}} =
               view |> element("#wf-run-" <> wf.uuid) |> render_click()

      assert [run] = Workflows.runs(workflow: wf.uuid)
      assert to =~ run.uuid
      assert run.version_uuid == wf.active_version_uuid
    end

    test "is not offered to someone who may only watch", %{conn: conn} do
      wf = workflow(line())
      {:ok, view, _} = live(as_viewer(conn), path(""))
      refute has_element?(view, "#wf-run-" <> wf.uuid)
    end
  end

  describe "switching a workflow back on from the list" do
    test "resumes the version it ran, leaving later draft edits a draft", %{conn: conn} do
      wf = workflow(line())
      v1 = wf.active_version_uuid
      {:ok, wf} = Workflows.deactivate(wf)

      edited =
        graph(
          [{"s", @manual, %{}}, {"d", "test.double", %{}}, {"e", "test.double", %{}}],
          [{"s", "out", "d"}, {"d", "out", "e"}]
        )

      {:ok, _} = Workflows.save_graph(wf, edited)
      versions = length(Workflows.versions(wf))

      {:ok, view, _} = live(conn, path(""))
      html = render_click(view, "activate", %{"uuid" => wf.uuid})

      assert html =~ "with the version it ran before"
      wf = Workflows.get(wf.uuid)
      assert wf.status == "active"
      assert wf.active_version_uuid == v1
      assert length(Workflows.versions(wf)) == versions
      assert length(wf.graph["nodes"]) == 3
    end

    test "reactivate/2 refuses a workflow never switched on" do
      {:ok, wf} = Workflows.create(%{name: "Never on"})
      assert {:error, :never_on} = Workflows.reactivate(wf)
    end
  end
end
