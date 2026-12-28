defmodule PhoenixKitAutomation.Isolate do
  @moduledoc false
  # Runs code that is not the engine's own (a node, a trigger) where its crash
  # cannot take the caller along. A linked process of that code which crashes
  # sends an exit signal no `catch` stops, and the job would die with the whole
  # reason, settings and all. A process of our own between the two takes the
  # signal: it holds the task and its time limit, and ends it when the caller
  # ends (a job cancelled, killed or over Oban's time).

  @doc """
  What `fun` returned, the reason the process running it ended for, or
  `:timeout`. `fun` sees the caller in `$callers`.
  """
  @spec run((-> term()), timeout()) :: {:ok, term()} | {:exit, term()} | :timeout
  def run(fun, timeout \\ :infinity) do
    caller = self()
    callers = [caller | Process.get(:"$callers", [])]
    tag = make_ref()

    {keeper, ref} = spawn_monitor(fn -> keep(caller, tag, fun, callers, timeout) end)

    receive do
      {^tag, outcome} ->
        Process.demonitor(ref, [:flush])
        outcome

      {:DOWN, ^ref, :process, ^keeper, reason} ->
        {:exit, reason}
    end
  end

  defp keep(caller, tag, fun, callers, timeout) do
    Process.flag(:trap_exit, true)
    caller_ref = Process.monitor(caller)

    %Task{ref: ref} =
      task =
      Task.async(fn ->
        Process.put(:"$callers", callers)
        fun.()
      end)

    receive do
      {^ref, result} ->
        send(caller, {tag, {:ok, result}})

      {:DOWN, ^ref, :process, _pid, reason} ->
        send(caller, {tag, {:exit, reason}})

      # Killed outright: code that traps exits goes with the caller too.
      {:DOWN, ^caller_ref, :process, _pid, _reason} ->
        Task.shutdown(task, :brutal_kill)
    after
      timeout ->
        send(caller, {tag, stopped(Task.shutdown(task, :brutal_kill))})
    end
  end

  # An answer that came as the time ran out still counts.
  defp stopped(nil), do: :timeout
  defp stopped(outcome), do: outcome
end
