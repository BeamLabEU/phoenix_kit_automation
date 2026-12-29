defmodule PhoenixKitAutomation.Pr6ReviewTest do
  # What the review of PR #6 fixed.
  use PhoenixKitAutomation.DataCase, async: false

  alias PhoenixKitAutomation.{Engine, Workflows}

  @manual "automation.manual"

  setup do
    on_exit(fn -> Application.delete_env(:phoenix_kit_automation, :test_cost) end)
  end

  defp run!(cost, settings \\ %{}, more \\ {[], []}) do
    Application.put_env(:phoenix_kit_automation, :test_cost, cost)
    {nodes, edges} = more

    wf =
      workflow(
        graph(
          [{"s", @manual, %{}}, {"b", "test.billed_retry", %{}} | nodes],
          [{"s", "out", "b"} | edges]
        ),
        settings
      )

    {:ok, run} = Engine.start_run(wf, %{})
    drain()
    Workflows.get_run(run.uuid)
  end

  defp step(run, node), do: run |> steps_by_node() |> Map.get(node, []) |> List.first()

  test "a failed attempt that takes the run over its budget is not tried again" do
    run = run!(0.75, %{"budget" => "0.50"})

    assert run.status == "failed"
    assert run.error["error"]["kind"] == "budget"
    assert Decimal.equal?(run.cost, Decimal.new("0.75"))
    # Failed with its own reason, so a person can still retry it.
    assert %{status: "failed", attempt: 1, error: %{}} = step(run, "b")
  end

  test "a failed attempt within the budget is tried again, up to the budget" do
    run = run!(0.3, %{"budget" => "0.50"})

    assert run.error["error"]["kind"] == "budget"
    assert step(run, "b").attempt == 2
  end

  test "out of budget with an error output wired, the run still stops at the budget" do
    more = {[{"h", "test.double", %{}}], [{"b", "error", "h"}]}
    run = run!(0.75, %{"budget" => "0.50"}, more)

    assert run.status == "failed"
    assert run.error["error"]["kind"] == "budget"
    assert step(run, "b").attempt == 1
    assert step(run, "h").status == "cancelled"
  end

  test "without a budget every attempt is made and counted" do
    run = run!(0.75)

    assert run.error["node"] == "b"
    assert step(run, "b").attempt == 3
    assert Decimal.equal?(run.cost, Decimal.new("2.25"))
    assert Decimal.equal?(step(run, "b").cost, Decimal.new("2.25"))
  end

  test "a failure whose cost is not known is a plain failure, tried again" do
    run = run!(nil)

    assert step(run, "b").attempt == 3
    assert Decimal.equal?(run.cost, 0)
  end

  test "a success with a cost that is no number completes, counting nothing" do
    Application.put_env(:phoenix_kit_automation, :test_cost, Decimal.new("NaN"))

    wf =
      workflow(
        graph([{"s", @manual, %{}}, {"p", "test.priced", %{}}], [{"s", "out", "p"}]),
        %{"budget" => "0.50"}
      )

    {:ok, run} = Engine.start_run(wf, %{})
    drain()
    run = Workflows.get_run(run.uuid)

    assert run.status == "succeeded"
    assert Decimal.equal?(run.cost, 0)
  end

  for cost <- ["NaN", "Infinity"] do
    test "a cost of #{cost} is a bad return and never reaches the totals" do
      run = run!(Decimal.new(unquote(cost)), %{"budget" => "0.50"})

      assert run.status == "failed"
      assert step(run, "b").attempt == 1
      assert Decimal.equal?(run.cost, 0)
    end
  end
end
