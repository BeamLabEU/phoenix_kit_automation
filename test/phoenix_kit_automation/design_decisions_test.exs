defmodule PhoenixKitAutomation.DesignDecisionsTest do
  use PhoenixKitAutomation.LiveCase, async: false

  import Ecto.Query

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Engine, Workflows}
  alias PhoenixKitAutomation.Nodes.Builtin

  @manual "automation.manual"

  defp path(rest), do: Routes.path("/admin/automation" <> rest)

  defp line do
    graph([{"s", @manual, %{}}, {"d", "test.double", %{}}], [{"s", "out", "d"}])
  end

  describe "json_safe" do
    test "turns a port into text, so a run holding one can be stored" do
      port = Port.open({:spawn, "cat"}, [:binary])

      try do
        assert Engine.json_safe(%{"p" => port}) == %{"p" => "<port>"}
        assert is_binary(JSON.encode!(Engine.json_safe(%{"p" => port})))
      after
        Port.close(port)
      end
    end
  end

  describe "Run on the workflows page" do
    test "starts a run of the running version and opens it", %{conn: conn} do
      wf = workflow(line())
      {:ok, view, _} = live(conn, path(""))

      assert {:error, {:live_redirect, %{to: to}}} =
               view |> element("#wf-run-" <> wf.uuid) |> render_click()

      assert [run] = Workflows.runs(workflow: wf.uuid)
      assert to =~ run.uuid
      assert run.version_uuid == wf.active_version_uuid
    end

    test "on a workflow that is off, runs the version it ran, not the draft", %{conn: conn} do
      wf = workflow(line())
      {:ok, wf} = Workflows.deactivate(wf)
      {:ok, _} = Workflows.save_graph(wf, graph([{"s", @manual, %{}}], []))

      {:ok, view, _} = live(conn, path(""))
      view |> element("#wf-run-" <> wf.uuid) |> render_click()

      assert [run] = Workflows.runs(workflow: wf.uuid)
      assert run.version_uuid == wf.active_version_uuid
    end

    test "is not offered to someone who may only watch", %{conn: conn} do
      wf = workflow(line())
      {:ok, view, _} = live(as_viewer(conn), path(""))
      refute has_element?(view, "#wf-run-" <> wf.uuid)
    end
  end

  describe "switching a workflow back on from the list" do
    test "resumes the version it ran, leaving later draft edits a draft", %{conn: conn} do
      wf = workflow(line())
      v1 = wf.active_version_uuid
      {:ok, wf} = Workflows.deactivate(wf)

      edited =
        graph(
          [{"s", @manual, %{}}, {"d", "test.double", %{}}, {"e", "test.double", %{}}],
          [{"s", "out", "d"}, {"d", "out", "e"}]
        )

      {:ok, _} = Workflows.save_graph(wf, edited)
      versions = length(Workflows.versions(wf))

      {:ok, view, _} = live(conn, path(""))
      html = render_click(view, "activate", %{"uuid" => wf.uuid})

      assert html =~ "with the version it ran before"
      wf = Workflows.get(wf.uuid)
      assert wf.status == "active"
      assert wf.active_version_uuid == v1
      assert length(Workflows.versions(wf)) == versions
      assert length(wf.graph["nodes"]) == 3

      assert Engine.repo().exists?(
               from(e in PhoenixKitAutomation.Schemas.Event,
                 where:
                   e.workflow_uuid == ^wf.uuid and e.kind == "activated" and
                     fragment("?->>'how' = 'resume'", e.data)
               )
             )
    end

    test "reactivate/2 refuses a workflow never switched on" do
      {:ok, wf} = Workflows.create(%{name: "Never on"})
      assert {:error, :never_on} = Workflows.reactivate(wf)
    end
  end

  describe "a schedule switched back on" do
    defp put_state(wf, state) do
      wf |> Ecto.Changeset.change(trigger_state: state) |> Engine.repo().update!()
    end

    test "starts from now, not with the minutes that passed while it was off" do
      g =
        graph(
          [{"t", "automation.schedule", %{"cron" => "* * * * *"}}, {"d", "test.double", %{}}],
          [{"t", "out", "d"}]
        )

      wf = workflow(g)
      ten_ago = PhoenixKitAutomation.Cron.slot(DateTime.add(DateTime.utc_now(), -600))
      {:ok, wf} = Workflows.deactivate(wf)
      wf = put_state(wf, %{"t" => %{"cursor" => ten_ago}})

      {:ok, wf} = Workflows.reactivate(wf)
      refute Map.has_key?(wf.trigger_state["t"], "cursor")

      # Only the current minute: without the reset the ten passed while off
      # would start a run each.
      assert PhoenixKitAutomation.Triggers.poll(wf.uuid, :tick) == 1
    end

    test "a trigger on a schedule drops its batch position but keeps its item cursor" do
      g =
        graph(
          [
            {"f", "test.feed", %{"when" => "schedule", "when_cron" => "0 9 * * *"}},
            {"d", "test.double", %{}}
          ],
          [{"f", "out", "d"}]
        )

      wf = workflow(g)
      {:ok, wf} = Workflows.deactivate(wf)

      wf =
        put_state(wf, %{
          "f" => %{"cursor" => 4, "checked" => "2026-01-01T08:00", "draining" => true, "gen" => 3}
        })

      {:ok, wf} = Workflows.reactivate(wf)
      assert wf.trigger_state["f"]["cursor"] == 4
      assert wf.trigger_state["f"]["draining"] == false
      refute Map.has_key?(wf.trigger_state["f"], "checked")
    end

    test "publishing changes while on keeps the schedule's place" do
      g =
        graph(
          [{"t", "automation.schedule", %{"cron" => "* * * * *"}}, {"d", "test.double", %{}}],
          [{"t", "out", "d"}]
        )

      wf = workflow(g)
      wf = put_state(wf, %{"t" => %{"cursor" => "2026-01-01T08:00"}})
      {:ok, wf} = Workflows.activate(wf)
      assert wf.trigger_state["t"]["cursor"] == "2026-01-01T08:00"
    end
  end

  describe "the run page" do
    test "keeps only the selected node's step data, and shows it", %{conn: conn} do
      wf = workflow(line())
      {:ok, run} = Engine.start_run(wf, %{"n" => 21})
      drain()

      {:ok, view, _} = live(conn, path("/runs/" <> run.uuid))
      render_click(view, "select_node", %{"node" => "d"})

      assigns = :sys.get_state(view.pid).socket.assigns
      assert Enum.all?(assigns.steps, &(&1.output == nil and &1.input == %{}))
      assert [%{node_id: "d", output: %{} = output}] = assigns.node_steps
      assert output != %{}
      assert render(view) =~ "42"

      render_click(view, "select_node", %{"node" => "s"})
      assert [%{node_id: "s"}] = :sys.get_state(view.pid).socket.assigns.node_steps
    end
  end

  describe "the Runs page" do
    test "says the list is cut and loads older runs", %{conn: conn} do
      wf = workflow(line())
      now = NaiveDateTime.truncate(NaiveDateTime.utc_now(), :second)

      rows =
        for i <- 1..105 do
          %{
            uuid: UUIDv7.generate(),
            workflow_uuid: wf.uuid,
            version_uuid: wf.active_version_uuid,
            status: "succeeded",
            trigger: "s",
            title: "Run #{i}",
            input: %{},
            inserted_at: NaiveDateTime.add(now, -i, :second),
            updated_at: now
          }
        end

      Engine.repo().insert_all(PhoenixKitAutomation.Schemas.Run, rows)

      {:ok, view, html} = live(conn, path("/runs"))
      assert html =~ "Showing the newest 100 runs"
      refute html =~ ~r/>\s*Run 101\s*</

      html = view |> element("#runs-load-older") |> render_click()
      assert html =~ ~r/>\s*Run 105\s*</
      refute has_element?(view, "#runs-load-older")
    end
  end

  describe "runs waiting for a person" do
    defp asking_workflow(settings) do
      g = graph([{"s", @manual, %{}}, {"a", "automation.approval", %{}}], [{"s", "out", "a"}])
      workflow(g, settings)
    end

    test "the card counts them apart from running and queued", %{conn: conn} do
      wf = asking_workflow(%{"max_concurrency" => 1})
      {:ok, _} = Engine.start_run(wf, %{})
      {:ok, _} = Engine.start_run(wf, %{})
      drain()

      assert Workflows.live_breakdown() == %{wf.uuid => %{working: 0, waiting: 2, queued: 0}}

      {:ok, view, _} = live(conn, path(""))
      assert has_element?(view, "#wf-live-" <> wf.uuid, "2 waiting for a person")
      refute has_element?(view, "#wf-held-up-" <> wf.uuid)
    end

    test "the card says when the opt-in limit holds the queue", %{conn: conn} do
      wf = asking_workflow(%{"max_concurrency" => 1, "max_waiting" => 1})
      {:ok, _} = Engine.start_run(wf, %{})
      {:ok, _} = Engine.start_run(wf, %{})
      drain()

      assert Workflows.live_breakdown() == %{wf.uuid => %{working: 0, waiting: 1, queued: 1}}

      {:ok, view, _} = live(conn, path(""))
      assert has_element?(view, "#wf-live-" <> wf.uuid, "1 waiting for a person · 1 queued")
      assert has_element?(view, "#wf-held-up-" <> wf.uuid, "the limit is 1")

      {:ok, view, _} = live(conn, path("/live"))
      assert render(view) =~ "Held: 1 waiting for a person, the limit is 1"
    end

    test "the run list counts them and filters to them", %{conn: conn} do
      wf = asking_workflow(%{"max_concurrency" => 1})
      {:ok, asking} = Engine.start_run(wf, %{}, title: "Asks a person")
      drain()
      other = workflow(line())
      {:ok, _} = Engine.start_run(other, %{}, title: "Works")

      {:ok, view, _} = live(conn, Routes.path("/admin/automation/runs"))

      assert has_element?(
               view,
               "#runs-live-counts",
               "1 running · 1 waiting for a person · 0 queued"
             )

      {:ok, view, _} = live(conn, Routes.path("/admin/automation/runs?status=waiting"))
      assert render(view) =~ "Asks a person"
      refute render(view) =~ "Works"
      assert [%{uuid: uuid}] = Workflows.runs(waiting_for_person: true)
      assert uuid == asking.uuid
    end
  end

  describe "the HTTP node's answer" do
    setup do
      Application.put_env(:phoenix_kit_automation, :allow_internal_urls, true)

      on_exit(fn ->
        Application.delete_env(:phoenix_kit_automation, :allow_internal_urls)
        Application.delete_env(:phoenix_kit_automation, :req_options)
        Application.delete_env(:phoenix_kit_automation, :test_answer)
      end)
    end

    # The adapter (`Answer` below) answers with `chunks` (a stream) and
    # `headers`, telling the test each chunk it hands out.
    defp answer(chunks, headers) do
      Application.put_env(:phoenix_kit_automation, :test_answer, {chunks, headers, self()})
      Application.put_env(:phoenix_kit_automation, :req_options, adapter: __MODULE__.Answer)
    end

    defp get(url \\ "http://localhost/x"),
      do: Builtin.run_http(%{}, %{"url" => url, "method" => "get"}, %{})

    defp chunks_taken(n \\ 0) do
      receive do
        :chunk -> chunks_taken(n + 1)
      after
        0 -> n
      end
    end

    test "is read no further than the megabyte it keeps" do
      answer(Stream.repeatedly(fn -> :binary.copy("a", 100_000) end) |> Stream.take(200), [
        {"content-type", "text/plain"}
      ])

      assert {:ok, %{"status" => 200, "body" => body}} = get()
      assert byte_size(body) == 1_000_000
      assert chunks_taken() <= 11
    end

    test "JSON that came whole is decoded" do
      answer([~s({"a": [1, 2]})], [{"content-type", "application/json; charset=utf-8"}])
      assert {:ok, %{"body" => %{"a" => [1, 2]}}} = get()
    end

    test "a gzip answer is inflated, and no further than the budget" do
      json = :zlib.gzip(~s({"ok": true}))
      answer([json], [{"content-type", "application/json"}, {"content-encoding", "gzip"}])
      assert {:ok, %{"body" => %{"ok" => true}}} = get()

      bomb = :zlib.gzip(:binary.copy("a", 50_000_000))
      answer([bomb], [{"content-type", "text/plain"}, {"content-encoding", "gzip"}])
      assert {:ok, %{"body" => body}} = get()
      assert byte_size(body) == 1_000_000
    end
  end

  describe "a step that finished after its run failed" do
    setup do
      on_exit(fn -> Application.delete_env(:phoenix_kit_automation, :late_fun) end)
    end

    # s → a (finishes late) → c, and s → b (fails the run while a runs).
    defp late_run do
      g =
        graph(
          [
            {"s", @manual, %{}},
            {"a", "test.late", %{}},
            {"c", "test.double", %{"field" => "n"}},
            {"b", "test.boom", %{}}
          ],
          [{"s", "out", "a"}, {"a", "out", "c"}, {"s", "out", "b"}]
        )

      me = self()

      Application.put_env(:phoenix_kit_automation, :late_fun, fn ctx ->
        send(me, :late_ran)

        b =
          Engine.repo().one(
            from(s in PhoenixKitAutomation.Schemas.Step,
              where: s.run_uuid == ^ctx.run_uuid and s.node_id == "b"
            )
          )

        if b && b.status == "ready", do: Engine.execute(b.uuid)
      end)

      wf = workflow(g)
      {:ok, run} = Engine.start_run(wf, %{"n" => 2})
      drain()
      {Workflows.get_run(run.uuid), steps_of(run)}
    end

    defp steps_of(run), do: Map.new(Workflows.steps(run), &{&1.node_id, &1})

    test "is not run again on Retry: its answer goes on along its output" do
      {run, steps} = late_run()
      assert run.status == "failed"
      assert_received :late_ran
      assert steps["a"].status == "cancelled" and steps["a"].finished_at
      assert steps["a"].ports == ["out"]
      refute Map.has_key?(steps, "c")
      assert Decimal.equal?(run.cost, Decimal.new("0.5"))

      {:ok, _} = Engine.retry_step(steps["b"].uuid)
      drain()

      refute_received :late_ran
      steps = steps_of(run)
      assert steps["a"].status == "succeeded"
      assert steps["c"].status == "succeeded"

      assert Enum.any?(Workflows.events(run), &(&1.kind == "late_result_carried"))
    end

    test "is not run again on Skip either" do
      {run, steps} = late_run()
      assert_received :late_ran

      {:ok, _} = Engine.skip_step(steps["b"].uuid)
      drain()

      refute_received :late_ran
      steps = steps_of(run)
      assert steps["c"].status == "succeeded"
      assert Workflows.get_run(run.uuid).status == "succeeded"
    end
  end

  defp payload_reads(n \\ 0) do
    receive do
      :payload_read -> payload_reads(n + 1)
    after
      0 -> n
    end
  end

  describe "Collect" do
    test "reads the elements' items once, when the last one arrives" do
      me = self()
      id = "payload-reads-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        id,
        [:phoenix_kit_automation, :test, :repo, :query],
        fn _, _, meta, _ ->
          q = meta[:query] || ""

          # Reads only (each arrival's insert carries its payload too).
          if String.starts_with?(String.trim_leading(q), "SELECT") and
               String.contains?(q, "phoenix_kit_automation_arrivals") and
               String.contains?(q, "payload") and "col" in (meta[:params] || []),
             do: send(me, :payload_read)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      wf =
        workflow(
          graph(
            [
              {"start", @manual, %{}},
              {"each", "automation.for_each", %{"list" => "{{ nums }}", "as" => "element"}},
              {"dbl", "test.double", %{"field" => "element"}},
              {"col", "automation.collect", %{"field" => "doubled", "pick" => "dbl"}}
            ],
            [{"start", "out", "each"}, {"each", "item", "dbl"}, {"dbl", "out", "col"}]
          )
        )

      {:ok, run} = Engine.start_run(wf, %{"nums" => Enum.to_list(1..8)})
      drain()

      assert Workflows.get_run(run.uuid).status == "succeeded"
      col = Enum.find(Workflows.steps(run), &(&1.node_id == "col"))
      assert col.output["doubled"] == Enum.map(1..8, &(&1 * 2))

      assert payload_reads() == 1
    end
  end

  describe "versions" do
    test "a test run of an unchanged draft reuses the newest version" do
      {:ok, wf} = Workflows.create(%{name: "Drafty"})
      {:ok, wf} = Workflows.save_graph(wf, line())

      {:ok, r1} = Workflows.run_now(wf, %{"n" => 1}, draft: true)
      {:ok, r2} = Workflows.run_now(wf, %{"n" => 2}, draft: true)
      assert r1.version_uuid == r2.version_uuid
      assert length(Workflows.versions(wf)) == 1

      {:ok, wf} = Workflows.save_graph(wf, graph([{"s", @manual, %{}}], []))
      {:ok, r3} = Workflows.run_now(wf, %{}, draft: true)
      refute r3.version_uuid == r1.version_uuid
      assert length(Workflows.versions(wf)) == 2
    end

    test "the Settings panel always lists the running version, without graphs", %{conn: conn} do
      wf = workflow(line())
      running = wf.active_version_uuid

      for i <- 1..16, do: {:ok, _} = Engine.freeze(wf, nil, "note #{i}")

      list = Workflows.version_list(wf)
      assert length(list) == 16
      assert Enum.any?(list, &(&1.uuid == running))
      assert Enum.all?(list, &is_nil(&1.graph))

      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
      html = render_click(view, "panel", %{"panel" => "workflow"})
      assert html =~ "running"
      assert html =~ "note 16"
    end
  end
end

defmodule PhoenixKitAutomation.DesignDecisionsTest.Answer do
  @moduledoc false

  def run(req) do
    {chunks, headers, pid} = Application.fetch_env!(:phoenix_kit_automation, :test_answer)

    resp =
      Enum.reduce(headers, Req.Response.new(status: 200), fn {k, v}, r ->
        Req.Response.put_header(r, k, v)
      end)

    chunks = Stream.map(chunks, fn c -> send(pid, :chunk) && c end)

    case req.into do
      fun when is_function(fun, 2) -> Enum.reduce_while(chunks, {req, resp}, &feed(fun, &1, &2))
      _ -> {req, %{resp | body: Enum.join(chunks)}}
    end
  end

  defp feed(fun, chunk, acc) do
    case fun.({:data, chunk}, acc) do
      {:cont, acc} -> {:cont, acc}
      {:halt, acc} -> {:halt, acc}
    end
  end
end
