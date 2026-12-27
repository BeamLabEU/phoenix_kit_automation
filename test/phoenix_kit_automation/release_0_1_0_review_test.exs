defmodule PhoenixKitAutomation.Release010ReviewTest do
  @moduledoc "What the review before the 0.1.0 release fixed."
  use PhoenixKitAutomation.LiveCase, async: false

  import Ecto.Query

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Condition, Engine, Triggers, Workflows}
  alias PhoenixKitAutomation.Nodes.Builtin
  alias PhoenixKitAutomation.Schemas.Step

  @manual "automation.manual"

  defp node_step(run_uuid, node),
    do: Engine.repo().one(from(s in Step, where: s.run_uuid == ^run_uuid and s.node_id == ^node))

  test "a retried step stopped by another branch's failure runs again with the run" do
    # s → a → c, and s → b. `a` fails the run; retried, it is stopped by b's failure
    # before it ran.
    g =
      graph(
        [
          {"s", @manual, %{}},
          {"a", "test.late", %{}},
          {"c", "test.echo", %{"text" => "after a"}},
          {"b", "test.boom", %{}}
        ],
        [{"s", "out", "a"}, {"a", "out", "c"}, {"s", "out", "b"}]
      )

    on_exit(fn -> Application.delete_env(:phoenix_kit_automation, :late_fun) end)

    Application.put_env(:phoenix_kit_automation, :late_fun, fn _ ->
      {:answer, {:error, {:fatal, :first_time}}}
    end)

    {:ok, run} = Engine.start_run(workflow(g), %{"n" => 1})
    Engine.execute(node_step(run.uuid, "a").uuid)
    assert Workflows.get_run(run.uuid).status == "failed"

    Application.delete_env(:phoenix_kit_automation, :late_fun)
    {:ok, _} = Engine.retry_step(node_step(run.uuid, "a").uuid)
    Engine.execute(node_step(run.uuid, "b").uuid)
    assert Workflows.get_run(run.uuid).status == "failed"
    assert %{status: "cancelled", finished_at: nil} = node_step(run.uuid, "a")

    {:ok, _} = Engine.skip_step(node_step(run.uuid, "b").uuid)
    drain()

    assert Workflows.get_run(run.uuid).status == "succeeded"
    assert node_step(run.uuid, "a").status == "succeeded"
    assert node_step(run.uuid, "c").status == "succeeded"
  end

  describe "a rule" do
    test "never reads an item's own text as a template" do
      # The value is a placeholder; what it names holds text that looks like one.
      item = %{"a" => "secret", "b" => "{{ c }}", "c" => "secret"}
      rules = [%{"path" => "a", "op" => "eq", "value" => "{{ b }}"}]

      g =
        graph(
          [{"s", @manual, %{}}, {"i", "automation.if", %{"rules" => rules}}],
          [{"s", "out", "i"}]
        )

      {:ok, run} = Engine.start_run(workflow(g), item)
      drain()
      assert node_step(run.uuid, "i").ports == ["false"]
    end

    test "takes a field written as a placeholder" do
      rules = [%{"path" => "{{ score.total }}", "op" => "gte", "value" => "7"}]
      assert Condition.match?(rules, "all", %{"score" => %{"total" => 8}})
      refute Condition.match?(rules, "all", %{"score" => %{"total" => 6}})
    end
  end

  test "two long keys that start alike stay two keys" do
    start = String.duplicate("k", 300)
    a = Engine.fit_key(start <> "a")
    b = Engine.fit_key(start <> "b")
    assert a != b
    assert String.length(a) == 300
    assert Engine.fit_key(start) == start

    ctx = %{workflow_uuid: nil, run_uuid: nil}
    save = &Builtin.run_save_record(%{}, %{"collection" => "long", "key" => &1}, ctx)
    {:ok, one} = save.(start <> "a")
    {:ok, two} = save.(start <> "b")
    assert one["record_uuid"] != two["record_uuid"]
    assert length(Workflows.records("long")) == 2
  end

  test "a due wait whose job is still queued is not queued again on every tick" do
    g =
      graph([{"s", @manual, %{}}, {"w", "automation.wait", %{"minutes" => 1}}], [
        {"s", "out", "w"}
      ])

    {:ok, run} = Engine.start_run(workflow(g), %{})
    step = node_step(run.uuid, "w")
    Engine.execute(step.uuid)

    past = NaiveDateTime.utc_now() |> NaiveDateTime.add(-60) |> NaiveDateTime.truncate(:second)
    Engine.repo().update_all(from(s in Step, where: s.uuid == ^step.uuid), set: [wake_at: past])

    jobs = fn ->
      Engine.repo().aggregate(
        from(j in Oban.Job, where: fragment("?->>'step'", j.args) == ^step.uuid),
        :count
      )
    end

    before = jobs.()
    Engine.tick()
    Engine.tick()
    assert jobs.() == before
  end

  describe "settings out of range" do
    test "a very large deadline or keep time does not break starting or pruning" do
      g = graph([{"s", @manual, %{}}], [])
      wf = workflow(g)
      huge = 99_999_999_999_999

      {:ok, wf} =
        Workflows.update_settings(wf, %{
          "deadline_minutes" => huge,
          "delete_old_runs" => true,
          "keep_days" => huge
        })

      assert {:ok, _} = Engine.start_run(wf, %{})
      assert Workflows.prune_runs() == 0
    end

    test "a budget that is no number is no budget" do
      g = graph([{"s", @manual, %{}}, {"p", "test.costly", %{}}], [{"s", "out", "p"}])
      {:ok, wf} = Workflows.update_settings(workflow(g), %{"budget" => "NaN"})
      {:ok, run} = Engine.start_run(wf, %{})
      drain()
      assert Workflows.get_run(run.uuid).status == "succeeded"
    end
  end

  test "Set fields removes a nested field, as it can set one" do
    item = %{"a" => %{"b" => 1, "c" => 2}, "x.y" => 3, "l" => [1]}
    s = %{"remove" => ["a.b", "x.y", "l.0", "none.at.all"]}
    assert Builtin.run_set(item, s, %{}) == {:ok, %{"a" => %{"c" => 2}, "l" => [1]}}
  end

  test "someone who may only look does not see credentials in a node's settings", %{conn: conn} do
    g =
      graph(
        [
          {"s", @manual, %{}},
          {"h", "automation.http",
           %{
             "url" => "https://user:hunter2@example.com/a?api_key=k3y&page=2",
             "headers" => [%{"key" => "Authorization", "value" => "Bearer t0ken"}]
           }}
        ],
        [{"s", "out", "h"}]
      )

    wf = workflow(g)
    path = Routes.path("/admin/automation/workflows/#{wf.uuid}")

    {:ok, view, html} = live(as_viewer(conn), path)
    html = html <> render_hook(view, "flow:open", %{"id" => "h"})
    for secret <- ["hunter2", "t0ken", "k3y"], do: refute(html =~ secret)
    assert html =~ "example.com"

    {:ok, view, _} = live(conn, path)
    assert render_hook(view, "flow:open", %{"id" => "h"}) =~ "t0ken"
  end

  test "two trigger items whose long keys start alike each start a run" do
    on_exit(fn -> Application.delete_env(:phoenix_kit_automation, :raw_items) end)
    start = String.duplicate("u", 300)

    Application.put_env(:phoenix_kit_automation, :raw_items, [
      %{key: start <> "/1", data: %{}},
      %{key: start <> "/2", data: %{}}
    ])

    wf = workflow(graph([{"f", "test.raw_feed", %{}}], []))
    assert Triggers.poll(wf.uuid) == 2
  end
end
