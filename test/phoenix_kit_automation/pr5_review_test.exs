defmodule PhoenixKitAutomation.Pr5ReviewTest do
  # What the review of PR #5 fixed.
  use PhoenixKitAutomation.LiveCase, async: false

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.Test.Repo
  alias PhoenixKitAutomation.Workflows

  # An editor open on a draft compares what is stored with what it shows. A
  # rename leaves the draft alone, so nothing "was changed elsewhere".
  for {name, stored} <- [
        {"a damaged draft", ~s(["x"])},
        {"a draft stored as null", "null"},
        {"an empty draft", "{}"}
      ] do
    test "a rename does not make the editor say #{name} was changed", %{conn: conn} do
      {:ok, wf} = Workflows.create(%{name: "Before"})

      Repo.query!(
        "UPDATE phoenix_kit_automation_workflows SET graph = '#{unquote(stored)}'::jsonb WHERE uuid = $1",
        [Ecto.UUID.dump!(wf.uuid)]
      )

      {:ok, view, _} = live(conn, Routes.path("/admin/automation/workflows/" <> wf.uuid))

      for name <- ["Once", "Twice"] do
        {:ok, _} = wf.uuid |> Workflows.get() |> Workflows.update(%{name: name})
        html = render(view)

        assert html =~ name
        refute html =~ "changed elsewhere"
      end
    end
  end

  test "a draft changed elsewhere is still said to be", %{conn: conn} do
    {:ok, wf} = Workflows.create(%{name: "Shared"})
    {:ok, view, _} = live(conn, Routes.path("/admin/automation/workflows/" <> wf.uuid))

    {:ok, _} = Workflows.save_graph(wf, graph([{"start", "automation.manual", %{}}], []))

    assert render(view) =~ "changed elsewhere"
  end
end
