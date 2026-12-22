import Config

config :phoenix_kit_automation, ecto_repos: [PhoenixKitAutomation.Test.Repo]

pg_test_db =
  case System.get_env("PGDATABASE") do
    value when is_binary(value) and value != "" -> String.trim(value)
    _ -> "phoenix_kit_automation_test#{System.get_env("MIX_TEST_PARTITION")}"
  end

config :phoenix_kit_automation, PhoenixKitAutomation.Test.Repo,
  username: System.get_env("PGUSER", "postgres"),
  password: System.get_env("PGPASSWORD", "postgres"),
  hostname: System.get_env("PGHOST", "localhost"),
  port: String.to_integer(System.get_env("PGPORT", "5432")),
  database: pg_test_db,
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: String.to_integer(System.get_env("PGPOOL", "10")),
  prepare: :unnamed

config :phoenix_kit, repo: PhoenixKitAutomation.Test.Repo

config :phoenix_kit_automation, Oban, testing: :manual, repo: PhoenixKitAutomation.Test.Repo

config :phoenix_kit_automation, PhoenixKitAutomation.Test.Endpoint,
  secret_key_base: String.duplicate("t", 64),
  live_view: [signing_salt: "automation-test-salt"],
  pubsub_server: PhoenixKitAutomation.Test.PubSub,
  server: false,
  url: [host: "localhost"]

config :phoenix, :json_library, Jason
config :logger, level: :warning
