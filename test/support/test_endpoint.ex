defmodule PhoenixKitAutomation.Test.Endpoint do
  @moduledoc false
  use Phoenix.Endpoint, otp_app: :phoenix_kit_automation

  @session_options [
    store: :cookie,
    key: "_pk_automation_test",
    signing_salt: "automation-test-salt",
    same_site: "Lax"
  ]

  socket("/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]])

  plug(Plug.Session, @session_options)
  plug(PhoenixKitAutomation.Test.Router)
end
