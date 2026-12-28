defmodule PhoenixKitAutomation.FieldNamesTest do
  # The name a For each or a Collect puts a value under can be filled from the
  # item. Filled with an object or a list it is no name.
  use PhoenixKitAutomation.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKitAutomation.Engine
  alias PhoenixKitAutomation.Schemas.{Run, Step}

  @leak "item-piece-41c"

  defp run(each, collect) do
    wf =
      workflow(
        graph(
          [
            {"start", "automation.manual", %{}},
            {"each", "automation.for_each", Map.put(each, "list", "{{ list }}")},
            {"d", "test.double", %{}},
            {"all", "automation.collect", collect}
          ],
          [{"start", "out", "each"}, {"each", "item", "d"}, {"d", "out", "all"}]
        )
      )

    input = %{"list" => [1, 2], "n" => 1, "meta" => %{"note" => @leak}, "names" => [@leak]}
    {:ok, run} = Engine.start_run(wf, input)

    log =
      capture_log(fn -> Oban.drain_queue(queue: :automation, with_scheduled: true) end) <>
        capture_log(fn -> Oban.drain_queue(queue: :automation, with_recursion: true) end)

    errors = inspect(Enum.map(Repo.all(Oban.Job), & &1.errors), printable_limit: :infinity)
    {Repo.get!(Run, run.uuid), errors, log}
  end

  for filled <- ["{{ meta }}", "{{ names }}"] do
    test "For each names its element \"element\" when the name is #{filled}" do
      {run, errors, log} = run(%{"as" => unquote(filled)}, %{})

      refute errors =~ @leak
      refute log =~ @leak
      assert run.status == "succeeded"

      items = Repo.all(from(s in Step, where: s.node_id == "d", select: s.input))
      assert Enum.map(items, & &1["element"]) |> Enum.sort() == [1, 2]
    end

    test "Collect puts the list under \"items\" when the name is #{filled}" do
      {run, errors, log} = run(%{}, %{"field" => unquote(filled)})

      refute errors =~ @leak
      refute log =~ @leak
      assert run.status == "succeeded"

      step = Repo.get_by!(Step, run_uuid: run.uuid, node_id: "all")
      assert length(step.output["items"]) == 2
    end
  end
end
