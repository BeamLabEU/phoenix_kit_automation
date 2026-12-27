defmodule PhoenixKitAutomation.PR3ReviewTest do
  @moduledoc "What the review of PR #3 fixed."
  use PhoenixKitAutomation.LiveCase, async: false

  import Ecto.Query

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Engine, Graph, Node, Workflows}
  alias PhoenixKitAutomation.Nodes.Builtin
  alias PhoenixKitAutomation.Schemas.Step

  @manual "automation.manual"

  describe "a step that ended after its run failed, without an answer" do
    setup do
      on_exit(fn -> Application.delete_env(:phoenix_kit_automation, :late_fun) end)
    end

    defp node_step(run_uuid, node),
      do:
        Engine.repo().one(from(s in Step, where: s.run_uuid == ^run_uuid and s.node_id == ^node))

    # s → a → c, and s → b, which fails the run while a runs. The first
    # time a runs it answers `first`; after that, a plain item.
    defp late_run(first) do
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

      Application.put_env(:phoenix_kit_automation, :late_fun, fn ctx ->
        b = node_step(ctx.run_uuid, "b")

        if b.status == "ready" do
          Engine.execute(b.uuid)
          {:answer, first}
        end
      end)

      {:ok, run} = Engine.start_run(workflow(g), %{"n" => 1})
      drain()
      assert Workflows.get_run(run.uuid).status == "failed"
      run
    end

    for {name, answer} <- [
          {"an error", {:error, :timeout}},
          {"a wait for a person", {:wait, :decision}}
        ] do
      test "(#{name}) runs again when the run is carried on" do
        run = late_run(unquote(Macro.escape(answer)))
        assert node_step(run.uuid, "a").status == "cancelled"

        {:ok, _} = Engine.skip_step(node_step(run.uuid, "b").uuid)
        drain()

        assert node_step(run.uuid, "a").status == "succeeded"
        assert %Step{status: "succeeded"} = node_step(run.uuid, "c")
        assert Workflows.get_run(run.uuid).status == "succeeded"
      end
    end

    test "(its worker was lost) runs again when the run is carried on" do
      run = late_run({:error, :timeout})
      long_ago = NaiveDateTime.add(NaiveDateTime.utc_now(), -3600)

      node_step(run.uuid, "a")
      |> Ecto.Changeset.change(
        status: "running",
        finished_at: nil,
        lease_until: NaiveDateTime.truncate(long_ago, :second)
      )
      |> Engine.repo().update!()

      Engine.tick()
      assert node_step(run.uuid, "a").status == "cancelled"

      {:ok, _} = Engine.skip_step(node_step(run.uuid, "b").uuid)
      drain()
      assert %Step{status: "succeeded"} = node_step(run.uuid, "c")
    end
  end

  describe "the HTTP node's compressed answer" do
    setup do
      Application.put_env(:phoenix_kit_automation, :allow_internal_urls, true)

      on_exit(fn ->
        Application.delete_env(:phoenix_kit_automation, :allow_internal_urls)
        Application.delete_env(:phoenix_kit_automation, :req_options)
      end)
    end

    defp fetch(body, encoding) do
      adapter = fn req ->
        resp =
          Req.Response.new(
            status: 200,
            headers: [{"content-type", "text/plain"}, {"content-encoding", encoding}]
          )

        {_, {req, resp}} = req.into.({:data, body}, {req, resp})
        {req, resp}
      end

      Application.put_env(:phoenix_kit_automation, :req_options, adapter: adapter)
      Builtin.run_http(%{}, %{"url" => "http://localhost/x", "method" => "get"}, %{})
    end

    test "deflate is read with the zlib header the standard asks for, and without it" do
      assert {:ok, %{"body" => "hello"}} = fetch(:zlib.compress("hello"), "deflate")
      assert {:ok, %{"body" => "hello"}} = fetch(:zlib.zip("hello"), "deflate")
    end

    test "one that cannot be inflated is an error, not an empty answer" do
      assert {:error, {:fatal, {:http_error, message}}} = fetch("not gzip at all", "gzip")
      assert message =~ "gzip"
    end
  end

  describe "a required setting" do
    defp required_problems(settings) do
      {:ok, spec} =
        Node.from_map(%{
          key: "test.asks",
          name: "Asks",
          run: {__MODULE__, :none},
          settings: [
            %{key: "mode", label: "Mode", default: "a"},
            %{key: "a", label: "For a", default: "x", required: true, show_if: {"mode", "a"}},
            %{key: "b", label: "For b", required: true, show_if: {"mode", "b"}}
          ]
        })

      reg = Map.put(PhoenixKitAutomation.Registry.all(), "test.asks", spec)
      g = graph([{"s", @manual, %{}}, {"n", "test.asks", settings}], [{"s", "out", "n"}])

      case Graph.validate(g, strict: true, registry: reg) do
        {:ok, _} -> []
        {:error, problems} -> for {"n", text} <- problems, do: text
      end
    end

    test "is asked for only while it is shown, by the settings the run would use" do
      assert required_problems(%{}) == []
      assert [text] = required_problems(%{"a" => ""})
      assert text =~ "For a is required"
      assert [text] = required_problems(%{"mode" => "b"})
      assert text =~ "For b is required"
    end
  end

  describe "deleting a workflow that has runs" do
    test "the refusal says how its runs can go", %{conn: conn} do
      wf = workflow(graph([{"s", @manual, %{}}], []))
      {:ok, _} = Engine.start_run(wf, %{})
      {:ok, wf} = Workflows.archive(wf)

      {:ok, view, _} = live(conn, Routes.path("/admin/automation"))

      assert render_click(view, "delete", %{"uuid" => wf.uuid}) =~
               "Delete finished runs automatically"
    end
  end

  test "Save record keeps a key of combined characters within its column" do
    # One character on screen, two code points: 300 of them are 600.
    key = String.duplicate("e\u0301", 300)
    ctx = %{workflow_uuid: nil, run_uuid: nil}

    assert {:ok, %{"key" => stored}} =
             Builtin.run_save_record(
               %{},
               %{"collection" => "c", "key" => key, "data" => %{}},
               ctx
             )

    assert length(String.codepoints(stored)) == 300
  end
end
