defmodule PhoenixKitAutomation.GuideFixesTest do
  @moduledoc """
  What the guide writers found unclear on the pages: advanced node settings
  folded away, templates naming the modules they need, refused workflow
  settings said, trigger names in Runs, paging in Records, a For each that
  says what it left out, and confirmations before Archive and Cancel.
  """
  use PhoenixKitAutomation.LiveCase, async: false

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Engine, Templates, Workflows}
  alias PhoenixKitAutomation.Schemas.Record
  alias PhoenixKitAutomation.Test.Repo

  @manual "automation.manual"

  defp path(rest), do: Routes.path("/admin/automation" <> rest)

  defp tuned(settings) do
    {:ok, wf} = Workflows.create(%{name: "Tuned"})

    {:ok, wf} =
      Workflows.save_graph(
        wf,
        graph(
          [{"start", @manual, %{}}, {"t", "test.tuned", settings}],
          [{"start", "out", "t"}]
        )
      )

    wf
  end

  describe "advanced node settings" do
    test "sit in a folded Advanced group, closed while none is set", %{conn: conn} do
      wf = tuned(%{})
      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
      render_hook(view, "flow:select", %{"nodes" => ["t"], "edges" => []})

      assert has_element?(view, "#node-advanced-t:not([open]) input[name='s[temperature]']")
      refute has_element?(view, "#node-advanced-t input[name='s[field]']")
      assert has_element?(view, "#node-form-t input[name='s[field]']")
    end

    test "open from the start when one is set", %{conn: conn} do
      wf = tuned(%{"temperature" => 0.7})
      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
      render_hook(view, "flow:select", %{"nodes" => ["t"], "edges" => []})

      assert has_element?(view, "#node-advanced-t[open] input[name='s[temperature]']")
    end
  end

  describe "templates" do
    test "name the modules they need in words, not node keys", %{conn: conn} do
      t = Enum.find(Templates.list(), &(&1.key == "instagram_judging"))
      refute t.available
      assert "Instagram" in t.missing_modules

      {:ok, view, _} = live(conn, path(""))
      html = view |> element("button", "New workflow") |> render_click()
      assert html =~ "(needs the Instagram"
      assert html =~ "modules)" or html =~ "module)"
      refute html =~ "instagram.new_media"
    end
  end

  describe "workflow settings" do
    test "a budget that is not an amount is refused, and the stored one stays", %{conn: conn} do
      wf = tuned(%{})
      {:ok, wf} = Workflows.update_settings(wf, %{"budget" => "5"})
      {:ok, view, _} = live(conn, path("/workflows/" <> wf.uuid))
      render_click(view, "panel", %{"panel" => "workflow"})

      html =
        view
        |> form("#workflow-meta", %{
          "name" => "Tuned",
          "budget" => "abc",
          "max_concurrency" => "500"
        })
        |> render_change()

      assert html =~ "isn&#39;t an amount above 0"
      assert html =~ "At most #{Engine.max_runs()}: saved as #{Engine.max_runs()}."

      settings = Workflows.get(wf.uuid).settings
      assert settings["budget"] == "5"
      assert settings["max_concurrency"] == Engine.max_runs()

      html = view |> form("#workflow-meta", %{"budget" => "0"}) |> render_change()
      assert html =~ "isn&#39;t an amount above 0"
      assert Workflows.get(wf.uuid).settings["budget"] == "5"

      # Emptied on purpose: no limit, and no word.
      html = view |> form("#workflow-meta", %{"budget" => ""}) |> render_change()
      refute html =~ "meta-error-budget"
      assert Workflows.get(wf.uuid).settings["budget"] == nil
    end
  end

  test "the Runs list names the trigger, not its id", %{conn: conn} do
    g =
      graph([{"start", @manual, %{}}, {"d", "test.double", %{}}], [{"start", "out", "d"}])
      |> update_in(["nodes"], fn [t | rest] -> [Map.put(t, "name", "By hand") | rest] end)

    wf = workflow(g)
    {:ok, _} = Engine.start_run(wf, %{"n" => 1}, title: "one")

    {:ok, view, _} = live(conn, path("/runs"))
    assert has_element?(view, "td span.text-xs", "By hand")
    refute has_element?(view, "td span.text-xs", "start")
  end

  test "Records says when there are more and loads older ones", %{conn: conn} do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    rows =
      for i <- 1..201,
          do: %{
            uuid: UUIDv7.generate(),
            collection: "many",
            key: "k#{i}",
            data: %{"i" => i},
            inserted_at: now,
            updated_at: NaiveDateTime.add(now, i)
          }

    Repo.insert_all(Record, rows)

    {:ok, view, _} = live(conn, path("/records?c=many"))
    assert has_element?(view, "#records-shown", "Showing the newest 200 of 201 records.")

    view |> element("#records-load-older") |> render_click()
    refute has_element?(view, "#records-load-older")
    assert render(view) =~ "k1<"
  end

  test "For each says how many elements it left out past At most" do
    wf =
      workflow(
        graph(
          [
            {"start", @manual, %{}},
            {"each", "automation.for_each", %{"list" => "{{ nums }}", "limit" => 2}},
            {"dbl", "test.double", %{"field" => "element"}},
            {"col", "automation.collect", %{"field" => "out", "pick" => "dbl"}}
          ],
          [{"start", "out", "each"}, {"each", "item", "dbl"}, {"dbl", "out", "col"}]
        )
      )

    {:ok, run} = Engine.start_run(wf, %{"nums" => [1, 2, 3, 4, 5]})
    drain()

    each = run |> Workflows.steps() |> Enum.find(&(&1.node_id == "each"))
    assert each.output == %{"count" => 2, "dropped" => 3}
  end

  describe "confirmations" do
    test "Archive on an active workflow's card asks first", %{conn: conn} do
      wf = workflow(graph([{"start", @manual, %{}}], []))
      {:ok, view, _} = live(conn, path(""))

      assert has_element?(
               view,
               ~s|#wf-archive-#{wf.uuid}[data-confirm*="It is on: it stops starting runs"]|
             )
    end

    test "Live threads' cancel is named and asks first", %{conn: conn} do
      wf =
        workflow(
          graph([{"start", @manual, %{}}, {"d", "test.double", %{}}], [{"start", "out", "d"}]),
          %{"max_concurrency" => 1}
        )

      {:ok, _} = Engine.start_run(wf, %{"n" => 1}, title: "going")
      {:ok, _} = Engine.start_run(wf, %{"n" => 2}, title: "next")

      {:ok, view, _} = live(conn, path("/live"))
      assert has_element?(view, ~s|button[aria-label="Cancel this run"][data-confirm]|, "Cancel")
      # One slot: the second run waits, and Pause running says it leaves it.
      assert has_element?(view, "#threads-queued-note", "leaves queued runs alone")
    end

    test "deleting an archived workflow with runs says how long its runs take to go", %{
      conn: conn
    } do
      wf = workflow(graph([{"start", @manual, %{}}], []))
      {:ok, _} = Engine.start_run(wf, %{}, title: "kept")
      {:ok, _} = Workflows.archive(Workflows.get(wf.uuid))

      {:ok, view, _} = live(conn, path(""))
      html = render_click(view, "delete", %{"uuid" => wf.uuid})
      assert html =~ "at least 1"
      assert html =~ "newer ones once they reach that age"
    end
  end
end
