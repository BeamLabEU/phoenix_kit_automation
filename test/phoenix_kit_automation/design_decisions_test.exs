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
end
