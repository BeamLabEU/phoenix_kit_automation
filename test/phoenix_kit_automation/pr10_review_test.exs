defmodule PhoenixKitAutomation.Pr10ReviewTest do
  @moduledoc "What the review of PR #10 (translations) fixed."
  use PhoenixKitAutomation.LiveCase, async: true

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.Workflows

  describe "the node search" do
    setup %{conn: conn} do
      {:ok, wf} = Workflows.create(%{name: "Search"})
      {:ok, view, _} = live(conn, Routes.path("/admin/automation/workflows/" <> wf.uuid))
      %{view: view}
    end

    test "does not find every node by the module their keys start with", %{view: view} do
      # "automation" holds "auto", "mat", "to" and "on".
      for q <- ["auto", "mat"] do
        refute found?(view, q, "automation.if"), q
        refute found?(view, q, "automation.merge"), q
      end

      # "On a schedule" has it in its name; "If" and "Merge" nowhere.
      assert found?(view, "on a", "automation.schedule")
      refute found?(view, "tomation", "automation.schedule")
    end

    test "finds a node by its own part of the key, and by the whole key", %{view: view} do
      assert found?(view, "run_work", "automation.run_workflow")
      refute found?(view, "run_work", "automation.wait")

      assert found?(view, "automation.save_record", "automation.save_record")
      refute found?(view, "automation.save_record", "automation.if")
    end
  end

  defp found?(view, query, key) do
    render_change(view, "palette_search", %{"q" => query}) =~ ~s(phx-value-type="#{key}")
  end
end
