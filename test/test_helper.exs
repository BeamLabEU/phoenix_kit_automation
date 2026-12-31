support = Path.expand("support", __DIR__)

for {mod, file} <- [
      {PhoenixKitAutomation.Test.Repo, "test_repo.ex"},
      {PhoenixKitAutomation.Test.SchemaMigration, "schema_migration.ex"},
      {PhoenixKitAutomation.DataCase, "data_case.ex"},
      {PhoenixKitAutomation.Test.Nodes, "test_nodes.ex"},
      {PhoenixKitAutomation.Test.Layouts, "test_layouts.ex"},
      {PhoenixKitAutomation.Test.Hooks, "hooks.ex"},
      {PhoenixKitAutomation.Test.Router, "test_router.ex"},
      {PhoenixKitAutomation.Test.Endpoint, "test_endpoint.ex"},
      {PhoenixKitAutomation.LiveCase, "live_case.ex"}
    ] do
  Code.ensure_loaded?(mod) || Code.require_file(file, support)
end

alias PhoenixKitAutomation.Test.Repo

# A wrong role or a missing database otherwise shows up minutes later as pool
# timeouts that look like flaky tests. There is no unit-only mode.
case PhoenixKit.TestSupport.PostgresPreflight.check(Repo) do
  :ok ->
    :ok

  {:error, _reason, message} ->
    IO.puts(:stderr, "\n" <> message)
    raise "The test database cannot be used (see above). Create it with `mix test.setup`."
end

{:ok, _} = Repo.start_link()
PhoenixKit.Migration.ensure_current(Repo, log: false)

Ecto.Migrator.run(
  Repo,
  [
    {PhoenixKitAutomation.Migrations.current_version() + 20_270_000_000_000,
     PhoenixKitAutomation.Test.SchemaMigration}
  ],
  :up,
  all: true,
  log: false
)

Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)

{:ok, _} = PhoenixKit.PubSub.Manager.start_link([])
{:ok, _} = PhoenixKit.Cache.Registry.start_link()
{:ok, _} = PhoenixKit.Cache.start_link(name: :settings)
{:ok, _} = PhoenixKit.ModuleRegistry.start_link([])
{:ok, _} = Oban.start_link(repo: Repo, testing: :manual, queues: false, plugins: false)

Application.put_env(:phoenix_kit_automation, :node_providers, [PhoenixKitAutomation.Test.Nodes])

:persistent_term.put({PhoenixKit.Config, :url_prefix}, "/")
{:ok, _} = Phoenix.PubSub.Supervisor.start_link(name: PhoenixKitAutomation.Test.PubSub)

unless Process.whereis(PhoenixKit.PubSub),
  do: {:ok, _} = Phoenix.PubSub.Supervisor.start_link(name: PhoenixKit.PubSub)

{:ok, _} = PhoenixKitAutomation.Test.Endpoint.start_link()

# Tests for behaviour that exists in local core but not in the released pin.
# They fail against Hex because the feature isn't there yet, so the default
# run skips them:
#
#     PHOENIX_KIT_PATH=../phoenix_kit mix test --include needs_unreleased_core
#
# Currently: PhoenixKit.Migrations.ModuleChain (the shared migration-version
# reader). Delete each from the tests and this line once the pin catches up.
exclude = [:needs_unreleased_core]

ExUnit.start(capture_log: true, exclude: exclude)
