defmodule PhoenixKitAutomation.Node do
  @moduledoc """
  The node contract: what a module hands Automation to offer a node.

  Any module (a PhoenixKit module or a host module listed in
  `config :phoenix_kit_automation, node_providers: [...]`) exports
  `automation_nodes/0`, returning a list of plain maps. Plain data on
  purpose: a module offering nodes does not depend on this one.

      def automation_nodes do
        [
          %{
            key: "ai.judge",                 # "<module>.<name>", unique
            name: "Judge",
            description: "Score the item against criteria",
            details: "Longer help: where the data comes from, " <>
                     "what the node adds to the item, what it needs.",
            category: "AI",
            icon: "hero-scale",
            kind: :action,                   # :action | :trigger | :logic
            inputs: ["in"],                  # default ["in"]; triggers: []
            outputs: ["out"],                # default ["out"]
            settings: [
              %{key: "endpoint", label: "Endpoint", type: :select,
                options: {PhoenixKitAI, :automation_endpoint_options, []},
                required: true},
              %{key: "image", label: "Image", type: :template,
                default: "{{ file_uuid }}"},
              %{key: "keep", label: "Keep as", type: :select,
                options: ["files", "inline"],
                default: "files",            # what a new node gets
                absent: "inline"},           # what a node saved before the field existed means
              %{key: "temperature", label: "Temperature", type: :number,
                advanced: true}              # in the panel's folded "Advanced" group
            ],
            run: {MyModule, :run_judge},     # (input, settings, ctx) -> result
            timeout: 120_000,                # ms; the step's lease is this plus a minute
            max_attempts: 2,                 # tries for a retryable error
            output: :put,                    # :put (default) | :replace
            sample: %{"total" => 31}
          }
        ]
      end

  ## Running

  `run` gets the item that reached the node (a map), the node's settings with
  every template already filled in from that item, and a context map:
  `run_uuid`, `step_uuid`, `workflow_uuid`, `node_id`, `attempt`, `cost_tag`
  (a string to pass as `run:` to cost-tracking verbs), `budget` (the run's
  whole budget, a `Decimal` or nil: the ceiling to compare everything the run
  has spent with), `budget_left` (what is left of it, a `Decimal` or nil),
  `run_started_at` (a `DateTime`, for counting only the run's own spend),
  `resumed` (a waiting step woke up), `error_cost` (`true`: a failure may
  carry its cost, below).

  It returns one of:

    * `{:ok, result}` — on the first output port;
    * `{:ok, port, result}` — on that port;
    * `{:ok, result, %{cost: Decimal | number, port: port}}` — with metadata;
    * `{:split, items}` — (logic) one child item per element ("For each");
      `{:split, items, %{dropped: n}}` says `n` elements were left out (a
      limit), shown on the step's output as `"dropped"`;
    * `{:wait, %NaiveDateTime{} | DateTime}` — come back at that time;
    * `{:wait, :decision}` — wait for a person (approve / reject ports);
    * `{:error, reason}` — failed; retried while `max_attempts` allows and
      the reason is not `{:fatal, _}`; then the `error` port when wired,
      else the run fails. To say something to the person, give the reason as
      a string: it is stored and shown (cut at 500 characters). The engine's
      and the built-in nodes' own reasons have words, and so may those the AI
      module knows; any other term, an unknown atom included, is stored and
      shown as a general sentence;
    * `{:error, reason, %{cost: Decimal | number | nil}}` — failed as above, after
      spending (a paid answer it could not use): the cost is added to the
      step's and the run's. The context's `error_cost: true` says the engine
      takes it; a node that sees no such key answers `{:error, reason}`.
      A cost of nil (not known) counts nothing. Over the run's budget the
      step is not tried again. The map holds the cost and nothing else.

  A raise, an exit or a throw is caught and fails the step. Its text is kept
  only for a `RuntimeError` and for connection and transport errors; of
  anything else only the class is stored, since many exceptions print the
  whole term they failed on. A process your code links to (`Task.async` and
  the like) that crashes fails the step the same way, with the class alone;
  its own crash report in the log is that process's and keeps its text.

  With `output: :put` (actions) the result is placed in the item under the
  node's output key (its `output_key` setting, else the node id) and the rest
  of the item passes on; with `:replace` (logic nodes) the result is the item.

  ## Triggers

  A trigger node has `kind: :trigger` and a `poll: {Mod, :fun}` called by the
  minute tick with `(settings, cursor, ctx)`, returning
  `{:ok, [%{key: dedupe_key, title: text, data: item}], new_cursor}`. Each
  key starts at most one run per workflow (a workflow set to try failed items
  again frees a failed item's key, up to three failed runs). `wake: topic` (a PubSub
  topic) makes the poll run as soon as anything is broadcast there, so the
  tick only catches what a message missed.

  The poll runs in a process of its own: it does not see the caller's process
  dictionary, the locale among it.
  """

  require Logger

  alias PhoenixKitAutomation.{Crash, Isolate, Log}

  @enforce_keys [:key, :name]
  defstruct key: nil,
            name: nil,
            description: nil,
            details: nil,
            category: "Other",
            icon: "hero-cube",
            kind: :action,
            inputs: ["in"],
            outputs: ["out"],
            settings: [],
            run: nil,
            poll: nil,
            wake: nil,
            timeout: 120_000,
            max_attempts: 1,
            output: :put,
            sample: nil,
            result_fields: nil,
            provider: nil,
            version: 1

  @type t :: %__MODULE__{}

  @field_types ~w(string text template number integer boolean select multiselect json path conditions keyvalue list cron)a

  @doc "The setting field types the editor knows."
  def field_types, do: @field_types

  @doc "A node spec from a provider's map; `{:error, why}` when it is unusable."
  @spec from_map(map(), module() | nil) :: {:ok, t()} | {:error, term()}
  def from_map(%{} = map, provider \\ nil) do
    key = get(map, :key)
    name = get(map, :name)
    kind = to_kind(get(map, :kind) || :action)

    case spec_problem(map, key, name, kind) do
      nil -> {:ok, build_spec(map, provider, key, name, kind)}
      problem -> {:error, problem}
    end
  end

  defp spec_problem(map, key, name, kind) do
    cond do
      not valid_key?(key) -> {:bad_key, key}
      not is_binary(name) -> {:no_name, key}
      kind == nil -> {:bad_kind, key}
      kind != :trigger and not callable?(get(map, :run)) -> {:no_run, key}
      kind == :trigger and bad_poll?(get(map, :poll)) -> {:bad_poll, key}
      true -> nil
    end
  end

  defp valid_key?(key), do: is_binary(key) and key =~ ~r/^[a-z0-9_]+(\.[a-z0-9_]+)+$/

  defp bad_poll?(poll), do: poll != nil and not callable?(poll)

  defp build_spec(map, provider, key, name, kind) do
    %__MODULE__{
      key: key,
      name: name,
      description: get(map, :description),
      details: get(map, :details),
      category: get(map, :category) || "Other",
      icon: get(map, :icon) || "hero-cube",
      kind: kind,
      inputs: ports(get(map, :inputs), if(kind == :trigger, do: [], else: ["in"])),
      outputs: ports(get(map, :outputs), ["out"]),
      settings: Enum.map(get(map, :settings) || [], &field/1),
      run: get(map, :run),
      poll: get(map, :poll),
      wake: get(map, :wake),
      timeout: positive(get(map, :timeout), 120_000),
      max_attempts: positive(get(map, :max_attempts), 1),
      output: if(get(map, :output) in [:replace, "replace"], do: :replace, else: :put),
      sample: get(map, :sample),
      result_fields: get(map, :result_fields),
      provider: provider,
      version: get(map, :version) || 1
    }
  end

  @doc "Calls the node's run function, turning a raise or exit into an error."
  def call(%__MODULE__{run: nil}, _input, _settings, _ctx), do: {:error, {:fatal, :no_run}}

  def call(%__MODULE__{run: run} = spec, input, settings, ctx),
    do: invoke(run, [input, settings, ctx], place(spec, ctx))

  @doc "Calls a trigger's poll function."
  def poll(%__MODULE__{poll: nil}, _settings, cursor, _ctx), do: {:ok, [], cursor}

  def poll(%__MODULE__{poll: poll} = spec, settings, cursor, ctx) do
    isolated(spec, ctx, :infinity, fn ->
      invoke(poll, [settings, cursor, ctx], place(spec, ctx))
    end)
  end

  # Runs a node's or a trigger's code where a process it linked to cannot take
  # the job along (`Isolate`). Of what ended it only the class is kept.
  @doc false
  def isolated(%__MODULE__{} = spec, ctx, timeout, fun) do
    case Isolate.run(fun, timeout) do
      {:ok, result} ->
        result

      {:exit, reason} ->
        class = Crash.exit_class(reason)
        Logger.warning("[Automation] #{place(spec, ctx)} crashed: exit #{class}")
        {:error, {:exit, class}}

      :timeout ->
        {:error, :timeout}
    end
  end

  defp invoke({mod, fun}, args, place), do: safe(fn -> apply(mod, fun, args) end, place)

  defp invoke({mod, fun, extra}, args, place),
    do: safe(fn -> apply(mod, fun, args ++ extra) end, place)

  defp invoke(fun, args, place) when is_function(fun),
    do: safe(fn -> apply(fun, args) end, place)

  # What a crash is stored as and what the log gets of it: `Crash`.
  defp safe(fun, place) do
    fun.()
  rescue
    e ->
      Log.crash(place, "** (#{inspect(e.__struct__)})", __STACKTRACE__)
      {:error, {:raised, Crash.banner(e)}}
  catch
    :exit, reason ->
      Log.crash(place, "exit #{Crash.exit_class(reason)}", __STACKTRACE__)
      {:error, {:exit, Crash.exit_text(reason)}}

    :throw, value ->
      Log.crash(place, "throw of #{Log.kind_of(value)}", __STACKTRACE__)
      {:error, {:throw, Log.kind_of(value)}}
  end

  # Where the log says a crash happened.
  defp place(%__MODULE__{key: key}, ctx) do
    ids =
      for {field, label} <- [step_uuid: "step", run_uuid: "run", workflow_uuid: "workflow"],
          uuid = ctx[field],
          do: ", #{label} #{uuid}"

    "a node of type #{key}" <> Enum.join(ids)
  end

  @doc "Options of a select field: a list, or `{m, f, a}` called now."
  def options(%{options: {m, f, a}}) do
    apply(m, f, a)
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  def options(%{options: list}) when is_list(list), do: list
  def options(_), do: []

  defp field(map) do
    %{
      key: to_string(get(map, :key)),
      label: get(map, :label) || humanize(get(map, :key)),
      type: to_type(get(map, :type)),
      required: get(map, :required) == true,
      default: get(map, :default),
      absent: get(map, :absent),
      help: get(map, :help),
      placeholder: get(map, :placeholder),
      options: get(map, :options),
      advanced: get(map, :advanced) == true,
      show_if: show_if(get(map, :show_if))
    }
  end

  # `{other_key, [values]}`: the field is shown (and asked) only while that
  # setting is one of the values.
  defp show_if({key, values}) when is_list(values),
    do: {to_string(key), Enum.map(values, &to_string/1)}

  defp show_if({key, value}), do: show_if({key, [value]})
  defp show_if(_), do: nil

  @doc "Whether a field is shown with these settings (`show_if`)."
  def shown?(%{show_if: {key, values}}, settings) when is_list(values) do
    values = Enum.map(values, &to_string/1)

    case settings[key] do
      v when is_binary(v) or is_atom(v) or is_number(v) -> to_string(v) in values
      l when is_list(l) -> Enum.any?(l, &(is_binary(&1) and &1 in values))
      _ -> false
    end
  end

  def shown?(_field, _settings), do: true

  @doc """
  The value a node has for a field it has nothing stored under.

  `default` is what a new node gets. `absent`, when the field declares it, is
  what an existing node saved before the field was added means: a provider
  that adds a setting whose default changes behaviour declares the old
  behaviour as `absent`, so old nodes keep it (in the editor too, and so on
  the next save) instead of picking up the new default.
  """
  def fallback(%{absent: absent}) when not is_nil(absent), do: absent
  def fallback(field), do: field[:default]

  @doc """
  What the node adds to the item, as `[{field, what it is}]`: its
  `result_fields` (a list, or `{m, f, a}` called with the node's settings
  first), else the keys of its `sample`.
  """
  def result_fields(%__MODULE__{result_fields: {m, f, a}}, settings) do
    apply(m, f, [settings | a])
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  def result_fields(%__MODULE__{result_fields: list}, _settings) when is_list(list),
    do:
      Enum.flat_map(list, fn
        {k, d} when is_binary(k) or is_atom(k) -> [{to_string(k), d}]
        k when is_binary(k) or is_atom(k) -> [{to_string(k), nil}]
        _ -> []
      end)

  def result_fields(%__MODULE__{sample: %{} = sample}, _settings),
    do: sample |> Map.keys() |> Enum.map(&{to_string(&1), nil})

  def result_fields(_, _), do: []

  defp to_type(t) when is_atom(t) and t in @field_types, do: t

  defp to_type(t) when is_binary(t) do
    Enum.find(@field_types, :string, &(Atom.to_string(&1) == t))
  end

  defp to_type(_), do: :string

  defp to_kind(k) when k in [:action, :trigger, :logic], do: k
  defp to_kind(k) when k in ["action", "trigger", "logic"], do: String.to_existing_atom(k)
  defp to_kind(_), do: nil

  defp ports(nil, default), do: default
  defp ports(list, _default) when is_list(list), do: Enum.map(list, &port_key/1)
  defp ports(_other, default), do: default

  defp positive(n, _default) when is_integer(n) and n > 0, do: n
  defp positive(_n, default), do: default

  defp port_key(%{} = p), do: to_string(get(p, :key))
  defp port_key(p), do: to_string(p)

  defp callable?({m, f}) when is_atom(m) and is_atom(f), do: true
  defp callable?({m, f, a}) when is_atom(m) and is_atom(f) and is_list(a), do: true
  defp callable?(f) when is_function(f, 3), do: true
  defp callable?(_), do: false

  defp humanize(nil), do: ""
  defp humanize(k), do: k |> to_string() |> String.replace("_", " ") |> String.capitalize()

  defp get(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
end
