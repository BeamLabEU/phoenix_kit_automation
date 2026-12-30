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
      # A setting added later whose new default differs from what nodes
      # saved before it meant: `absent` is the old meaning.
      %{
        key: "test.keeper",
        name: "Keeper",
        run: {__MODULE__, :keeper},
        settings: [
          %{key: "label", type: :string},
          %{
            key: "keep",
            type: :select,
            default: "files",
            absent: "inline",
            options: [{"Files", "files"}, {"Inline", "inline"}]
          }
        ]
      },
      # A setting marked advanced: the panel folds it into "Advanced".
      %{
        key: "test.tuned",
        name: "Tuned",
        run: {__MODULE__, :double},
        settings: [
          %{key: "field", default: "n"},
          %{key: "temperature", label: "Temperature", type: :number, advanced: true},
          %{key: "strict", label: "Strict", type: :boolean, advanced: true}
        ]
      },
      %{key: "test.flaky", name: "Flaky", run: {__MODULE__, :flaky}, max_attempts: 3},
      %{key: "test.boom", name: "Boom", run: {__MODULE__, :boom}},
      %{key: "test.refusing", name: "Refusing", run: {__MODULE__, :refuse}},
      %{key: "test.answering", name: "Answering", run: {__MODULE__, :answer}},
      %{key: "test.leaking", name: "Leaking", run: {__MODULE__, :leak}},
      %{key: "test.addressed", name: "Addressed", run: {__MODULE__, :raise_address}},
      %{key: "test.clause", name: "Clause", run: {__MODULE__, :no_clause}},
      %{key: "test.exiting", name: "Exiting", run: {__MODULE__, :exit_boom}},
      %{key: "test.exiting_raise", name: "Exiting raise", run: {__MODULE__, :exit_raise}},
      %{key: "test.throwing", name: "Throwing", run: {__MODULE__, :throw_map}},
      %{
        key: "test.leaking_feed",
        name: "Leaking feed",
        kind: :trigger,
        poll: {__MODULE__, :poll_leaking}
      },
      %{key: "test.linked", name: "Linked", run: {__MODULE__, :linked}},
      %{
        key: "test.linked_retry",
        name: "Linked retry",
        run: {__MODULE__, :linked},
        max_attempts: 3
      },
      %{
        key: "test.linked_trapping",
        name: "Linked trapping",
        run: {__MODULE__, :linked_trapping}
      },
      %{key: "test.linked_raise", name: "Linked raise", run: {__MODULE__, :linked_raise}},
      %{key: "test.napping", name: "Napping", run: {__MODULE__, :napping}},
      %{key: "test.sleeping", name: "Sleeping", run: {__MODULE__, :sleeping}},
      %{key: "test.sleeping_briefly", name: "Dozing", run: {__MODULE__, :sleeping}, timeout: 200},
      %{key: "test.gated", name: "Gated", run: {__MODULE__, :gated}},
      %{
        key: "test.linked_feed",
        name: "Linked feed",
        kind: :trigger,
        poll: {__MODULE__, :poll_linked}
      },
      %{key: "test.costly", name: "Costly", run: {__MODULE__, :costly}},
      %{key: "test.costly_fail", name: "Costly fail", run: {__MODULE__, :costly_fail}},
      %{
        key: "test.odd_error_meta",
        name: "Odd error meta",
        run: {__MODULE__, :odd_error_meta},
        max_attempts: 3
      },
      %{
        key: "test.costly_flaky",
        name: "Costly flaky",
        run: {__MODULE__, :costly_flaky},
        max_attempts: 2
      },
      %{key: "test.priced", name: "Priced", run: {__MODULE__, :priced}},
      %{
        key: "test.billed_retry",
        name: "Billed retry",
        run: {__MODULE__, :billed_retry},
        max_attempts: 3
      },
      %{
        key: "test.echo",
        name: "Echo",
        run: {__MODULE__, :echo},
        settings: [%{key: "text", type: :template}]
      },
      %{key: "test.slow", name: "Slow", run: {__MODULE__, :slow}, timeout: 100},
      %{key: "test.late", name: "Late", run: {__MODULE__, :late}},
      %{
        key: "test.feed",
        name: "Feed",
        kind: :trigger,
        poll: {__MODULE__, :poll_feed},
        settings: [%{key: "batch", type: :integer, default: 2}]
      },
      %{key: "test.bad_feed", name: "Bad feed", kind: :trigger, poll: {__MODULE__, :poll_bad}},
      %{key: "test.ctx_budget", name: "Budget", run: {__MODULE__, :ctx_budget}},
      %{
        key: "test.raising_feed",
        name: "Raising feed",
        kind: :trigger,
        poll: {__MODULE__, :poll_raising}
      },
      %{key: "test.raw_feed", name: "Raw feed", kind: :trigger, poll: {__MODULE__, :poll_raw}},
      %{
        key: "test.refusing_feed",
        name: "Refusing feed",
        kind: :trigger,
        poll: {__MODULE__, :poll_refusing}
      },
      %{
        key: "test.breaking_feed",
        name: "Breaking feed",
        kind: :trigger,
        poll: {__MODULE__, :poll_breaking},
        settings: [%{key: "batch", type: :integer, default: 2}]
      }
    ]
  end

  # A polling trigger over the list in the app env `:test_feed`: items after
  # the cursor (an index), `batch` at a time.
  def poll_feed(settings, cursor, _ctx) do
    feed = Application.get_env(:phoenix_kit_automation, :test_feed, [])
    from = cursor || 0
    items = feed |> Enum.drop(from) |> Enum.take(settings["batch"] || 2)

    {:ok, Enum.map(items, &%{key: "feed:#{&1}", title: "Item #{&1}", data: %{"n" => &1}}),
     from + length(items)}
  end

  # Puts the `keep` setting it ran with into the item.
  def keeper(_input, settings, _ctx), do: {:ok, %{"keep" => settings["keep"]}}

  # An item whose key is no text.
  def poll_bad(_settings, cursor, _ctx), do: {:ok, [%{key: %{}, data: %{}}], cursor}

  # A feed whose poll raises.
  def poll_raising(_settings, _cursor, _ctx), do: raise("a feed that breaks")

  # A node that fails with the reason in the app env `:refusal`.
  def refuse(_input, _s, _ctx),
    do: {:error, Application.fetch_env!(:phoenix_kit_automation, :refusal)}

  # A node that returns the app env `:answer`, whatever it is.
  def answer(_input, _s, _ctx), do: Application.fetch_env!(:phoenix_kit_automation, :answer)

  # Stands for a node's settings, a credential among them.
  defp held, do: %{"api_key" => "sk-leak-77f"}

  # A KeyError prints the whole map it looked in.
  def leak(_input, _s, _ctx), do: {:ok, Map.fetch!(held(), "missing")}

  def raise_address(_input, _s, _ctx),
    do: raise("call https://user:sk-leak-77f@example.test/a?api_key=sk-leak-77f failed")

  # A FunctionClauseError keeps the arguments in its stack.
  def no_clause(_input, _s, _ctx), do: {:ok, String.upcase(held())}

  def exit_boom(_input, _s, _ctx), do: exit({:boom, held()})

  def exit_raise(_input, _s, _ctx),
    do: exit({%KeyError{key: "missing", term: held()}, []})

  def throw_map(_input, _s, _ctx), do: throw(held())

  def poll_leaking(_settings, _cursor, _ctx), do: {:ok, [Map.fetch!(held(), "missing")], 1}

  # Tells the test (app env `:probe`) which process it runs in.
  defp probe do
    if pid = Application.get_env(:phoenix_kit_automation, :probe), do: send(pid, {:ran, self()})
  end

  # Does its work in a linked process of its own, which raises over what it holds.
  def linked(_input, _s, _ctx) do
    probe()
    {:ok, Task.async(fn -> Map.fetch!(held(), "missing") end) |> Task.await()}
  end

  def linked_raise(_input, _s, _ctx),
    do: {:ok, Task.async(fn -> raise "with " <> held()["api_key"] end) |> Task.await()}

  def poll_linked(_settings, _cursor, _ctx),
    do: {:ok, [Task.async(fn -> Map.fetch!(held(), "missing") end) |> Task.await()], 1}

  # Traps exits and hears of its own process's end as a message.
  def linked_trapping(_input, _s, _ctx) do
    Process.flag(:trap_exit, true)
    child = spawn_link(fn -> exit(:gone) end)

    receive do
      {:EXIT, ^child, :gone} -> {:ok, "survived"}
    end
  end

  def sleeping(_input, settings, _ctx) do
    if settings["trap"], do: Process.flag(:trap_exit, true)
    probe()
    Process.sleep(:infinity)
  end

  # Asks to be woken in an hour.
  def napping(_input, _s, _ctx), do: {:wait, DateTime.add(DateTime.utc_now(), 3600)}

  # Waits for the test to let it answer.
  def gated(_input, _s, _ctx) do
    probe()

    receive do
      :go -> {:ok, "done"}
    end
  end

  # A feed that answers with the reason in the app env `:refusal`.
  def poll_refusing(_settings, _cursor, _ctx),
    do: {:error, Application.fetch_env!(:phoenix_kit_automation, :refusal)}

  # The items in the app env `:raw_items`, as they are, on every poll until
  # they all start (the cursor then moves to their count).
  def poll_raw(_settings, cursor, _ctx) do
    items = Application.get_env(:phoenix_kit_automation, :raw_items, [])
    if cursor, do: {:ok, [], cursor}, else: {:ok, items, length(items)}
  end

  # Like `poll_feed`, but while the app env `:break_start` holds a
  # function, calls it first (a test removes the workflow's version there,
  # so the runs cannot start).
  def poll_breaking(settings, cursor, ctx) do
    case Application.get_env(:phoenix_kit_automation, :break_start) do
      fun when is_function(fun, 1) -> fun.(ctx)
      _ -> :ok
    end

    poll_feed(settings, cursor, ctx)
  end

  def ctx_budget(_input, _s, ctx),
    do:
      {:ok,
       %{
         "budget" => ctx.budget && to_string(ctx.budget),
         "left" => ctx.budget_left && to_string(ctx.budget_left)
       }}

  def double(input, s, _ctx), do: {:ok, (input[s["field"]] || 0) * 2}

  def flaky(_input, _s, ctx) do
    if ctx.attempt < 3, do: {:error, :temporary}, else: {:ok, "worked on attempt #{ctx.attempt}"}
  end

  def boom(_input, _s, _ctx), do: raise("kaboom")

  # Calls the function in the app env `:late_fun` with the node's ctx (a
  # test fails the run there, so this step finishes after its run ended),
  # then answers like a paid call, or with what it returned as `{:answer, result}`.
  def late(_input, _s, ctx) do
    answer =
      case Application.get_env(:phoenix_kit_automation, :late_fun) do
        fun when is_function(fun, 1) -> fun.(ctx)
        _ -> :ok
      end

    case answer do
      {:answer, result} -> result
      _ -> {:ok, %{"paid" => true}, %{cost: 0.5}}
    end
  end

  def costly(_input, _s, _ctx), do: {:ok, "paid", %{cost: 0.75}}

  # Billed, then failed (a paid answer it could not use): the cost rides on
  # the error, when the engine says it takes it. Sends the test the ctx flag.
  def costly_fail(_input, _s, ctx) do
    if pid = Application.get_env(:phoenix_kit_automation, :test_pid),
      do: send(pid, {:error_cost, ctx[:error_cost]})

    if ctx[:error_cost] == true,
      do: {:error, {:fatal, :did_not_fit}, %{cost: 0.25}},
      else: {:error, {:fatal, :did_not_fit}}
  end

  def odd_error_meta(_input, _s, _ctx), do: {:error, :temporary, %{cost: 0.25, other: 1}}

  def costly_flaky(_input, _s, ctx) do
    if ctx.attempt < 2,
      do: {:error, :temporary, %{cost: 0.25}},
      else: {:ok, "paid", %{cost: 0.5}}
  end

  def priced(_input, _s, _ctx),
    do: {:ok, "paid", %{cost: Application.get_env(:phoenix_kit_automation, :test_cost)}}

  # Fails every time for a reason worth a retry, at the cost the test set.
  def billed_retry(_input, _s, _ctx),
    do: {:error, :temporary, %{cost: Application.get_env(:phoenix_kit_automation, :test_cost)}}

  def echo(_input, s, _ctx), do: {:ok, s["text"]}

  def slow(_input, _s, _ctx) do
    Process.sleep(1_000)
    {:ok, "late"}
  end
end
