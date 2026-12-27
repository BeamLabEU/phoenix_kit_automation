defmodule PhoenixKitAutomation.CorePinConformanceTest do
  @moduledoc """
  Guards the `:phoenix_kit` requirement against being narrowed to one core minor.

  A three-segment `~> 3.14.1` means `>= 3.14.1 and < 3.15.0`: the next core minor
  would break `mix deps.get` for every host, and nothing else here would notice.
  """
  use ExUnit.Case, async: true

  test "the requirement admits every core 3.x from the floor up, and nothing else" do
    requirement = core_requirement()

    for version <- ["3.14.1", "3.14.2", "3.15.0", "3.99.9"],
        do: assert(Version.match?(version, requirement), "#{requirement} rejects #{version}")

    for version <- ["2.99.4", "3.13.0", "3.14.0", "4.0.0"],
        do: refute(Version.match?(version, requirement), "#{requirement} admits #{version}")
  end

  test "the module reports the package's version" do
    assert PhoenixKitAutomation.version() == Mix.Project.config()[:version]
  end

  # A local checkout (`PHOENIX_KIT_PATH`) has no requirement to check.
  defp core_requirement do
    Mix.Project.config()
    |> Keyword.fetch!(:deps)
    |> Enum.find_value(fn
      {:phoenix_kit, requirement} when is_binary(requirement) -> requirement
      _ -> nil
    end) || flunk("mix.exs has no version requirement for :phoenix_kit (a path override?)")
  end
end
