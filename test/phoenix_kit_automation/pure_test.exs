defmodule PhoenixKitAutomation.PureTest do
  use ExUnit.Case, async: true

  alias PhoenixKitAutomation.{Condition, Graph, Node, Template}

  describe "Template" do
    test "a lone placeholder keeps the type; in text it is written out" do
      item = %{"tags" => ["a", "b"], "n" => 3, "post" => %{"caption" => "Hi"}}
      scope = Template.scope(item)
      assert Template.render("{{ tags }}", scope) == ["a", "b"]
      assert Template.render("{{ item.n }}", scope) == 3
      assert Template.render("n={{ n }} {{ post.caption }}", scope) == "n=3 Hi"
      assert Template.render("{{ tags.1 }}", scope) == "b"
      assert Template.render("{{ tags.-1 }}", scope) == "b"
      assert Template.render("{{ missing }}!", scope) == "!"
      assert Template.render("{{ missing | default: \"none\" }}", scope) == "none"
      assert Template.render("{{ poster | or: file }}", %{"file" => "f1"}) == "f1"

      assert Template.render("{{ poster | or: file }}", %{"poster" => "p1", "file" => "f1"}) ==
               "p1"

      assert Template.render("{{ tags | join: \", \" }}", scope) == "a, b"
      assert Template.render("{{ tags | length }}", scope) == 2
      assert Template.render("{{ post | json }}", scope) == ~s({"caption":"Hi"})
      assert Template.render(%{"x" => ["{{ n }}"]}, scope) == %{"x" => [3]}
    end
  end

  describe "Condition" do
    test "numbers compare strictly; nil never passes" do
      scope = %{"score" => 7, "s" => "8.5", "none" => nil}
      assert Condition.match?([%{"path" => "score", "op" => "gte", "value" => "7"}], "all", scope)
      assert Condition.match?([%{"path" => "s", "op" => "gt", "value" => 8}], "all", scope)
      refute Condition.match?([%{"path" => "none", "op" => "gte", "value" => 7}], "all", scope)
      refute Condition.match?([%{"path" => "nope", "op" => "lt", "value" => 7}], "all", scope)

      refute Condition.match?(
               [%{"path" => "score", "op" => "gt", "value" => "abc"}],
               "all",
               scope
             )

      assert Condition.match?([%{"path" => "none", "op" => "empty"}], "all", scope)
    end

    test "text, lists, any/all" do
      scope = %{"tags" => ["cat", "dog"], "t" => "Hello world"}

      assert Condition.match?(
               [%{"path" => "tags", "op" => "contains", "value" => "dog"}],
               "all",
               scope
             )

      assert Condition.match?(
               [%{"path" => "t", "op" => "contains", "value" => "world"}],
               "all",
               scope
             )

      assert Condition.match?(
               [%{"path" => "t", "op" => "in", "value" => "a, Hello world"}],
               "all",
               scope
             )

      rules = [
        %{"path" => "t", "op" => "eq", "value" => "x"},
        %{"path" => "t", "op" => "starts_with", "value" => "Hell"}
      ]

      assert Condition.match?(rules, "any", scope)
      refute Condition.match?(rules, "all", scope)
    end
  end

  describe "Graph" do
    setup do
      {:ok, registry: PhoenixKitAutomation.Registry.all()}
    end

    defp g(nodes, edges), do: PhoenixKitAutomation.DataCase.graph(nodes, edges)

    test "a loop, a missing trigger and a stray Collect are refused", %{registry: reg} do
      cyc =
        g(
          [{"s", "automation.manual", %{}}, {"a", "test.double", %{}}, {"b", "test.double", %{}}],
          [{"s", "out", "a"}, {"a", "out", "b"}, {"b", "out", "a"}]
        )

      assert {:error, [{_, msg}]} = Graph.validate(cyc, registry: reg)
      assert msg =~ "loop"

      assert {:error, [{nil, msg}]} =
               Graph.validate(g([{"a", "test.double", %{}}], []), registry: reg)

      assert msg =~ "trigger"

      stray =
        g([{"s", "automation.manual", %{}}, {"c", "automation.collect", %{}}], [{"s", "out", "c"}])

      assert {:error, [{"c", _}]} = Graph.validate(stray, registry: reg)
    end

    test "mixing items from inside and outside a loop is refused", %{registry: reg} do
      mixed =
        g(
          [
            {"s", "automation.manual", %{}},
            {"each", "automation.for_each", %{"list" => "{{ l }}"}},
            {"m", "automation.merge", %{}}
          ],
          [{"s", "out", "each"}, {"each", "item", "m"}, {"s", "out", "m"}]
        )

      assert {:error, [{"m", msg}]} = Graph.validate(mixed, registry: reg)
      assert msg =~ "mixes"
    end

    test "strict validation wants required settings", %{registry: reg} do
      graph =
        g([{"s", "automation.manual", %{}}, {"sw", "automation.switch", %{}}], [
          {"s", "out", "sw"}
        ])

      assert {:ok, _} = Graph.validate(graph, registry: reg)
      assert {:error, [{"sw", msg}]} = Graph.validate(graph, registry: reg, strict: true)
      assert msg =~ "Value"
    end
  end

  test "Node.from_map refuses a node without a run function or with a bad key" do
    assert {:error, {:no_run, "x.y"}} = Node.from_map(%{key: "x.y", name: "Y"})
    assert {:error, {:bad_key, "Bad"}} = Node.from_map(%{key: "Bad", name: "Y", run: {M, :f}})

    assert {:ok, %Node{inputs: [], kind: :trigger}} =
             Node.from_map(%{key: "x.t", name: "T", kind: :trigger})
  end
end
