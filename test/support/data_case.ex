defmodule PhoenixKitAutomation.DataCase do
  @moduledoc false
  use ExUnit.CaseTemplate

  using do
    quote do
      import Ecto.Query
      import PhoenixKitAutomation.DataCase
      alias PhoenixKitAutomation.Test.Repo
    end
  end

  setup tags do
    pid =
      Ecto.Adapters.SQL.Sandbox.start_owner!(PhoenixKitAutomation.Test.Repo,
        shared: not tags[:async]
      )

    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    PhoenixKitAutomation.Registry.reload()
    :ok
  end

  @doc "Runs every queued automation job, and the jobs they queue, until none is left."
  def drain(limit \\ 50) do
    Enum.reduce_while(1..limit, 0, fn _, acc ->
      case Oban.drain_queue(queue: :automation, with_scheduled: true, with_safety: false) do
        %{success: 0, failure: 0, discard: 0, cancelled: 0} -> {:halt, acc}
        %{success: s} -> {:cont, acc + s}
      end
    end)
  end

  @doc "A graph from a compact description: nodes `{id, type, settings}`, edges `{from, port, to}`."
  def graph(nodes, edges) do
    %{
      "nodes" =>
        Enum.map(nodes, fn {id, type, settings} ->
          %{
            "id" => id,
            "type" => type,
            "name" => id,
            "settings" => settings,
            "position" => %{"x" => 0, "y" => 0}
          }
        end),
      "edges" =>
        edges
        |> Enum.with_index()
        |> Enum.map(fn {{from, port, to}, i} ->
          %{"id" => "e#{i}", "from" => from, "from_port" => port, "to" => to, "to_port" => "in"}
        end)
    }
  end

  def workflow(graph, settings \\ %{}) do
    {:ok, wf} =
      PhoenixKitAutomation.Workflows.create(%{name: "WF #{System.unique_integer([:positive])}"})

    {:ok, wf} = PhoenixKitAutomation.Workflows.save_graph(wf, graph)
    {:ok, wf} = PhoenixKitAutomation.Workflows.update_settings(wf, settings)
    {:ok, wf} = PhoenixKitAutomation.Workflows.activate(wf)
    wf
  end

  def steps_by_node(run) do
    run
    |> PhoenixKitAutomation.Workflows.steps()
    |> Enum.group_by(& &1.node_id)
  end
end
