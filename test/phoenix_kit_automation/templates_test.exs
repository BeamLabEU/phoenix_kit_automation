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

  test "the graphs are valid and point their AI nodes at an endpoint of the right kind" do
    for key <- ["instagram_judging", "indexing"] do
      g = Templates.graph(key, %{chat: "ep-1", embedding: "emb-1"})
      assert {:ok, _} = Graph.validate(g, registry: full())

      for %{"type" => "ai." <> _ = type} = n <- g["nodes"] do
        assert n["settings"]["endpoint"] == if(type == "ai.embed", do: "emb-1", else: "ep-1")
      end
    end
  end

  test "the indexing template embeds the description alone, normalized" do
    g = Templates.graph("indexing", %{chat: "ep-1", embedding: "emb-1"})
    assert [%{"settings" => settings}] = Enum.filter(g["nodes"], &(&1["type"] == "ai.embed"))
    assert settings["text"] == "{{ description.description }}"
    assert settings["normalize"] == true
    assert settings["role"] == "document"
  end

  test "an embedding node is left empty when there is no embedding endpoint" do
    g = Templates.graph("indexing", %{chat: "ep-1", embedding: nil})
    embed = Enum.find(g["nodes"], &(&1["type"] == "ai.embed"))
    refute Map.has_key?(embed["settings"], "endpoint")
  end
end
