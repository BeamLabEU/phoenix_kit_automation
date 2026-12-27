defmodule PhoenixKitAutomation.Migrations do
  @moduledoc """
  Versioned migration chain of `phoenix_kit_automation`, returned from
  the module's `migration_module` callback. `mix phoenix_kit.update` compares
  `migrated_version_runtime/1` with `current_version/0` and generates a host
  migration calling `up/1` when behind.

  The version is a `COMMENT ON TABLE phoenix_kit_automation_workflows`. Every
  statement guards itself, so the chain re-runs cleanly.

  Versions:

    * `0` — not installed
    * `1` — workflows, versions, runs, steps, arrivals, events, the trigger
      inbox and records
    * `2` — wider step durations and run keys, and the pruning index
  """

  use Ecto.Migration

  alias PhoenixKit.Migrations.Postgres.Helpers

  @current_version 2
  @default_prefix "public"
  @version_table "phoenix_kit_automation_workflows"

  @doc "The version this code expects the schema to be at."
  @spec current_version() :: pos_integer()
  def current_version, do: @current_version

  @doc "Migrate up to (and including) the target version. Migration context only."
  @spec up(keyword()) :: :ok
  def up(opts \\ []) do
    opts = with_defaults(opts, @current_version)
    installed = read_version(repo(), opts.escaped_prefix)

    if installed < opts.version do
      Enum.each((installed + 1)..opts.version, &step(&1, :up, opts.prefix))
    end

    record_version(opts.prefix, max(installed, opts.version))
    :ok
  end

  @doc "Roll back. Migration context only."
  @spec down(keyword()) :: :ok
  def down(opts \\ []) do
    opts = with_defaults(opts, 0)
    installed = read_version(repo(), opts.escaped_prefix)

    if installed > opts.version do
      Enum.each(installed..(opts.version + 1)//-1, &step(&1, :down, opts.prefix))
    end

    if opts.version > 0, do: record_version(opts.prefix, opts.version)
    :ok
  end

  @doc "The installed version, read through PhoenixKit's repo (for Mix tasks)."
  @spec migrated_version_runtime(keyword()) :: non_neg_integer()
  def migrated_version_runtime(opts \\ []) do
    opts = with_defaults(opts, @current_version)
    read_version(PhoenixKit.RepoHelper.repo(), opts.escaped_prefix)
  rescue
    _ -> 0
  end

  @doc false
  # The statements of a version, for tests and the manifest generator.
  def statements(1, prefix), do: v1(prefix)
  def statements(2, prefix), do: v2_up(prefix)

  # ── v1 ──────────────────────────────────────────────────────────────

  defp step(1, :up, prefix), do: Enum.each(v1(prefix), &execute/1)

  defp step(1, :down, prefix) do
    for t <- ~w(records trigger_inbox events arrivals steps runs versions workflows) do
      execute("DROP TABLE IF EXISTS #{q("phoenix_kit_automation_#{t}", prefix)} CASCADE")
    end
  end

  defp step(2, :up, prefix), do: Enum.each(v2_up(prefix), &execute/1)
  defp step(2, :down, prefix), do: Enum.each(v2_down(prefix), &execute/1)

  # V2: a step's duration in bigint (a wait of weeks passed int4), a
  # run's key wide enough for a failed item's marked key, and the index
  # the pruning of old runs reads.
  defp v2_up(prefix) do
    steps = q("phoenix_kit_automation_steps", prefix)
    runs = q("phoenix_kit_automation_runs", prefix)

    [
      "ALTER TABLE #{steps} ALTER COLUMN duration_ms TYPE bigint",
      "ALTER TABLE #{runs} ALTER COLUMN dedupe_key TYPE varchar(400)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_automation_runs_finished_index ON #{runs} (workflow_uuid, finished_at) WHERE status IN ('succeeded', 'failed', 'cancelled')"
    ]
  end

  # Down reverses the widening too: a marker that said 1 while the columns
  # were still wide would misdescribe the schema. A value that no longer
  # fits (a duration past int4, a marked key past 300) fails the alter
  # loudly rather than leave a lying marker behind.
  defp v2_down(prefix) do
    steps = q("phoenix_kit_automation_steps", prefix)
    runs = q("phoenix_kit_automation_runs", prefix)

    [
      "DROP INDEX IF EXISTS #{q("phoenix_kit_automation_runs_finished_index", prefix)}",
      "ALTER TABLE #{steps} ALTER COLUMN duration_ms TYPE integer",
      "ALTER TABLE #{runs} ALTER COLUMN dedupe_key TYPE varchar(300)"
    ]
  end

  defp v1(prefix) do
    uuid = "uuid PRIMARY KEY NOT NULL DEFAULT #{Helpers.uuid_v7_call(prefix)}"
    wf = q("phoenix_kit_automation_workflows", prefix)
    ver = q("phoenix_kit_automation_versions", prefix)
    runs = q("phoenix_kit_automation_runs", prefix)
    steps = q("phoenix_kit_automation_steps", prefix)
    arr = q("phoenix_kit_automation_arrivals", prefix)
    ev = q("phoenix_kit_automation_events", prefix)
    inbox = q("phoenix_kit_automation_trigger_inbox", prefix)
    rec = q("phoenix_kit_automation_records", prefix)
    users = q("phoenix_kit_users", prefix)

    [
      """
      CREATE TABLE IF NOT EXISTS #{wf} (
        uuid #{uuid},
        name varchar(200) NOT NULL,
        description text,
        status varchar(20) NOT NULL DEFAULT 'draft'
          CHECK (status IN ('draft', 'active', 'paused', 'archived')),
        graph jsonb NOT NULL DEFAULT '{}'::jsonb,
        settings jsonb NOT NULL DEFAULT '{}'::jsonb,
        active_version_uuid uuid,
        trigger_state jsonb NOT NULL DEFAULT '{}'::jsonb,
        created_by_uuid uuid REFERENCES #{users}(uuid) ON DELETE SET NULL,
        inserted_at timestamp(0) without time zone NOT NULL DEFAULT now(),
        updated_at timestamp(0) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE INDEX IF NOT EXISTS phoenix_kit_automation_workflows_status_index ON #{wf} (status)",
      """
      CREATE TABLE IF NOT EXISTS #{ver} (
        uuid #{uuid},
        workflow_uuid uuid NOT NULL REFERENCES #{wf}(uuid) ON DELETE CASCADE,
        number integer NOT NULL,
        graph jsonb NOT NULL,
        settings jsonb NOT NULL DEFAULT '{}'::jsonb,
        note varchar(500),
        created_by_uuid uuid REFERENCES #{users}(uuid) ON DELETE SET NULL,
        inserted_at timestamp(0) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_automation_versions_number_index ON #{ver} (workflow_uuid, number)",
      """
      CREATE TABLE IF NOT EXISTS #{runs} (
        uuid #{uuid},
        workflow_uuid uuid NOT NULL REFERENCES #{wf}(uuid) ON DELETE CASCADE,
        version_uuid uuid NOT NULL REFERENCES #{ver}(uuid) ON DELETE CASCADE,
        status varchar(20) NOT NULL DEFAULT 'queued'
          CHECK (status IN ('queued', 'running', 'paused', 'succeeded', 'failed', 'cancelled')),
        stepping boolean NOT NULL DEFAULT false,
        trigger varchar(40) NOT NULL DEFAULT 'manual',
        title varchar(300),
        input jsonb NOT NULL DEFAULT '{}'::jsonb,
        dedupe_key varchar(300),
        parent_run_uuid uuid REFERENCES #{runs}(uuid) ON DELETE SET NULL,
        started_by_uuid uuid REFERENCES #{users}(uuid) ON DELETE SET NULL,
        error jsonb,
        cost numeric(28, 18) NOT NULL DEFAULT 0,
        current_nodes jsonb NOT NULL DEFAULT '[]'::jsonb,
        breakpoints jsonb NOT NULL DEFAULT '[]'::jsonb,
        counts jsonb NOT NULL DEFAULT '{}'::jsonb,
        deadline_at timestamp(0) without time zone,
        started_at timestamp(0) without time zone,
        finished_at timestamp(0) without time zone,
        inserted_at timestamp(0) without time zone NOT NULL DEFAULT now(),
        updated_at timestamp(0) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE INDEX IF NOT EXISTS phoenix_kit_automation_runs_workflow_index ON #{runs} (workflow_uuid, inserted_at DESC)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_automation_runs_live_index ON #{runs} (status) WHERE status IN ('queued', 'running', 'paused')",
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_automation_runs_dedupe_index ON #{runs} (workflow_uuid, dedupe_key) WHERE dedupe_key IS NOT NULL",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_automation_runs_parent_index ON #{runs} (parent_run_uuid) WHERE parent_run_uuid IS NOT NULL",
      """
      CREATE TABLE IF NOT EXISTS #{steps} (
        uuid #{uuid},
        run_uuid uuid NOT NULL REFERENCES #{runs}(uuid) ON DELETE CASCADE,
        node_id varchar(100) NOT NULL,
        occurrence varchar(200) NOT NULL DEFAULT '',
        status varchar(20) NOT NULL DEFAULT 'ready'
          CHECK (status IN ('ready', 'running', 'waiting', 'succeeded', 'failed', 'skipped', 'cancelled')),
        input jsonb NOT NULL DEFAULT '{}'::jsonb,
        settings jsonb,
        override jsonb,
        output jsonb,
        ports jsonb NOT NULL DEFAULT '[]'::jsonb,
        error jsonb,
        attempt integer NOT NULL DEFAULT 0,
        fence integer NOT NULL DEFAULT 0,
        lease_until timestamp(0) without time zone,
        wake_at timestamp(0) without time zone,
        cost numeric(28, 18) NOT NULL DEFAULT 0,
        duration_ms integer,
        started_at timestamp(3) without time zone,
        finished_at timestamp(3) without time zone,
        inserted_at timestamp(3) without time zone NOT NULL DEFAULT now(),
        updated_at timestamp(3) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_automation_steps_occurrence_index ON #{steps} (run_uuid, node_id, occurrence)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_automation_steps_active_index ON #{steps} (status, lease_until) WHERE status IN ('ready', 'running', 'waiting')",
      """
      CREATE TABLE IF NOT EXISTS #{arr} (
        uuid #{uuid},
        run_uuid uuid NOT NULL REFERENCES #{runs}(uuid) ON DELETE CASCADE,
        edge_id varchar(100) NOT NULL,
        target_node varchar(100) NOT NULL,
        target_occurrence varchar(200) NOT NULL DEFAULT '',
        source_occurrence varchar(200) NOT NULL DEFAULT '',
        live boolean NOT NULL,
        payload jsonb,
        inserted_at timestamp(3) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_automation_arrivals_unique_index ON #{arr} (run_uuid, edge_id, target_occurrence, source_occurrence)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_automation_arrivals_target_index ON #{arr} (run_uuid, target_node, target_occurrence)",
      """
      CREATE TABLE IF NOT EXISTS #{ev} (
        uuid #{uuid},
        run_uuid uuid REFERENCES #{runs}(uuid) ON DELETE CASCADE,
        workflow_uuid uuid REFERENCES #{wf}(uuid) ON DELETE CASCADE,
        step_uuid uuid,
        kind varchar(40) NOT NULL,
        actor_uuid uuid REFERENCES #{users}(uuid) ON DELETE SET NULL,
        data jsonb NOT NULL DEFAULT '{}'::jsonb,
        inserted_at timestamp(3) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE INDEX IF NOT EXISTS phoenix_kit_automation_events_run_index ON #{ev} (run_uuid, inserted_at)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_automation_events_workflow_index ON #{ev} (workflow_uuid, inserted_at)",
      """
      CREATE TABLE IF NOT EXISTS #{inbox} (
        uuid #{uuid},
        workflow_uuid uuid NOT NULL REFERENCES #{wf}(uuid) ON DELETE CASCADE,
        source_key varchar(300) NOT NULL,
        run_uuid uuid REFERENCES #{runs}(uuid) ON DELETE SET NULL,
        inserted_at timestamp(0) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_automation_trigger_inbox_index ON #{inbox} (workflow_uuid, source_key)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_automation_trigger_inbox_run_index ON #{inbox} (run_uuid) WHERE run_uuid IS NOT NULL",
      """
      CREATE TABLE IF NOT EXISTS #{rec} (
        uuid #{uuid},
        collection varchar(100) NOT NULL,
        key varchar(300) NOT NULL,
        data jsonb NOT NULL DEFAULT '{}'::jsonb,
        workflow_uuid uuid REFERENCES #{wf}(uuid) ON DELETE SET NULL,
        run_uuid uuid REFERENCES #{runs}(uuid) ON DELETE SET NULL,
        inserted_at timestamp(0) without time zone NOT NULL DEFAULT now(),
        updated_at timestamp(0) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_automation_records_key_index ON #{rec} (collection, key)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_automation_records_workflow_index ON #{rec} (workflow_uuid) WHERE workflow_uuid IS NOT NULL",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_automation_records_run_index ON #{rec} (run_uuid) WHERE run_uuid IS NOT NULL"
    ]
  end

  # ── version marker ──────────────────────────────────────────────────

  defp q(table, prefix), do: Helpers.qualify_table(table, prefix)

  defp record_version(_prefix, 0), do: :ok

  defp record_version(prefix, version),
    do: execute("COMMENT ON TABLE #{q(@version_table, prefix)} IS '#{version}'")

  defp with_defaults(opts, version) do
    opts = Enum.into(opts, %{prefix: @default_prefix, version: version})
    Map.put(opts, :escaped_prefix, String.replace(opts.prefix, "'", "''"))
  end

  defp read_version(repo, escaped_prefix) do
    query = """
    SELECT c.oid IS NOT NULL, pg_catalog.obj_description(c.oid, 'pg_class')
    FROM pg_namespace n
    LEFT JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = '#{@version_table}'
    WHERE n.nspname = '#{escaped_prefix}'
    """

    case repo.query(query, [], log: false) do
      {:ok, %{rows: [[true, comment]]}} ->
        case Integer.parse(String.trim(comment || "")) do
          {version, ""} -> version
          _ -> 1
        end

      _ ->
        0
    end
  end
end
