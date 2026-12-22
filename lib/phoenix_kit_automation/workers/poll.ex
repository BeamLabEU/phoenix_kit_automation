defmodule PhoenixKitAutomation.Workers.Poll do
  @moduledoc "Polls one workflow's triggers now (a wake-up message arrived)."
  use Oban.Worker,
    queue: :automation,
    max_attempts: 1,
    unique: [period: 5, keys: [:workflow], states: [:available, :scheduled]]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"workflow" => uuid}}) do
    if PhoenixKitAutomation.enabled?(), do: PhoenixKitAutomation.Triggers.poll(uuid)
    :ok
  end
end
