defmodule PhoenixKitAutomation.Web.Redact do
  @moduledoc false
  # Settings without their credentials, for whoever may look but not change:
  # values under names like "token" or "Authorization" (a setting's own, or
  # those of a header or field list), and the password and such parameters of
  # an address. By name only: a secret typed into a body or a prompt is shown.

  alias PhoenixKitAutomation.Graph

  @secret ~r/auth|token|key|secret|password|cookie|session/i
  @mask "••••"

  # Settings whose names look like a credential's and are not.
  @plain ~w(key output_key)

  @doc "A graph with each node's settings masked."
  def graph(graph) do
    nodes =
      Enum.map(Graph.nodes(graph), fn
        %{"settings" => %{} = s} = n -> Map.put(n, "settings", settings(s))
        n -> n
      end)

    Map.put(graph, "nodes", nodes)
  end

  @doc "A settings map (or any value inside one) masked."
  # A key/value pair (a header, a field list row) — exactly those two keys,
  # so a node's whole settings map that happens to hold both is walked
  # key by key like any other map.
  def settings(%{"key" => name, "value" => _} = pair)
      when is_binary(name) and map_size(pair) == 2 do
    if Regex.match?(@secret, name),
      do: Map.put(pair, "value", @mask),
      else: Map.update!(pair, "value", &settings/1)
  end

  def settings(%{} = map) do
    Map.new(map, fn
      {k, v} when is_binary(v) and v != "" and is_binary(k) and k not in @plain ->
        {k, if(Regex.match?(@secret, k), do: @mask, else: address(v))}

      {k, v} ->
        {k, settings(v)}
    end)
  end

  def settings(list) when is_list(list), do: Enum.map(list, &settings/1)
  def settings(text) when is_binary(text), do: address(text)
  def settings(other), do: other

  @doc """
  A text that was cut off, masked. It can end inside an address, before the "@"
  the mask looks for, so an address whose host does not end is masked too.
  """
  def cut_text(text) when is_binary(text),
    do:
      text
      |> address()
      |> String.replace(~r{(https?://)(?!#{@mask})[^/?#\s]*\z}i, "\\1#{@mask}")

  # `https://user:password@host/?api_key=…`; a parameter filled from the item
  # (`?key={{ id }}`) is no credential.
  defp address(text) do
    if text =~ ~r{https?://}i do
      text
      |> String.replace(~r{(https?://)[^/?#\s@]*@}i, "\\1#{@mask}@")
      |> String.replace(
        ~r/([?&][^=&#\s]*(?:auth|token|key|secret|password|session)[^=&#\s]*=)(?!\{\{)[^&#\s]+/i,
        "\\1#{@mask}"
      )
    else
      text
    end
  end
end
