defmodule PhoenixKitAutomation.LiveCase do
  @moduledoc false
  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox

  using do
    quote do
      @endpoint PhoenixKitAutomation.Test.Endpoint
      import Phoenix.ConnTest
      import Phoenix.LiveViewTest

      import PhoenixKitAutomation.DataCase,
        only: [drain: 0, drain: 1, graph: 2, workflow: 1, workflow: 2]

      import PhoenixKitAutomation.LiveCase
    end
  end

  setup tags do
    pid =
      Sandbox.start_owner!(PhoenixKitAutomation.Test.Repo,
        shared: not tags[:async]
      )

    on_exit(fn -> Sandbox.stop_owner(pid) end)
    PhoenixKitAutomation.Registry.reload()
    {:ok, conn: Phoenix.ConnTest.build_conn() |> Plug.Test.init_test_session(%{})}
  end

  def as_viewer(conn), do: Plug.Test.init_test_session(conn, %{"role" => "viewer"})

  @doc "The same visitor, reading the pages in `locale`."
  def in_locale(conn, locale), do: Plug.Conn.put_session(conn, "locale", locale)
end
