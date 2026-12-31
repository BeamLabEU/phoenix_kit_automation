defmodule PhoenixKitAutomation.Pr9ReviewTest do
  # What the review of PR #9 fixed.
  use PhoenixKitAutomation.LiveCase, async: true

  alias PhoenixKit.Utils.Routes

  @manual "automation.manual"

  defp path(rest), do: Routes.path("/admin/automation" <> rest)

  # A URL, an event and a stored graph can carry a map where a select's
  # value goes, and core's select raises on one.
  describe "a select's value that is no text" do
    test "in the address of Runs", %{conn: conn} do
      for query <- ["status[x]=1", "workflow[x]=1", "status[][x]=1"] do
        assert {:ok, view, _} = live(conn, path("/runs?" <> query))
        assert has_element?(view, "#runs-filter")
      end
    end

    test "in the schedule dialog", %{conn: conn} do
      wf = workflow(graph([{"s", "automation.schedule", %{"cron" => "0 3 * * 1"}}], []))
      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
      render_click(view, "when_open", %{"node" => "s"})
      assert has_element?(view, ~s|#when-form select[name="w[day]"] option[value="1"][selected]|)

      for key <- ~w(day time freq) do
        render_hook(view, "when_change", %{"w" => %{key => %{"x" => "1"}}})
      end

      # What was picked stays.
      assert has_element?(view, ~s|#when-form select[name="w[day]"] option[value="1"][selected]|)
    end

    test "in a node's stored settings", %{conn: conn} do
      wf =
        workflow(
          graph([{"s", @manual, %{}}, {"f", "automation.if", %{"mode" => %{"x" => 1}}}], [
            {"s", "out", "f"}
          ])
        )

      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
      render_hook(view, "flow:select", %{"nodes" => ["f"], "edges" => []})
      assert has_element?(view, ~s|#node-form-f select[name="s[mode]"]|)
    end
  end

  test "the filters keep what the address says", %{conn: conn} do
    wf = workflow(graph([{"s", @manual, %{}}], []))
    {:ok, view, _} = live(conn, path("/runs?status=waiting&workflow=" <> wf.uuid))
    assert has_element?(view, ~s|select[name="status"] option[value="waiting"][selected]|)
    assert has_element?(view, ~s|select[name="workflow"] option[value="#{wf.uuid}"][selected]|)
  end
end
