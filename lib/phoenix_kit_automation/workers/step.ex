defmodule PhoenixKitAutomation.Workers.Step do
  @moduledoc "Runs one step (`PhoenixKitAutomation.Engine`). The step row is the state; the job only delivers."
  use Oban.Worker, queue: :automation, max_attempts: 3

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"step" => uuid} = args}) do
    case PhoenixKitAutomation.Engine.execute(uuid, force: args["force"] == true) do
      # The job keeps the text (`oban_jobs.errors`): the kind of the reason only.
      {:error, reason} when reason not in [:not_found] ->
        {:error, PhoenixKitAutomation.Log.kind_of(reason)}

      _ ->
        :ok
    end
  end

  # The node's own timeout bounds the call; this bounds the job.
  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(30)
end
