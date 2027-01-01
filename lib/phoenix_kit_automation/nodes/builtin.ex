defmodule PhoenixKitAutomation.Nodes.Builtin do
  @moduledoc """
  Automation's own nodes: the generic triggers, logic (If, Switch, Filter,
  For each, Collect, Merge, Set fields, Wait, Approval, Fail), HTTP request,
  Save record and Run workflow. Every other node comes from a module's
  `automation_nodes/0` (`PhoenixKitAutomation.Node`).
  """

  # The node texts are marked, not translated: the registry caches these maps.
  # `PhoenixKitAutomation.NodeWords` translates them where they are shown.
  use Gettext, backend: PhoenixKitAutomation.Gettext

  import Ecto.Query

  alias PhoenixKitAutomation.{Condition, Crash, Engine, Log, Template}
  alias PhoenixKitAutomation.Json
  alias PhoenixKitAutomation.Schemas.{Record, Workflow}

  def automation_nodes do
    [
      # ── triggers ──
      %{
        key: "automation.manual",
        name: gettext_noop("Start by hand"),
        description:
          gettext_noop(
            "Run it by hand: Run test in the editor, with an item you type or pick, or Run on the workflows page."
          ),
        details:
          gettext_noop(
            "Starts a run only when someone presses Run test in the editor (the run starts with the item typed or picked there, as JSON) or Run on the workflow's card on the workflows page (the run starts with an empty item). Use it for workflows you start by hand, or while building one."
          ),
        category: "Triggers",
        icon: "hero-play",
        kind: :trigger,
        settings: [
          %{
            key: "sample",
            label: gettext_noop("Test item (JSON)"),
            type: :json,
            default: %{},
            help: gettext_noop("What a test run starts with.")
          }
        ]
      },
      %{
        key: "automation.schedule",
        name: gettext_noop("On a schedule"),
        description:
          gettext_noop(
            "Starts a run at the times a cron expression names, in the site's time zone (Settings)."
          ),
        details:
          gettext_noop(
            "Starts a run by itself at the times the cron line names, on the site's clock (Settings \u2192 time zone). The run starts with the fields you set here plus scheduled_at, the time it was due. Nothing comes from outside: add a node that fetches what the run should work on."
          ),
        category: "Triggers",
        icon: "hero-clock",
        kind: :trigger,
        poll: {__MODULE__, :poll_schedule},
        settings: [
          %{
            key: "cron",
            label: gettext_noop("When"),
            type: :cron,
            required: true,
            default: "0 3 * * *",
            help:
              gettext_noop("Minute hour day month weekday, e.g. 0 3 * * * for 03:00 every night.")
          },
          %{key: "item", label: gettext_noop("Item (JSON)"), type: :json, default: %{}}
        ]
      },
      # ── logic ──
      %{
        key: "automation.if",
        name: gettext_noop("If"),
        description: gettext_noop("Sends the item to true or false by rules."),
        details:
          gettext_noop(
            "Checks the item against your rules and sends it out of true when they hold, out of false when they don't. Nothing is added to the item. Wire both sides, or the item stops on the side left open."
          ),
        category: "Logic",
        icon: "hero-arrows-right-left",
        kind: :logic,
        outputs: ["true", "false"],
        output: :replace,
        run: {__MODULE__, :run_if},
        settings: [
          %{key: "rules", label: gettext_noop("Rules"), type: :conditions, default: []},
          %{
            key: "mode",
            label: gettext_noop("Match"),
            type: :select,
            default: "all",
            options: [{gettext_noop("All rules"), "all"}, {gettext_noop("Any rule"), "any"}]
          }
        ]
      },
      %{
        key: "automation.filter",
        name: gettext_noop("Filter"),
        description:
          gettext_noop(
            "Lets the item through only when the rules hold; others leave by \"dropped\"."
          ),
        details:
          gettext_noop(
            "Lets the item go on only when your rules hold. An item that fails them leaves through dropped (wire it to keep track of them) and the run ends there for it."
          ),
        category: "Logic",
        icon: "hero-funnel",
        kind: :logic,
        outputs: ["out", "dropped"],
        output: :replace,
        run: {__MODULE__, :run_filter},
        settings: [
          %{key: "rules", label: gettext_noop("Rules"), type: :conditions, default: []},
          %{
            key: "mode",
            label: gettext_noop("Match"),
            type: :select,
            default: "all",
            options: [{gettext_noop("All rules"), "all"}, {gettext_noop("Any rule"), "any"}]
          }
        ]
      },
      %{
        key: "automation.switch",
        name: gettext_noop("Switch"),
        description:
          gettext_noop("Picks a branch by a value: the first case equal to it, else \"other\"."),
        details:
          gettext_noop(
            "Reads one value of the item and sends it out of the first case that equals it, else out of other. Use it for more than two ways, where If has only true and false."
          ),
        category: "Logic",
        icon: "hero-queue-list",
        kind: :logic,
        outputs: ["case1", "case2", "case3", "case4", "other"],
        output: :replace,
        run: {__MODULE__, :run_switch},
        settings: [
          %{
            key: "value",
            label: gettext_noop("Value"),
            type: :template,
            required: true,
            placeholder: "{{ kind }}"
          },
          %{key: "case1", label: gettext_noop("Case 1"), type: :string},
          %{key: "case2", label: gettext_noop("Case 2"), type: :string},
          %{key: "case3", label: gettext_noop("Case 3"), type: :string},
          %{key: "case4", label: gettext_noop("Case 4"), type: :string}
        ]
      },
      %{
        key: "automation.for_each",
        name: gettext_noop("For each"),
        description:
          gettext_noop("Runs what follows once per element of a list (until a Collect)."),
        details:
          gettext_noop(
            "Takes a list from the item (for example a post's media) and runs the nodes after it once for each element, each as its own item. A Collect further on gathers the results back into one list."
          ),
        category: "Logic",
        icon: "hero-arrow-path-rounded-square",
        kind: :logic,
        outputs: ["item"],
        output: :replace,
        run: {__MODULE__, :run_for_each},
        settings: [
          %{
            key: "list",
            label: gettext_noop("List"),
            type: :template,
            required: true,
            placeholder: "{{ media }}"
          },
          %{key: "as", label: gettext_noop("Each element as"), type: :string, default: "element"},
          %{
            key: "limit",
            label: gettext_noop("At most"),
            type: :integer,
            default: 1000,
            help:
              gettext_noop(
                "Elements past this many are left out; the step then says how many (dropped) on the run's page."
              )
          }
        ]
      },
      %{
        key: "automation.collect",
        name: gettext_noop("Collect"),
        description:
          gettext_noop("Waits for every element of the For each and puts the results in a list."),
        details:
          gettext_noop(
            "Ends a For each: waits until every element has come through and puts their results in a list on one item, which then goes on."
          ),
        category: "Logic",
        icon: "hero-inbox-stack",
        kind: :logic,
        output: :replace,
        run: {__MODULE__, :run_passthrough},
        settings: [
          %{
            key: "field",
            label: gettext_noop("Put the list in"),
            type: :string,
            default: "items"
          },
          %{
            key: "pick",
            label: gettext_noop("Keep from each"),
            type: :path,
            help: gettext_noop("A field of each element's item (empty: everything it added).")
          }
        ]
      },
      %{
        key: "automation.merge",
        name: gettext_noop("Merge"),
        description: gettext_noop("Waits for every incoming branch and combines what arrived."),
        details:
          gettext_noop(
            "Waits until every branch wired into it has arrived, then sends one item on with all their fields combined. Use it to join branches that ran side by side."
          ),
        category: "Logic",
        icon: "hero-arrows-pointing-in",
        kind: :logic,
        output: :replace,
        run: {__MODULE__, :run_merge},
        settings: [
          %{
            key: "mode",
            label: gettext_noop("Combine"),
            type: :select,
            default: "merge",
            options: [
              {gettext_noop("Fields into one item"), "merge"},
              {gettext_noop("A list of the items"), "list"}
            ]
          }
        ]
      },
      %{
        key: "automation.set",
        name: gettext_noop("Set fields"),
        description: gettext_noop("Adds, changes or removes fields of the item."),
        details:
          gettext_noop(
            "Changes the item itself: adds or changes fields (values can use {{ fields }} of the item) and removes others. A dot reaches inside a field (author.name). Nothing outside is touched."
          ),
        category: "Data",
        icon: "hero-pencil-square",
        kind: :logic,
        output: :replace,
        run: {__MODULE__, :run_set},
        settings: [
          %{key: "fields", label: gettext_noop("Fields"), type: :keyvalue, default: []},
          %{key: "remove", label: gettext_noop("Remove"), type: :list, default: []}
        ]
      },
      %{
        key: "automation.wait",
        name: gettext_noop("Wait"),
        description: gettext_noop("Holds the item for a while."),
        details:
          gettext_noop(
            "Holds the item for the time you set, then sends it on unchanged. The run shows as waiting meanwhile; nothing is spent."
          ),
        category: "Logic",
        icon: "hero-pause-circle",
        kind: :logic,
        output: :replace,
        run: {__MODULE__, :run_wait},
        settings: [%{key: "minutes", label: gettext_noop("Minutes"), type: :number, default: 5}]
      },
      %{
        key: "automation.approval",
        name: gettext_noop("Ask a person"),
        description:
          gettext_noop("Waits until someone approves or rejects the item on the run's page."),
        details:
          gettext_noop(
            "Stops and waits for a person: the run's page shows the item with Approve and Reject, and it goes on out of the matching side. Runs waiting here are listed on Live threads."
          ),
        category: "Logic",
        icon: "hero-hand-raised",
        kind: :logic,
        outputs: ["approved", "rejected"],
        output: :replace,
        run: {__MODULE__, :run_approval},
        settings: [
          %{
            key: "question",
            label: gettext_noop("Question"),
            type: :text,
            default: gettext_noop("Approve this item?")
          }
        ]
      },
      %{
        key: "automation.fail",
        name: gettext_noop("Fail the run"),
        description: gettext_noop("Stops the run as failed, with a message."),
        details:
          gettext_noop(
            "Ends the run as failed with your message, for a branch that should never be reached or an item that must not go further."
          ),
        category: "Logic",
        icon: "hero-x-circle",
        kind: :logic,
        outputs: [],
        run: {__MODULE__, :run_fail},
        settings: [
          %{
            key: "message",
            label: gettext_noop("Message"),
            type: :template,
            default: gettext_noop("Stopped")
          }
        ]
      },
      # ── actions ──
      %{
        key: "automation.http",
        name: gettext_noop("HTTP request"),
        description: gettext_noop("Calls a URL; the answer's status and body go on the item."),
        details:
          gettext_noop(
            "Calls a web address (GET, POST\u2026) with fields of the item, and adds the answer's status and body to the item. An answer of 400 or more fails the step (wire error to handle it). Addresses inside the server's own network are refused, unless the site's config allows them."
          ),
        category: "Data",
        icon: "hero-globe-alt",
        kind: :action,
        run: {__MODULE__, :run_http},
        max_attempts: 3,
        timeout: 60_000,
        settings: [
          %{
            key: "method",
            label: gettext_noop("Method"),
            type: :select,
            default: "GET",
            options: ~w(GET POST PUT PATCH DELETE)
          },
          %{key: "url", label: gettext_noop("URL"), type: :template, required: true},
          %{key: "headers", label: gettext_noop("Headers"), type: :keyvalue, default: []},
          %{key: "body", label: gettext_noop("Body (JSON or text)"), type: :template},
          %{
            key: "output_key",
            label: gettext_noop("Put the answer in"),
            type: :string,
            advanced: true
          }
        ]
      },
      %{
        key: "automation.save_record",
        name: gettext_noop("Save record"),
        description:
          gettext_noop("Keeps a result under a collection and key (replacing the previous one)."),
        details:
          gettext_noop(
            "Keeps the result in this site's database under a collection and a key (for example index / the media's uuid). Saving the same key again replaces the earlier result. See them on Automation \u2192 Records."
          ),
        category: "Data",
        icon: "hero-archive-box-arrow-down",
        kind: :action,
        run: {__MODULE__, :run_save_record},
        settings: [
          %{
            key: "collection",
            label: gettext_noop("Collection"),
            type: :string,
            required: true,
            default: "results"
          },
          %{
            key: "key",
            label: gettext_noop("Key"),
            type: :template,
            required: true,
            placeholder: "{{ media_uuid }}"
          },
          %{
            key: "data",
            label: gettext_noop("Data"),
            type: :template,
            default: "{{ item }}",
            help: gettext_noop("{{ item }} keeps the whole item.")
          },
          %{
            key: "output_key",
            label: gettext_noop("Put the record id in"),
            type: :string,
            advanced: true
          }
        ]
      },
      %{
        key: "automation.run_workflow",
        name: gettext_noop("Run a workflow"),
        description:
          gettext_noop("Starts another workflow with this item (and does not wait for it)."),
        details:
          gettext_noop(
            "Starts another workflow with this item as its starting item, and goes on without waiting for it to finish. A workflow may start itself (to page through a list, say); a chain of runs started this way stops at 10 deep, with the 11th failing. A run a person starts begins a new count."
          ),
        category: "Data",
        icon: "hero-arrow-top-right-on-square",
        kind: :action,
        run: {__MODULE__, :run_workflow},
        settings: [
          %{
            key: "workflow",
            label: gettext_noop("Workflow"),
            type: :select,
            required: true,
            options: {__MODULE__, :workflow_options, []}
          }
        ]
      }
    ]
  end

  # ── triggers ──

  @doc false
  def poll_schedule(settings, cursor, ctx) do
    alias PhoenixKitAutomation.Cron

    if Cron.valid?(settings["cron"]) do
      # The expression is read on the site's clock: "0 9 * * *" is 9:00
      # there. The cursor is the last minute looked at, so a late tick still
      # starts a minute it missed (up to a quarter of an hour back).
      now = Cron.slot()

      items =
        for slot <- Cron.due_slots(settings["cron"], cursor_slot(cursor)) do
          item = Map.merge(as_map(settings["item"]), %{"scheduled_at" => slot})
          %{key: schedule_key(ctx, slot), title: "Scheduled #{slot}", data: item}
        end

      {:ok, items, now}
    else
      {:error, :bad_cron}
    end
  end

  # The key carries the trigger's node: two schedules of one workflow that
  # are due in the same minute each start their own run.
  defp schedule_key(%{node_id: node_id}, slot) when is_binary(node_id),
    do: "schedule:" <> node_id <> ":" <> slot

  defp schedule_key(_ctx, slot), do: "schedule:" <> slot

  # Cursors written before slots were wall minutes were UTC ISO times.
  defp cursor_slot(c) when is_binary(c) and byte_size(c) == 16, do: c
  defp cursor_slot(_), do: nil

  # ── logic ──

  def run_if(input, s, ctx) do
    port =
      if rules_hold?(s, ctx),
        do: "true",
        else: "false"

    {:ok, port, input}
  end

  def run_filter(input, s, ctx) do
    if rules_hold?(s, ctx),
      do: {:ok, "out", input},
      else: {:ok, "dropped", input}
  end

  # The rules as written: `Condition` fills their placeholders itself. Those in
  # `s` are filled already, and filling them twice would read an item's own text
  # as a template.
  defp rules_hold?(s, ctx) do
    rules = Map.get(ctx, :configured, s)["rules"]
    Condition.match?(rules || [], s["mode"] || "all", ctx.scope)
  end

  def run_switch(input, s, _ctx) do
    value = Template.to_text(s["value"])

    port =
      Enum.find(~w(case1 case2 case3 case4), "other", fn c ->
        s[c] not in [nil, ""] and to_string(s[c]) == value
      end)

    {:ok, port, input}
  end

  def run_for_each(_input, s, _ctx) do
    limit = s["limit"] || 1000

    case s["list"] do
      list when is_list(list) -> split(list, max(limit, 0))
      nil -> {:split, []}
      "" -> {:split, []}
      other -> {:error, {:fatal, {:not_a_list, Template.to_text(other) |> String.slice(0, 80)}}}
    end
  end

  # The elements past the limit are counted, so the step can say so.
  defp split(list, limit) do
    case length(list) - limit do
      dropped when dropped > 0 -> {:split, Enum.take(list, limit), %{dropped: dropped}}
      _ -> {:split, list}
    end
  end

  def run_passthrough(input, _s, _ctx), do: {:ok, input}

  def run_merge(%{"inputs" => inputs}, s, _ctx) do
    present = Enum.reject(inputs, &is_nil/1)

    if s["mode"] == "list",
      do: {:ok, %{"items" => present}},
      else: {:ok, Enum.reduce(present, %{}, &Map.merge(&2, as_map(&1)))}
  end

  def run_merge(input, _s, _ctx), do: {:ok, input}

  def run_set(input, s, _ctx) do
    item =
      Enum.reduce(s["fields"] || [], input, fn
        %{"key" => k, "value" => v}, acc when is_binary(k) and k != "" -> put_path(acc, k, v)
        _, acc -> acc
      end)

    {:ok, s["remove"] |> List.wrap() |> Enum.reduce(item, &drop_path(&2, &1))}
  end

  # Ten years at most, the run deadline's cap: a huge or non-numeric number
  # would overflow the date arithmetic and fail the step with a raw crash.
  @max_wait_minutes 5_256_000

  def run_wait(_input, s, _ctx) do
    minutes = s["minutes"] || 5
    minutes = if is_number(minutes), do: min(max(minutes, 0), @max_wait_minutes), else: 5
    seconds = round(minutes * 60)
    {:wait, NaiveDateTime.add(NaiveDateTime.utc_now(), max(seconds, 1))}
  end

  def run_approval(_input, _s, _ctx), do: {:wait, :decision}

  def run_fail(_input, s, _ctx), do: {:error, {:fatal, {:stopped, s["message"] || "Stopped"}}}

  # ── actions ──

  def run_http(_input, s, _ctx) do
    headers =
      for %{"key" => k, "value" => v} <- s["headers"] || [],
          is_binary(k) and k != "",
          do: {k, Template.to_text(v)}

    body = s["body"]

    # Redirects are followed here, each target checked like the first, so
    # a host's `req_options` cannot switch Req's own following back on. The
    # answer is read as it arrives and no further than the byte budget, and
    # decoded here: Req would read (and inflate) the whole of it first.
    req_opts =
      Application.get_env(:phoenix_kit_automation, :req_options, [])
      |> Keyword.merge(
        [
          method: http_method(s["method"]),
          headers: headers,
          receive_timeout: 50_000,
          retry: false,
          redirect: false,
          decode_body: false,
          into: &take_budget/2
        ] ++ body_opt(body)
      )

    s["url"] |> http_request(req_opts, 3) |> http_result()
  end

  # An answer is kept up to a megabyte (one byte more is read, to know it
  # was longer); the rest is never read.
  @body_budget 1_000_000

  @doc false
  def take_budget({:data, data}, {req, resp}) do
    body = if is_binary(resp.body), do: resp.body, else: ""
    room = @body_budget + 1 - byte_size(body)

    if byte_size(data) >= room,
      do: {:halt, {req, %{resp | body: body <> binary_part(data, 0, room)}}},
      else: {:cont, {req, %{resp | body: body <> data}}}
  end

  defp http_result(response) do
    case response do
      {:ok, %Req.Response{status: status} = response} when status < 500 ->
        if status >= 400,
          do: {:error, {:fatal, {:http_status, status}}},
          else: answer(status, decode_answer(response))

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http_status, status}}

      {:error, {:fatal, _}} = refused ->
        refused

      {:error, e} when is_exception(e) ->
        {:error, {:http_error, Crash.message(e) |> String.slice(0, 200)}}

      {:error, other} ->
        {:error, {:http_error, Log.kind_of(other)}}
    end
  end

  # Not tried again: the address did answer, so the call (a POST, say) was made.
  defp answer(_status, {:error, {:unreadable, enc}}),
    do:
      {:error, {:fatal, {:http_error, "the answer says it is #{enc} but can't be read as that"}}}

  defp answer(status, body), do: {:ok, %{"status" => status, "body" => limit_body(body)}}

  @methods %{
    "get" => :get,
    "post" => :post,
    "put" => :put,
    "patch" => :patch,
    "delete" => :delete,
    "head" => :head
  }

  defp http_method(m), do: Map.get(@methods, m |> to_string() |> String.downcase(), :get)

  @redirects [301, 302, 303, 307, 308]
  # Headers that may follow a redirect to another origin; any other (an
  # API key under any name) stays with the origin it was written for.
  @portable_headers ~w(accept accept-language user-agent content-type)
  @body_headers ~w(content-type content-length content-encoding)

  defp http_request(url, opts, hops_left) do
    case PhoenixKitAutomation.UrlGuard.check(url) do
      :ok ->
        case Req.request(Keyword.put(opts, :url, url)) do
          {:ok, %Req.Response{status: status} = resp} when status in @redirects ->
            follow_redirect(resp, url, opts, hops_left)

          other ->
            other
        end

      {:error, reason} ->
        {:error, {:fatal, {:url_refused, reason}}}
    end
  end

  defp follow_redirect(%Req.Response{status: status} = resp, url, opts, hops_left) do
    case Req.Response.get_header(resp, "location") do
      [location | _] when hops_left > 0 ->
        next = URI.merge(url, String.trim(location)) |> to_string()

        case redirect_opts(opts, status, url, next) do
          {:error, _} = refused -> refused
          next_opts -> http_request(next, next_opts, hops_left - 1)
        end

      [_ | _] ->
        {:error, {:fatal, :too_many_redirects}}

      [] ->
        {:ok, resp}
    end
  end

  # 303 becomes GET (HEAD stays HEAD), and so does a POST answered by 301 or
  # 302; the body goes with the method, and with it the headers about the
  # body. Credentials are not sent to another origin.
  defp redirect_opts(opts, status, from, to) do
    method = opts[:method]

    opts =
      if (status == 303 and method != :head) or (status in [301, 302] and method == :post),
        do:
          opts
          |> Keyword.put(:method, :get)
          |> Keyword.drop([:json, :body])
          |> drop_headers(@body_headers),
        else: opts

    cond do
      origin(from) == origin(to) ->
        opts

      # Nothing is sent from https down to plain http.
      URI.parse(from).scheme == "https" and URI.parse(to).scheme != "https" ->
        {:error, {:fatal, :redirect_downgrade}}

      true ->
        opts
        |> Keyword.delete(:auth)
        |> Keyword.drop([:json, :body])
        |> keep_headers(@portable_headers)
    end
  end

  defp keep_headers(opts, names) do
    Keyword.update(opts, :headers, [], fn headers ->
      Enum.filter(headers, fn {k, _} -> String.downcase(to_string(k)) in names end)
    end)
  end

  defp drop_headers(opts, names) do
    Keyword.update(opts, :headers, [], fn headers ->
      Enum.reject(headers, fn {k, _} -> String.downcase(to_string(k)) in names end)
    end)
  end

  # The default port counts as the same origin: `https://host/x` and
  # `https://host:443/y` are one origin, and credentials follow them.
  defp origin(url) do
    u = URI.parse(url)
    scheme = u.scheme && String.downcase(u.scheme)
    {scheme, u.host && String.downcase(u.host), u.port || default_port(scheme)}
  end

  defp default_port("https"), do: 443
  defp default_port("http"), do: 80
  defp default_port(_), do: nil

  defp body_opt(nil), do: []
  defp body_opt(""), do: []
  defp body_opt(%{} = map), do: [json: map]
  defp body_opt(list) when is_list(list), do: [json: list]

  defp body_opt(text) when is_binary(text) do
    case Json.decode(text) do
      {:ok, json} when is_map(json) or is_list(json) -> [json: json]
      _ -> [body: text]
    end
  end

  defp body_opt(other), do: [body: Template.to_text(other)]

  # A gzip or deflate answer (sent unasked, or asked for through the host's
  # `req_options`) is inflated no further than the budget either; JSON is
  # decoded only when it came whole. One that cannot be inflated is an error:
  # as an empty text it would look like an answer.
  defp decode_answer(%Req.Response{body: body} = response) when is_binary(body) do
    whole? = byte_size(body) <= @body_budget

    case Req.Response.get_header(response, "content-encoding") do
      [enc | _] when enc in ["gzip", "x-gzip", "deflate"] and body != "" ->
        case inflate(body, enc) do
          {:ok, text, finished?} -> decode_text(response, text, whole? and finished?)
          :error -> {:error, {:unreadable, enc}}
        end

      _ ->
        decode_text(response, body, whole?)
    end
  end

  defp decode_answer(%Req.Response{body: body}), do: body

  defp decode_text(response, body, whole?) do
    json? =
      response
      |> Req.Response.get_header("content-type")
      |> Enum.any?(&String.contains?(String.downcase(&1), "json"))

    with true <- json? and whole?,
         {:ok, decoded} <- Json.decode(body) do
      decoded
    else
      _ -> body
    end
  end

  # 31 reads a gzip header, 15 a zlib one ("deflate" as the standard has it),
  # -15 none (as many servers send "deflate").
  defp inflate(compressed, "deflate") do
    with :error <- inflate_as(compressed, 15), do: inflate_as(compressed, -15)
  end

  defp inflate(compressed, _gzip), do: inflate_as(compressed, 31)

  defp inflate_as(compressed, window_bits) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, window_bits)
      inflate_loop(z, :zlib.safeInflate(z, compressed), [], 0)
    rescue
      _ -> :error
    after
      :zlib.close(z)
    end
  end

  # `{:ok, text, finished?}` or `:error`. The stream is fed once and then
  # asked for more with empty input: what zlib buffered comes out chunk by
  # chunk. When it asks for input that never comes, the answer was cut at
  # the byte budget — what inflated so far is the answer, not an error —
  # unless nothing inflated at all, which is no answer (an empty text
  # would look like one). Any other answer from zlib (an error tuple, a
  # need_dictionary) reads the same way.
  defp inflate_loop(z, {state, chunk}, acc, size) when state in [:continue, :finished] do
    added = IO.iodata_length(chunk)
    size = size + added
    acc = [acc, chunk]

    cond do
      size > @body_budget -> {:ok, IO.iodata_to_binary(acc), false}
      state == :finished -> {:ok, IO.iodata_to_binary(acc), true}
      added == 0 and size > 0 -> {:ok, IO.iodata_to_binary(acc), false}
      added == 0 -> :error
      true -> inflate_loop(z, :zlib.safeInflate(z, []), acc, size)
    end
  end

  defp inflate_loop(_z, _other, acc, size) when size > 0,
    do: {:ok, acc |> IO.iodata_to_binary(), false}

  defp inflate_loop(_z, _other, _acc, _size), do: :error

  # An answer is kept up to a megabyte: text cut at a character boundary,
  # a decoded JSON answer larger than that kept as the start of its text.
  defp limit_body(body) when is_binary(body) and byte_size(body) > 1_000_000,
    do: utf8_prefix(binary_part(body, 0, 1_000_000))

  defp limit_body(body) when is_map(body) or is_list(body) do
    case Json.encode(body) do
      {:ok, text} when byte_size(text) > 1_000_000 -> utf8_prefix(binary_part(text, 0, 1_000_000))
      _ -> body
    end
  end

  defp limit_body(body), do: body

  defp utf8_prefix(bin) do
    case String.chunk(bin, :valid) do
      [valid | _] -> valid
      [] -> ""
    end
  end

  def run_save_record(input, s, ctx) do
    # Both halves of the record's address are fitted to their columns
    # (collection varchar(100), key varchar(300)): a longer one, typed or
    # filled in from the item, would fail the insert on every run.
    collection = s["collection"] |> Template.to_text() |> Engine.fit_key(100)
    key = s["key"] |> Template.to_text() |> Engine.fit_key()

    # A key (or collection) that came out empty, say from a placeholder naming
    # a field the item lacks, would put every item into one shared record.
    cond do
      String.trim(collection) == "" -> {:error, {:fatal, :no_record_collection}}
      String.trim(key) == "" -> {:error, {:fatal, :no_record_key}}
      true -> save_record(input, s, ctx, collection, key)
    end
  end

  defp save_record(input, s, ctx, collection, key) do
    data =
      case s["data"] do
        %{} = map -> map
        nil -> input
        other -> %{"value" => other}
      end

    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    {:ok, record} =
      Engine.repo().insert(
        %Record{
          collection: collection,
          key: key,
          data: Engine.json_safe(data),
          workflow_uuid: ctx.workflow_uuid,
          run_uuid: ctx.run_uuid,
          inserted_at: now,
          updated_at: now
        },
        on_conflict: {:replace, [:data, :workflow_uuid, :run_uuid, :updated_at]},
        conflict_target: [:collection, :key],
        returning: true
      )

    {:ok, %{"record_uuid" => record.uuid, "collection" => record.collection, "key" => record.key}}
  end

  # The other workflow runs its published version: one never switched on (it
  # would run whatever its draft holds, saving a new version on every call)
  # or archived is refused, and so is a chain of workflows starting each
  # other without end.
  def run_workflow(input, s, ctx) do
    target = s["workflow"]

    with %Workflow{status: status, active_version_uuid: version} = wf
         when status != "archived" and is_binary(version) <- target_workflow(target),
         false <- Engine.too_deep?(ctx.run_uuid),
         {:ok, run} <- Engine.start_run(wf, input, parent: ctx.run_uuid, trigger: nil) do
      {:ok, %{"run_uuid" => run.uuid}}
    else
      nil -> {:error, {:fatal, :workflow_not_found}}
      %Workflow{} -> {:error, {:fatal, :workflow_not_on}}
      true -> {:error, {:fatal, :too_deep}}
      {:error, reason} -> {:error, {:fatal, reason}}
    end
  end

  defp target_workflow(uuid) when is_binary(uuid) do
    case Ecto.UUID.cast(uuid) do
      {:ok, uuid} -> Engine.repo().get(Workflow, uuid)
      :error -> nil
    end
  end

  defp target_workflow(_), do: nil

  @doc false
  def workflow_options do
    Engine.repo().all(
      from(w in Workflow,
        where: w.status != "archived",
        order_by: w.name,
        select: {w.name, w.uuid}
      )
    )
  end

  defp as_map(%{} = m), do: m
  defp as_map(_), do: %{}

  # A field by its name, else (as `put_path/3` writes) the one a dotted path
  # names. A path that leads nowhere, or into a list, removes nothing.
  defp drop_path(map, path) when is_map(map) and is_map_key(map, path), do: Map.delete(map, path)

  defp drop_path(map, path) when is_binary(path) do
    with [first, rest] <- String.split(path, ".", parts: 2),
         %{^first => %{} = inner} <- map do
      Map.put(map, first, drop_path(inner, rest))
    else
      _ -> map
    end
  end

  defp drop_path(map, _path), do: map

  defp put_path(map, path, value) do
    keys = String.split(path, ".", trim: true)
    put_in(map, Enum.map(keys, &Access.key(&1, %{})), value)
  rescue
    _ -> Map.put(map, path, value)
  end
end
