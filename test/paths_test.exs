defmodule PhoenixKitAutomation.PathsTest do
  use ExUnit.Case, async: true

  alias PhoenixKitAutomation.Paths

  test "a path takes a record or its uuid, and escapes what it carries" do
    assert Paths.workflow(%{uuid: "u"}) == Paths.workflow("u")
    assert Paths.run(%{uuid: "u"}) == Paths.run("u")
    assert Paths.runs(%{}) == Paths.runs()
    assert Paths.runs(%{"workflow" => "u"}) == Paths.runs() <> "?workflow=u"
    assert Paths.records("a&b c") == Paths.records() <> "?c=a%26b+c"
    assert String.starts_with?(Paths.live(), Paths.index())
  end

  test "every page's address is written in Paths only" do
    offenders =
      for path <- Path.wildcard("lib/**/*.ex"),
          path != "lib/phoenix_kit_automation/paths.ex",
          File.read!(path) =~ ~r/Routes\.path\(/,
          do: path

    assert offenders == []
  end
end
