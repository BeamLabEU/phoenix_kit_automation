defmodule PhoenixKitAutomation.Log do
  @moduledoc false

  require Logger

  @doc "Writes a reason the screen does not show to the log."
  def failure(what, reason) do
    Logger.warning(
      "[Automation] #{what} failed: " <>
        inspect(loggable(reason), limit: 5, printable_limit: 500)
    )
  end

  # A changeset carries the values it was given: only its errors are logged.
  defp loggable(%Ecto.Changeset{errors: errors}), do: {:invalid, errors}
  # A crash's text quotes the exception's message or the call it died in,
  # which can carry an item's values: its class or kind is enough.
  defp loggable({:raised, text}), do: {:raised, exception_name(text)}
  defp loggable({kind, _}) when kind in [:exit, :throw], do: kind
  defp loggable({tag, reason}), do: {tag, loggable(reason)}
  defp loggable(%{__exception__: true, __struct__: module}), do: module
  defp loggable(reason), do: reason

  defp exception_name(text) do
    case is_binary(text) && Regex.run(~r/\A\*\* \(([A-Z][\w.]*)\)/, text) do
      [_, name] -> name
      _ -> "unnamed"
    end
  end
end
