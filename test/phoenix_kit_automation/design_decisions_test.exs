defmodule PhoenixKitAutomation.DesignDecisionsTest do
  use PhoenixKitAutomation.LiveCase, async: false

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAutomation.{Engine, Workflows}

  @manual "automation.manual"

  defp path(rest), do: Routes.path("/admin/automation" <> rest)

  defp line do
    graph([{"s", @manual, %{}}, {"d", "test.double", %{}}], [{"s", "out", "d"}])
  end

  describe "json_safe" do
    test "turns a port into text, so a run holding one can be stored" do
      port = Port.open({:spawn, "cat"}, [:binary])

      try do
        assert Engine.json_safe(%{"p" => port}) == %{"p" => "<port>"}
        assert is_binary(JSON.encode!(Engine.json_safe(%{"p" => port})))
      after
        Port.close(port)
      end
    end
  end
end
