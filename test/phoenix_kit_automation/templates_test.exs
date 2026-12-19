defmodule PhoenixKitAutomation.TemplatesTest do
  use ExUnit.Case, async: true

  alias PhoenixKitAutomation.{Graph, Node, Templates}

  # A registry with every type the templates use, as the AI and Instagram
  # modules provide them.
  defp registry(types) do
    Map.new(types, fn {type, kind} ->
      {type,
       %Node{
         key: type,
         name: type,
         kind: kind,
         inputs: if(kind == :trigger, do: [], else: ["in"]),
         outputs: outputs(type),
         settings: []
       }}
    end)
  end

  defp outputs("automation.if"), do: ["true", "false"]
  defp outputs("automation.approval"), do: ["approved", "rejected"]
  defp outputs(_), do: ["out"]

  defp full do
    registry([
      {"instagram.new_media", :trigger},
      {"ai.judge", :action},
      {"ai.describe", :action},
      {"ai.tags", :action},
      {"ai.read_text", :action},
      {"ai.embed", :action},
      {"automation.if", :logic},
      {"automation.approval", :logic},
      {"automation.save_record", :action}
    ])
  end

  test "both templates are offered when their nodes exist, and say what is missing otherwise" do
    assert [%{key: "instagram_judging", available: true}, %{key: "indexing", available: true}] =
             Templates.list(full())

    reg = Map.delete(full(), "instagram.new_media")
    assert Enum.all?(Templates.list(reg), &(&1.missing == ["instagram.new_media"]))
  end

  test "the graphs are valid and point their AI nodes at the endpoint" do
    for key <- ["instagram_judging", "indexing"] do
      g = Templates.graph(key, "ep-1")
      assert {:ok, _} = Graph.validate(g, registry: full())

      assert g["nodes"]
             |> Enum.filter(&String.starts_with?(&1["type"], "ai."))
             |> Enum.all?(&(&1["settings"]["endpoint"] == "ep-1"))
    end
  end
end
