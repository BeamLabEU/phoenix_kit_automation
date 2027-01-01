defmodule PhoenixKitAutomation.MixProject do
  use Mix.Project

  @version "0.2.0"
  @source_url "https://github.com/BeamLabEU/phoenix_kit_automation"

  def project do
    [
      app: :phoenix_kit_automation,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      description:
        "Workflows for PhoenixKit: nodes from any module wired on a canvas, run durably on Oban, watched live, paused, stepped and inspected.",
      package: package(),
      dialyzer: [plt_add_apps: [:phoenix_kit, :mix], ignore_warnings: ".dialyzer_ignore.exs"],
      # Line numbers would mark every catalogue stale whenever a line moves.
      gettext: [write_reference_line_numbers: false],
      name: "PhoenixKitAutomation",
      source_url: @source_url,
      docs: docs()
    ]
  end

  # `:phoenix_kit` must be listed: PhoenixKit.ModuleDiscovery only scans
  # applications whose .app file names it.
  def application do
    [extra_applications: [:logger, :gettext, :phoenix_kit]]
  end

  # The test repo is compiled only in :test, so the aliases that name it run there.
  def cli do
    [preferred_envs: ["test.setup": :test, "test.reset": :test]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp aliases do
    [
      quality: ["format", "credo --strict", "dialyzer"],
      "quality.ci": ["format --check-formatted", "credo --strict", "dialyzer"],
      precommit: [
        "compile --force --warnings-as-errors",
        "deps.unlock --check-unused",
        # Scan for retired Hex deps. Run via `cmd` so Hex bootstraps in a fresh
        # process: the hex.* archive tasks aren't resolvable via Mix.Task.run
        # inside an alias.
        "cmd mix hex.audit",
        # A text changed in code must reach every catalogue. Before
        # `quality.ci`, whose dialyzer would stop the alias first.
        "cmd mix gettext.extract --check-up-to-date",
        "quality.ci",
        # `mix hex.publish` builds the docs: a broken reference fails here,
        # not in the middle of a release.
        "docs --warnings-as-errors"
      ],
      "test.setup": ["ecto.create --quiet -r PhoenixKitAutomation.Test.Repo"],
      "test.reset": ["ecto.drop --quiet -r PhoenixKitAutomation.Test.Repo", "test.setup"]
    ]
  end

  # PhoenixKit and the canvas resolve from Hex by default; export
  # PHOENIX_KIT_PATH=../phoenix_kit / PHOENIX_LIVE_FLOW_PATH=../phoenix_live_flow
  # to work against local checkouts.
  #
  # mix.lock holds core at the floor of its requirement, so the suite proves the
  # code against the oldest core it admits. A plain `mix deps.update --all` moves
  # it off; PHOENIX_KIT_FLOOR=1 asks for exactly the floor instead
  # (test/core_pin_conformance_test.exs fails on a lock that is off it).
  defp pk_dep(app, requirement, opts \\ []) do
    prefix = String.upcase(Atom.to_string(app))

    requirement =
      if System.get_env(prefix <> "_FLOOR"), do: floor_of(requirement), else: requirement

    case System.get_env(prefix <> "_PATH") do
      nil when opts == [] -> {app, requirement}
      nil -> {app, requirement, opts}
      path -> {app, [path: path, override: true] ++ opts}
    end
  end

  defp floor_of(requirement) do
    case Regex.run(~r/>=\s*(\d+\.\d+\.\d+)/, requirement) do
      [_match, floor] -> "== " <> floor
      nil -> requirement
    end
  end

  defp deps do
    [
      pk_dep(:phoenix_kit, ">= 3.15.0 and < 4.0.0"),
      pk_dep(:phoenix_live_flow, "~> 0.1"),
      {:phoenix_live_view, "~> 1.1"},
      {:oban, "~> 2.20"},
      {:req, "~> 0.5"},
      # The module's own catalogues (`PhoenixKitAutomation.Gettext`).
      {:gettext, "~> 1.0"},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:lazy_html, ">= 0.1.0", only: :test}
    ]
  end

  defp docs do
    [
      main: "readme",
      # Tags in this repo are bare version numbers (`0.1.0`).
      source_ref: @version,
      source_url: @source_url,
      extras: ["README.md", "CHANGELOG.md", "LICENSE"],
      groups_for_modules: [
        Schemas: ~r/^PhoenixKitAutomation\.Schemas\./,
        Workers: ~r/^PhoenixKitAutomation\.Workers\./,
        Web: ~r/^PhoenixKitAutomation\.Web\./
      ]
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "https://hexdocs.pm/phoenix_kit_automation/changelog.html"
      },
      files: ~w(lib priv .formatter.exs mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end
end
