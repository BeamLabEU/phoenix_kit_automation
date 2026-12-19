defmodule PhoenixKitAutomation.Workers.Tick do
  @moduledoc "Every minute: expired leases, due waits, deadlines, queued runs (`Engine.tick/0`) and trigger polls."
  use Oban.Worker, queue: :automation, max_attempts: 1, unique: [period: 50]

  @impl Oban.Worker
  def perform(_job) do
    PhoenixKitAutomation.Engine.tick()
    PhoenixKitAutomation.Triggers.poll_all()
    :ok
  end
end
