defmodule PhoenixKitAutomation.MistralReviewTest do
  @moduledoc "What the second review before the 0.1.0 release fixed."
  use PhoenixKitAutomation.LiveCase, async: false

  import Ecto.Query

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Condition, Engine, Graph, Registry, Workflows}
  alias PhoenixKitAutomation.Nodes.Builtin
  alias PhoenixKitAutomation.Schemas.Step
  alias PhoenixKitAutomation.Web.Fields

  @manual "automation.manual"

  defp node_step(run_uuid, node),
    do: Engine.repo().one(from(s in Step, where: s.run_uuid == ^run_uuid and s.node_id == ^node))

  describe "a run whose item key starts with \"failed:\"" do
    setup do
      g = graph([{"s", @manual, %{}}, {"b", "test.boom", %{}}], [{"s", "out", "b"}])
      {:ok, wf: workflow(g)}
    end

    test "is not taken for a freed key's mark: the retry does not crash", %{wf: wf} do
      {:ok, run} = Engine.start_run(wf, %{}, dedupe_key: "failed:x")
      drain()
      assert Workflows.get_run(run.uuid).status == "failed"

      assert {:ok, _} = Engine.retry_step(node_step(run.uuid, "b").uuid)
      assert Workflows.get_run(run.uuid).dedupe_key == "failed:x"
    end

    test "with a colon is not re-split into another item's key", %{wf: wf} do
      {:ok, run} = Engine.start_run(wf, %{}, dedupe_key: "failed:a:b")
      drain()

      assert {:ok, _} = Engine.retry_step(node_step(run.uuid, "b").uuid)
      assert Workflows.get_run(run.uuid).dedupe_key == "failed:a:b"
    end
  end

  test "a record collection longer than its column is fitted like the key" do
    start = String.duplicate("c", 100)
    ctx = %{workflow_uuid: nil, run_uuid: nil}

    {:ok, one} = Builtin.run_save_record(%{}, %{"collection" => start <> "a", "key" => "k"}, ctx)
    {:ok, two} = Builtin.run_save_record(%{}, %{"collection" => start <> "b", "key" => "k"}, ctx)

    assert one["record_uuid"] != two["record_uuid"]
    assert String.length(one["collection"]) == 100
    assert one["collection"] != two["collection"]
    assert length(Workflows.records(one["collection"])) == 1
  end

  describe "a rule row with no field" do
    test "is not a rule" do
      rules = [
        %{"path" => "", "op" => "eq", "value" => ""},
        %{"path" => "a", "op" => "eq", "value" => "1"}
      ]

      assert Condition.match?(rules, "all", %{"a" => 1})
      refute Condition.match?(rules, "all", %{"a" => 2})
      assert Condition.match?([%{"path" => "  ", "op" => "eq", "value" => ""}], "all", %{})
      refute Condition.match?(%{"not" => "a list"}, "all", %{})
    end

    test "is kept when a form is read, so it can still be filled in" do
      field = %{key: "rules", type: :conditions}

      params = %{
        "rules" => %{
          "0" => %{"path" => "", "op" => "gt", "value" => ""},
          "1" => %{"path" => "a", "op" => "eq", "value" => "1"}
        }
      }

      {settings, _errors} = Fields.parse(params, [field], %{})

      assert settings["rules"] == [
               %{"path" => "", "op" => "gt", "value" => ""},
               %{"path" => "a", "op" => "eq", "value" => "1"}
             ]
    end

    test "is flagged before switch-on" do
      g =
        graph(
          [
            {"s", @manual, %{}},
            {"i", "automation.if", %{"rules" => [%{"path" => "", "op" => "eq", "value" => ""}]}}
          ],
          [{"s", "out", "i"}]
        )

      assert {:error, problems} = Graph.validate(g, strict: true)
      assert Enum.any?(problems, fn {_id, msg} -> msg =~ "row 1 has no field" end)
      assert {:ok, _} = Graph.validate(g)
    end
  end

  test "a For each element's field name honors a person's override" do
    g =
      graph(
        [
          {"s", @manual, %{}},
          {"fe", "automation.for_each", %{"list" => "{{ items }}", "as" => "element"}},
          {"e", "test.echo", %{"text" => "{{ index }}"}},
          {"c", "automation.collect", %{}}
        ],
        [{"s", "out", "fe"}, {"fe", "item", "e"}, {"e", "out", "c"}]
      )

    {:ok, run} = Engine.start_run(workflow(g), %{"items" => [10, 20]})
    fe = node_step(run.uuid, "fe")
    assert fe.status == "ready"

    {:ok, _} = Engine.edit_step(fe.uuid, %{override: %{"as" => "x"}})
    drain()

    inputs =
      Engine.repo().all(from(s in Step, where: s.run_uuid == ^run.uuid and s.node_id == "e"))
      |> Enum.map(& &1.input)

    assert Enum.any?(inputs, &(&1["x"] == 10))
    assert Enum.any?(inputs, &(&1["x"] == 20))
    refute Enum.any?(inputs, &Map.has_key?(&1, "element"))
    assert Workflows.get_run(run.uuid).status == "succeeded"
  end

  test "a Collect's field fills its templates from the loop's item" do
    g =
      graph(
        [
          {"s", @manual, %{}},
          {"fe", "automation.for_each", %{"list" => "{{ items }}"}},
          {"e", "test.echo", %{"text" => "v"}},
          {"c", "automation.collect", %{"field" => "{{ name }}_list"}}
        ],
        [{"s", "out", "fe"}, {"fe", "item", "e"}, {"e", "out", "c"}]
      )

    {:ok, run} = Engine.start_run(workflow(g), %{"items" => [1, 2], "name" => "result"})
    drain()

    c = node_step(run.uuid, "c")
    assert c.status == "succeeded"
    assert %{"result_list" => [_ | _]} = c.input
    refute Map.has_key?(c.input, "{{ name }}_list")
  end

  test "a Wait far out is capped, and a non-number waits the default" do
    assert {:wait, dt} = Builtin.run_wait(%{}, %{"minutes" => 99_999_999_999_999}, %{})
    assert NaiveDateTime.diff(dt, NaiveDateTime.utc_now()) < 5_256_000 * 60 + 60

    assert {:wait, dt2} = Builtin.run_wait(%{}, %{"minutes" => "abc"}, %{})
    assert NaiveDateTime.diff(dt2, NaiveDateTime.utc_now()) <= 5 * 60 + 5
  end

  test "a run cannot use another workflow's version" do
    g = graph([{"s", @manual, %{}}], [])
    wf_a = workflow(g)
    wf_b = workflow(g)

    version_b = Workflows.get(wf_b.uuid).active_version_uuid
    assert {:error, :version_not_found} = Engine.start_run(wf_a, %{}, version: version_b)
  end

  test "a re-run cannot fork another workflow's version" do
    g_a = graph([{"s", @manual, %{}}], [])

    g_b =
      graph(
        [{"s", @manual, %{}}, {"x", "test.echo", %{"text" => "b"}}],
        [{"s", "out", "x"}]
      )

    wf_a = workflow(g_a)
    wf_b = workflow(g_b)
    {:ok, run} = Engine.start_run(wf_a, %{})
    drain()

    version_b = Workflows.get(wf_b.uuid).active_version_uuid

    assert {:error, :version_not_found} =
             Engine.rerun_from(Workflows.get_run(run.uuid), "x", version: version_b)
  end

  test "runs at once is capped" do
    g =
      graph(
        [{"s", @manual, %{}}, {"w", "automation.wait", %{"minutes" => 60}}],
        [{"s", "out", "w"}]
      )

    wf = workflow(g, %{"max_concurrency" => 5000})

    for _ <- 1..150, do: Engine.start_run(wf, %{})

    statuses =
      from(r in PhoenixKitAutomation.Schemas.Run, where: r.workflow_uuid == ^wf.uuid)
      |> Engine.repo().all()
      |> Enum.frequencies_by(& &1.status)

    assert statuses["running"] == 100
    assert statuses["queued"] == 50
  end

  test "a retried wait keeps no timer" do
    g =
      graph(
        [{"s", @manual, %{}}, {"w", "automation.wait", %{"minutes" => 30}}],
        [{"s", "out", "w"}]
      )

    {:ok, run} = Engine.start_run(workflow(g), %{})
    w = node_step(run.uuid, "w")

    Engine.execute(w.uuid)
    assert node_step(run.uuid, "w").status == "waiting"
    assert node_step(run.uuid, "w").wake_at != nil

    {:ok, _} = Engine.retry_step(w.uuid)
    retried = node_step(run.uuid, "w")
    assert retried.status == "ready"
    assert retried.wake_at == nil
  end

  describe "the HTTP node" do
    setup do
      Application.put_env(:phoenix_kit_automation, :allow_internal_urls, true)

      on_exit(fn ->
        Application.delete_env(:phoenix_kit_automation, :allow_internal_urls)
        Application.delete_env(:phoenix_kit_automation, :req_options)
      end)
    end

    test "a gzip answer cut at the byte budget still answers with what inflated" do
      body = :zlib.gzip(:crypto.strong_rand_bytes(2_000_000))

      adapter = fn req ->
        resp =
          Req.Response.new(
            status: 200,
            headers: [{"content-type", "application/octet-stream"}, {"content-encoding", "gzip"}]
          )

        {_, {req, resp}} = req.into.({:data, body}, {req, resp})
        {req, resp}
      end

      Application.put_env(:phoenix_kit_automation, :req_options, adapter: adapter)

      assert {:ok, %{"body" => text}} =
               Builtin.run_http(%{}, %{"url" => "http://localhost/x", "method" => "get"}, %{})

      assert byte_size(text) > 900_000
      assert byte_size(text) <= 1_000_000
    end

    test "a redirect from an explicit default port keeps credentials" do
      parent = self()

      adapter = fn req ->
        case req.url.path do
          "/x" ->
            {req, Req.Response.new(status: 302, headers: [{"location", "/y"}])}

          "/y" ->
            send(parent, {:second, Req.Request.get_header(req, "authorization")})

            {req,
             Req.Response.new(status: 200, headers: [{"content-type", "text/plain"}], body: "ok")}
        end
      end

      Application.put_env(:phoenix_kit_automation, :req_options, adapter: adapter)

      # The address as typed, with the scheme's default port written out:
      # the redirect target reads without it, and that is one origin.
      settings = %{
        "url" => "http://localhost:80/x",
        "method" => "get",
        "headers" => [%{"key" => "Authorization", "value" => "Bearer t0ken"}]
      }

      assert {:ok, %{"body" => "ok"}} = Builtin.run_http(%{}, settings, %{})
      assert_receive {:second, ["Bearer t0ken"]}
    end
  end

  test "junk events do not crash the editor or the run page", %{conn: conn} do
    g = graph([{"s", @manual, %{}}], [])
    wf = workflow(g)
    {:ok, view, _} = live(conn, Routes.path("/admin/automation/workflows/#{wf.uuid}"))

    render_hook(view, "flow:move", %{"moves" => %{}})
    render_hook(view, "flow:delete", %{"nodes" => %{}, "edges" => "x"})
    render_hook(view, "flow:select", %{"nodes" => %{}, "edges" => %{}})
    render_hook(view, "rule_add", %{"field" => %{}})
    render_hook(view, "rule_remove", %{"field" => "rules", "index" => %{}})
    render_hook(view, "node_settings", %{"node" => "s", "s" => "junk"})
    render_hook(view, "test_input", %{"input" => %{}})
    render_hook(view, "pick_sample", %{"i" => %{}})
    render_hook(view, "when_change", %{"w" => "junk"})
    render_hook(view, "palette_search", %{"q" => %{}})
    render_hook(view, "node_duplicate", %{"node" => "gone"})
    render_hook(view, "totally_made_up", %{"a" => 1})
    assert render(view) =~ wf.name

    {:ok, run} = Engine.start_run(wf, %{})
    {:ok, rview, _} = live(conn, Routes.path("/admin/automation/runs/#{run.uuid}"))

    render_hook(rview, "breakpoint", %{"node" => %{}})
    render_hook(rview, "select_step", %{"uuid" => %{}})
    render_hook(rview, "save_edit", %{"input" => %{}})
    render_hook(rview, "made_up", %{})
    assert render(rview) =~ "Run"
  end

  test "the run page masks credentials for a viewer but not for an editor", %{conn: conn} do
    g =
      graph(
        [
          {"s", @manual, %{}},
          {"h", "automation.http",
           %{
             "url" => "https://user:hunter2@example.com/a?api_key=k3y",
             "headers" => [%{"key" => "Authorization", "value" => "Bearer t0ken"}]
           }}
        ],
        [{"s", "out", "h"}]
      )

    wf = workflow(g)
    {:ok, run} = Engine.start_run(wf, %{})
    path = Routes.path("/admin/automation/runs/#{run.uuid}")

    {:ok, _view, html} = live(as_viewer(conn), path)
    for secret <- ["hunter2", "k3y"], do: refute(html =~ secret)
    assert html =~ "example.com"

    {:ok, _view2, html2} = live(conn, path)
    assert html2 =~ "hunter2"
    assert html2 =~ "k3y"
  end

  defmodule FakeDisabled do
    def automation_nodes, do: [%{key: "fake.node", name: "Fake", run: {__MODULE__, :run}}]
    def run(_input, _settings, _ctx), do: {:ok, 1}
    def enabled?, do: false
  end

  test "a node of a switched-off module stays known but is not offered" do
    key = {PhoenixKit, :registered_modules}
    previous = :persistent_term.get(key, [])
    :persistent_term.put(key, [FakeDisabled | previous])
    on_exit(fn -> :persistent_term.put(key, previous) end)
    Registry.reload()

    spec = Registry.get("fake.node")
    assert spec
    refute Registry.available?(spec)

    refute Enum.any?(Registry.palette(), fn {_cat, specs} ->
             Enum.any?(specs, &(&1.key == "fake.node"))
           end)

    assert Registry.available?(Registry.get("automation.if"))
  end
end
