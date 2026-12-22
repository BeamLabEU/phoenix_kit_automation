defmodule PhoenixKitAutomation.Web.DisplayTest do
  use ExUnit.Case, async: true

  alias PhoenixKitAutomation.Web.Display

  @names %{"a" => "Alpha", "b" => "Beta"}

  test "placeholders read by node name, plumbing segments left out" do
    assert Display.readable("{{ a.json.title }} and {{ caption }}", @names) ==
             "‹Alpha › title› and ‹caption›"

    assert Display.readable("{{ json }}", @names) == "‹item›"
    assert Display.readable("{{ }}", @names) == "‹item›"
  end

  test "an or filter reads as or; other filters are left out" do
    assert Display.readable("{{ a | or: b }}", @names) == "‹Alpha› or ‹Beta›"
    assert Display.readable("{{ a.x | upcase }}", @names) == "‹Alpha › x›"
  end

  test "a node id wins over another node's output key; unnamed nodes read by type" do
    graph = %{
      "nodes" => [
        %{"id" => "a", "type" => "automation.set", "settings" => %{}},
        %{
          "id" => "b",
          "name" => "Beta",
          "type" => "automation.set",
          "settings" => %{"output_key" => "a"}
        },
        %{
          "id" => "c",
          "name" => "C",
          "type" => "automation.http",
          "settings" => %{"url" => "https://x.test/{{ a.v }}", "method" => %{}}
        }
      ],
      "edges" => []
    }

    reg = %{
      "automation.set" => %PhoenixKitAutomation.Node{key: "automation.set", name: "Set fields"},
      "automation.http" => %PhoenixKitAutomation.Node{
        key: "automation.http",
        name: "HTTP request"
      }
    }

    c = Display.graph(graph, reg).nodes |> Enum.find(&(&1.id == "c"))
    assert c.subtitle == "GET https://x.test/‹Set fields › v›"
  end
end
