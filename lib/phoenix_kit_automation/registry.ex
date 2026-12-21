defmodule PhoenixKitAutomation.Registry do
  @moduledoc """
  The nodes on offer: Automation's own, every PhoenixKit module's that exports
  `automation_nodes/0`, and the host's (`config :phoenix_kit_automation,
  node_providers: [MyApp.Nodes]`). Cached in `:persistent_term`, rebuilt when
  the set of modules changes; `reload/0` forces it.

  A node whose module is switched off stays known (runs in flight keep
  working) but is marked `available: false` for the palette.
  """

  require Logger

  alias PhoenixKitAutomation.Node

  @key {__MODULE__, :nodes}

  @doc "All nodes, by key."
  @spec all() :: %{String.t() => Node.t()}
  def all do
    providers = providers()

    case :persistent_term.get(@key, nil) do
      {^providers, nodes} -> nodes
      _ -> build(providers)
    end
  end

  @doc "One node by key, or nil."
  def get(key), do: Map.get(all(), key)

  @doc "Nodes grouped by category for the palette, triggers first."
  def palette do
    all()
    |> Map.values()
    |> Enum.sort_by(&{kind_order(&1.kind), &1.category, &1.name})
    |> Enum.group_by(& &1.category)
    |> Enum.sort_by(fn {cat, [n | _]} -> {kind_order(n.kind), cat} end)
  end

  @doc "Forgets the cache."
  def reload, do: :persistent_term.erase(@key)

  defp kind_order(:trigger), do: 0
  defp kind_order(:logic), do: 2
  defp kind_order(_), do: 1

  defp build(providers) do
    nodes =
      providers
      |> Enum.flat_map(fn mod ->
        mod
        |> safe_nodes()
        |> Enum.flat_map(fn map ->
          case safe_from_map(map, mod) do
            {:ok, node} ->
              [node]

            {:error, why} ->
              Logger.warning(
                "[Automation] #{inspect(mod)} offers an unusable node: #{inspect(why)}"
              )

              []
          end
        end)
      end)
      |> Enum.reduce(%{}, fn node, acc ->
        if Map.has_key?(acc, node.key) do
          Logger.warning("[Automation] node #{node.key} offered twice; keeping the first")
          acc
        else
          Map.put(acc, node.key, node)
        end
      end)

    :persistent_term.put(@key, {providers, nodes})
    nodes
  end

  defp safe_nodes(mod) do
    case mod.automation_nodes() do
      list when is_list(list) -> list
      _ -> []
    end
  rescue
    e ->
      Logger.warning(
        "[Automation] #{inspect(mod)}.automation_nodes/0 raised: #{Exception.message(e)}"
      )

      []
  end

  @doc false
  def providers do
    kit =
      if Code.ensure_loaded?(PhoenixKit.ModuleRegistry),
        do: PhoenixKit.ModuleRegistry.all_modules(),
        else: []

    configured = Application.get_env(:phoenix_kit_automation, :node_providers, [])

    ([PhoenixKitAutomation.Nodes.Builtin] ++ kit ++ configured)
    |> Enum.uniq()
    |> Enum.filter(&(Code.ensure_loaded?(&1) and function_exported?(&1, :automation_nodes, 0)))
  end

  # One malformed node map is that node's problem, never the registry's.
  defp safe_from_map(%{} = map, mod) do
    Node.from_map(map, mod)
  rescue
    e -> {:error, {:malformed, Exception.message(e) |> String.slice(0, 200)}}
  end

  defp safe_from_map(other, _mod), do: {:error, {:not_a_map, inspect(other, limit: 3)}}
end
