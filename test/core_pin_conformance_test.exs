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

  # "The core floor is what the code may use" holds only while the suite runs on
  # it: on a newer core a call into a newer API passes here and crashes a host
  # that runs the floor.
  test "mix.lock holds core at the floor of the requirement" do
    unless System.get_env("PHOENIX_KIT_PATH") do
      [_, floor] = Regex.run(~r/>=\s*(\d+\.\d+\.\d+)/, File.read!("mix.exs"))
      {lock, _} = Code.eval_file("mix.lock")

      assert lock |> Map.fetch!(:phoenix_kit) |> elem(2) == floor,
             "re-pin it with `PHOENIX_KIT_FLOOR=1 mix deps.get`"
    end
  end

  test "the module reports the package's version" do
    assert PhoenixKitAutomation.version() == Mix.Project.config()[:version]
  end

  # Read from the file: PHOENIX_KIT_PATH and PHOENIX_KIT_FLOOR rewrite the
  # resolved one. A committed `path:` dependency leaves nothing to find.
  defp core_requirement do
    case Regex.run(~r/:phoenix_kit,\s*"([^"]+)"/, File.read!("mix.exs")) do
      [_, requirement] -> requirement
      _ -> flunk("mix.exs has no version requirement for :phoenix_kit (a path dependency?)")
    end
  end
end
