defmodule PhoenixKitAutomation.Test.Hooks do
  @moduledoc false
  import Phoenix.Component, only: [assign: 3]

  alias PhoenixKit.Users.Auth.Scope

  # "owner" (default) may do everything; "viewer" holds only the base key.
  def on_mount(:assign_scope, _params, session, socket) do
    # As a host's locale plug does: core puts the locale on the process.
    if locale = session["locale"], do: Gettext.put_locale(locale)

    scope =
      case session["role"] do
        "viewer" ->
          %Scope{
            authenticated?: true,
            cached_roles: ["User"],
            cached_permissions: MapSet.new(["automation"])
          }

        _ ->
          %Scope{
            authenticated?: true,
            cached_roles: ["Owner"],
            cached_permissions: MapSet.new(["*"])
          }
      end

    {:cont, assign(socket, :phoenix_kit_current_scope, scope)}
  end
end
