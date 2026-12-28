defmodule PhoenixKitAutomation.Triggers.Listener do
  @moduledoc """
  Subscribes to the `wake:` topics of active workflows' triggers and queues a
  poll when anything arrives there. A lost message costs at most a minute:
  the tick polls anyway. Refreshes its subscriptions when a workflow changes
  (`{:automation_workflow_changed, uuid}` on the Automation topic) and every
  five minutes.

  It subscribes after start, not in `init/1`, and tries again every second
  until the host's PubSub is up: a host that starts PhoenixKit's supervisor
  before its own PubSub must not crash at boot.
  """
  use GenServer
  require Logger

  alias PhoenixKitAutomation.Triggers
  alias PhoenixKitAutomation.Workers.Poll

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts), do: {:ok, %{topics: %{}}, {:continue, :subscribe}}

  @impl true
  def handle_continue(:subscribe, state), do: {:noreply, subscribe(state)}

  @impl true
  def handle_info(:subscribe, state), do: {:noreply, subscribe(state)}

  def handle_info(:refresh, state) do
    Process.send_after(self(), :refresh, :timer.minutes(5))
    {:noreply, refresh(state)}
  end

  def handle_info({:automation_workflow_changed, _uuid}, state), do: {:noreply, refresh(state)}

  def handle_info({:automation_run, _, _, _}, state), do: {:noreply, state}

  def handle_info(_message, state) do
    # Something on a wake topic: we cannot tell which topic a plain message
    # came from, so every workflow listening on any topic polls (cheap, unique jobs).
    state.topics
    |> Map.values()
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.each(&queue_poll/1)

    {:noreply, state}
  end

  defp subscribe(state) do
    PhoenixKit.PubSubHelper.subscribe(PhoenixKitAutomation.Engine.topic())
    send(self(), :refresh)
    state
  rescue
    # The PubSub's registry is not started yet.
    ArgumentError ->
      Process.send_after(self(), :subscribe, 1_000)
      state
  end

  defp refresh(state) do
    topics =
      try do
        Triggers.wake_topics()
      rescue
        e ->
          # The class alone: a graph that does not load is quoted whole by the
          # message, its nodes' settings included.
          Logger.debug("[Automation] trigger topics not read: #{inspect(e.__struct__)}")
          state.topics
      end

    old = Map.keys(state.topics)
    new = Map.keys(topics)
    Enum.each(new -- old, &PhoenixKit.PubSubHelper.subscribe/1)

    Enum.each(old -- new, fn t ->
      Phoenix.PubSub.unsubscribe(PhoenixKit.PubSubHelper.pubsub(), t)
    end)

    %{state | topics: topics}
  end

  defp queue_poll(workflow_uuid) do
    name = Application.get_env(:phoenix_kit_automation, :oban_name, Oban)
    Oban.insert(name, Poll.new(%{"workflow" => workflow_uuid}))
  rescue
    _ -> :ok
  end
end
