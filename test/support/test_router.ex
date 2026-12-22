defmodule PhoenixKitAutomation.Test.Router do
  @moduledoc false
  use Phoenix.Router

  import Phoenix.LiveView.Router

  alias PhoenixKitAutomation.Web

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, {PhoenixKitAutomation.Test.Layouts, :root})
  end

  scope "/" do
    pipe_through(:browser)

    live_session :automation_test,
      layout: {PhoenixKitAutomation.Test.Layouts, :app},
      on_mount: {PhoenixKitAutomation.Test.Hooks, :assign_scope} do
      live("/admin/automation", Web.WorkflowsLive, :index)
      live("/admin/automation/workflows/:uuid", Web.EditorLive, :edit)
      live("/admin/automation/live", Web.LiveThreadsLive, :index)
      live("/admin/automation/runs", Web.RunsLive, :index)
      live("/admin/automation/runs/:uuid", Web.RunLive, :show)
      live("/admin/automation/records", Web.RecordsLive, :index)

      scope "/en", as: :en do
        live("/admin/automation", Web.WorkflowsLive, :index)
        live("/admin/automation/workflows/:uuid", Web.EditorLive, :edit)
        live("/admin/automation/live", Web.LiveThreadsLive, :index)
        live("/admin/automation/runs", Web.RunsLive, :index)
        live("/admin/automation/runs/:uuid", Web.RunLive, :show)
        live("/admin/automation/records", Web.RecordsLive, :index)
      end
    end
  end
end
