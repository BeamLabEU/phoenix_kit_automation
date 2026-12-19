defmodule PhoenixKitAutomation.Test.Nodes do
  @moduledoc "Nodes for the engine tests: a provider the way a module offers them."

  def automation_nodes do
    [
      %{
        key: "test.double",
        name: "Double",
        run: {__MODULE__, :double},
        settings: [%{key: "field", default: "n"}]
      },
      %{key: "test.flaky", name: "Flaky", run: {__MODULE__, :flaky}, max_attempts: 3},
      %{key: "test.boom", name: "Boom", run: {__MODULE__, :boom}},
      %{key: "test.costly", name: "Costly", run: {__MODULE__, :costly}},
      %{
        key: "test.echo",
        name: "Echo",
        run: {__MODULE__, :echo},
        settings: [%{key: "text", type: :template}]
      },
      %{key: "test.slow", name: "Slow", run: {__MODULE__, :slow}, timeout: 100}
    ]
  end

  def double(input, s, _ctx), do: {:ok, (input[s["field"]] || 0) * 2}

  def flaky(_input, _s, ctx) do
    if ctx.attempt < 3, do: {:error, :temporary}, else: {:ok, "worked on attempt #{ctx.attempt}"}
  end

  def boom(_input, _s, _ctx), do: raise("kaboom")
  def costly(_input, _s, _ctx), do: {:ok, "paid", %{cost: 0.75}}
  def echo(_input, s, _ctx), do: {:ok, s["text"]}

  def slow(_input, _s, _ctx) do
    Process.sleep(1_000)
    {:ok, "late"}
  end
end
