defmodule PhoenixKitAutomation.EditingTest do
  use ExUnit.Case, async: true

  alias PhoenixKitAutomation.{Editing, Graph, Node}
  alias PhoenixKitAutomation.Web.{Display, Fields}

  defp spec(key, extra \\ %{}) do
    {:ok, s} =
      Node.from_map(
        Map.merge(
          %{
            key: key,
            name: "Double",
            run: fn i, _, _ -> {:ok, i} end,
            settings: [%{key: "field", label: "Field", type: :string, default: "n"}]
          },
          extra
        )
      )

    s
  end

  defp reg do
    %{
      "test.double" => spec("test.double"),
      "automation.manual" =>
        spec("automation.manual", %{name: "Start", kind: :trigger, inputs: []})
    }
  end

  test "add_node gives unique ids, names and default settings" do
    {:ok, g, a} = Editing.add_node(Graph.empty(), reg()["test.double"], 10, 20)
    {:ok, g, b} = Editing.add_node(g, reg()["test.double"], 10, 20)
    refute a == b
    assert Enum.map(g["nodes"], & &1["name"]) == ["Double", "Double 2"]
    assert Graph.node(g, a)["settings"] == %{"field" => "n"}
  end

  test "connect refuses loops, self-links, duplicates and links into a trigger" do
    {:ok, g, t} = Editing.add_node(Graph.empty(), reg()["automation.manual"], 0, 0)
    {:ok, g, a} = Editing.add_node(g, reg()["test.double"], 0, 0)
    {:ok, g, b} = Editing.add_node(g, reg()["test.double"], 0, 0)
    {:ok, g} = Editing.connect(g, t, "out", a, "in", reg())
    {:ok, g} = Editing.connect(g, a, "out", b, "in", reg())
    assert {:error, _} = Editing.connect(g, b, "out", a, "in", reg())
    assert {:error, _} = Editing.connect(g, a, "out", a, "in", reg())
    assert {:error, _} = Editing.connect(g, a, "out", b, "in", reg())
    assert {:error, _} = Editing.connect(g, b, "out", t, "in", reg())
  end

  test "delete removes a node and its connections; paste copies with the edges between" do
    {:ok, g, a} = Editing.add_node(Graph.empty(), reg()["test.double"], 0, 0)
    {:ok, g, b} = Editing.add_node(g, reg()["test.double"], 300, 0)
    {:ok, g} = Editing.connect(g, a, "out", b, "in", reg())

    copied =
      Enum.map(
        g["nodes"],
        &%{"id" => &1["id"], "x" => &1["position"]["x"], "y" => &1["position"]["y"]}
      )

    {:ok, g2, ids} = Editing.paste(g, copied, g["edges"], 1000, 1000)
    assert length(ids) == 2
    assert length(g2["nodes"]) == 4
    assert length(g2["edges"]) == 2
    assert Enum.any?(g2["nodes"], &(&1["position"] == %{"x" => 1300, "y" => 1000}))

    {:ok, g3} = Editing.delete(g2, [a], [])
    assert length(g3["nodes"]) == 3
    assert length(g3["edges"]) == 1
  end

  test "layout places a node right of its source" do
    {:ok, g, a} = Editing.add_node(Graph.empty(), reg()["test.double"], 500, 500)
    {:ok, g, b} = Editing.add_node(g, reg()["test.double"], 0, 0)
    {:ok, g} = Editing.connect(g, a, "out", b, "in", reg())
    {:ok, g} = Editing.layout(g)
    assert Graph.node(g, a)["position"]["x"] < Graph.node(g, b)["position"]["x"]
  end

  test "the form's values are typed by their fields; bad JSON keeps the old value" do
    fields = [
      %{key: "n", type: :integer},
      %{key: "on", type: :boolean},
      %{key: "tags", type: :list},
      %{key: "j", type: :json},
      %{key: "rules", type: :conditions},
      %{key: "kv", type: :keyvalue}
    ]

    params = %{
      "n" => "12",
      "on" => "true",
      "tags" => "a\n b \n\n",
      "j" => "{oops",
      "rules" => %{
        "1" => %{"path" => "y", "op" => "eq", "value" => "2"},
        "0" => %{"path" => "x", "op" => "gt", "value" => "1"}
      },
      "kv" => "a = {{ b }}\nnot a pair"
    }

    {settings, errors} = Fields.parse(params, fields, %{"j" => %{"keep" => 1}})
    assert settings["n"] == 12
    assert settings["on"] == true
    assert settings["tags"] == ["a", "b"]
    assert settings["j"] == %{"keep" => 1}
    assert {"{oops", _} = errors["j"]
    assert Enum.map(settings["rules"], & &1["path"]) == ["x", "y"]
    # A line that isn't key = value is an error, not silently dropped.
    assert settings["kv"] == nil
    assert {_, "Each line is key = value" <> _} = errors["kv"]

    {ok, _} =
      Fields.parse(
        %{"kv" => "a = {{ b }}\n\n", "x" => ".5"},
        [%{key: "kv", type: :keyvalue}, %{key: "x", type: :number}],
        %{}
      )

    assert ok["kv"] == [%{"key" => "a", "value" => "{{ b }}"}]
    assert ok["x"] == 0.5
  end

  test "the overlay shows the worst state of a node's steps and a loop's count" do
    g = %{
      "nodes" => [%{"id" => "a", "type" => "x"}, %{"id" => "b", "type" => "x"}],
      "edges" => [
        %{"id" => "e", "from" => "a", "from_port" => "out", "to" => "b", "to_port" => "in"}
      ]
    }

    steps = [
      %{node_id: "a", occurrence: "", status: "succeeded", ports: ["out"]},
      %{node_id: "b", occurrence: "0", status: "succeeded", ports: ["out"]},
      %{node_id: "b", occurrence: "1", status: "running", ports: []}
    ]

    o = Display.overlay(g, steps)
    assert o.status == %{"a" => "succeeded", "b" => "running"}
    assert o.badges == %{"b" => "1/2"}
    assert o.edges == %{"e" => "flow"}
  end
end
