defmodule PhoenixKitAutomation.Workers.Tick do
  @moduledoc "Every minute: expired leases, due waits, deadlines, queued runs (`Engine.tick/0`) and trigger polls; once an hour, old finished runs (`Workflows.prune_runs/1`)."
  use Oban.Worker, queue: :automation, max_attempts: 1, unique: [period: 50]

  @impl Oban.Worker
  def perform(_job) do
    PhoenixKitAutomation.Engine.tick()
    # Switched off under Modules: nothing new starts; runs going carry on.
    if PhoenixKitAutomation.enabled?(), do: PhoenixKitAutomation.Triggers.poll_all()
    maybe_prune()
    :ok
  end

  # Old finished runs go once an hour (per node; deleting is idempotent).
  defp maybe_prune do
    last = :persistent_term.get({__MODULE__, :pruned_at}, nil)
    now = System.monotonic_time(:second)

    if last == nil or now - last >= 3_600 do
      :persistent_term.put({__MODULE__, :pruned_at}, now)
      PhoenixKitAutomation.Workflows.prune_runs()
    end
  rescue
    _ -> :error
  end
end
