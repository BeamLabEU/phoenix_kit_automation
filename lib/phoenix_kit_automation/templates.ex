defmodule PhoenixKitAutomation.Templates do
  @moduledoc """
  Ready-made workflows to start from. A template is a graph with a name and
  a description; it is offered only when every node type it uses is in the
  registry (the AI module and the Instagram module provide theirs), and its
  AI nodes get the first enabled AI endpoint of the kind they need (an
  embedding one for embedding nodes), if there is one. Everything
  stays editable once created.

    * `instagram_judging` — new Instagram media → judge (eight photography
      criteria) → a clear pass is kept as a BANK candidate, a borderline one
      asks a person, the rest are kept as rejected.
    * `indexing` — new Instagram media → describe (JSON) → tags → read
      text → embed the description → one index record per
      media item, the shape of ai.theagents.club's nightly indexing.
  """

  use Gettext, backend: PhoenixKitAutomation.Gettext

  alias PhoenixKitAutomation.Registry

  @doc """
  The templates, each with whether it can be used here:
  `[%{key, name, description, available, missing, missing_modules}]`.
  `missing` is the node types not in the registry, `missing_modules` the
  modules that offer them, in words ("Instagram", "AI"), for the page.
  """
  def list(registry \\ nil) do
    reg = registry || Registry.all()

    Enum.map(templates(), fn t ->
      missing =
        t.graph["nodes"]
        |> Enum.map(& &1["type"])
        |> Enum.uniq()
        |> Enum.reject(&Map.has_key?(reg, &1))

      t
      |> Map.take([:key, :name, :description])
      |> Map.merge(%{
        available: missing == [],
        missing: missing,
        missing_modules: missing_modules(missing)
      })
    end)
  end

  # A node type is "<module>.<name>": the module's name in words.
  @module_names %{"ai" => "AI", "instagram" => "Instagram", "automation" => "Automation"}

  defp missing_modules(types) do
    types
    |> Enum.map(fn type ->
      prefix = type |> String.split(".", parts: 2) |> hd()
      Map.get(@module_names, prefix, String.capitalize(prefix))
    end)
    |> Enum.uniq()
  end

  @doc """
  A template's graph, its AI nodes pointed at the first enabled endpoint of
  the kind they need: an embedding endpoint for `ai.embed`, any other for
  the rest (`endpoints` is `%{chat: uuid | nil, embedding: uuid | nil}`).
  """
  def graph(key, endpoints \\ default_endpoints()) do
    case Enum.find(templates(), &(&1.key == key)) do
      nil -> nil
      t -> fill_endpoints(t.graph, endpoints)
    end
  end

  def get(key), do: Enum.find(templates(), &(&1.key == key))

  defp fill_endpoints(graph, endpoint) when is_binary(endpoint),
    do: fill_endpoints(graph, %{chat: endpoint, embedding: nil})

  defp fill_endpoints(graph, endpoints) do
    endpoints = endpoints || %{}

    Map.update!(graph, "nodes", fn nodes ->
      Enum.map(nodes, fn
        %{"type" => "ai.embed"} = n -> put_endpoint(n, endpoints[:embedding])
        %{"type" => "ai." <> _} = n -> put_endpoint(n, endpoints[:chat])
        n -> n
      end)
    end)
  end

  defp put_endpoint(node, nil), do: node
  defp put_endpoint(node, uuid), do: put_in(node, ["settings", "endpoint"], uuid)

  @doc false
  def default_endpoints do
    # The AI module is optional here: called through a variable, no compile-time link.
    ai = Module.concat(["PhoenixKitAI"])
    endpoint = Module.concat(["PhoenixKitAI", "Endpoint"])

    if Code.ensure_loaded?(ai) and function_exported?(ai, :list_endpoints, 1) do
      {all, _} = ai.list_endpoints(enabled: true, page: 1, page_size: 100)
      {embedding, other} = Enum.split_with(all, &(endpoint.kind(&1) == :embedding))
      %{chat: first_uuid(other), embedding: first_uuid(embedding)}
    else
      %{}
    end
  rescue
    _ -> %{}
  end

  defp first_uuid([e | _]), do: e.uuid
  defp first_uuid([]), do: nil

  # ── the templates ────────────────────────────────────────────────────

  # Built on each call: the names, the description and the question are in the
  # caller's language, and what is created from them is the caller's own text.
  # Keys, collections, placeholders and the AI instructions are not words for a
  # reader of the page and stay as written.
  defp templates, do: [instagram_judging(), indexing()]

  defp node(id, type, name, x, y, settings),
    do: %{
      "id" => id,
      "type" => type,
      "name" => name,
      "settings" => settings,
      "position" => %{"x" => x, "y" => y}
    }

  defp edge(from, port, to),
    do: %{
      "id" => "e_#{from}_#{port}_#{to}",
      "from" => from,
      "from_port" => port,
      "to" => to,
      "to_port" => "in"
    }

  @image "{{ poster_file_uuid | or: file_uuid }}"

  defp instagram_judging do
    %{
      key: "instagram_judging",
      name: gettext("Instagram judging"),
      description:
        gettext(
          "Rates each new Instagram picture on eight photography criteria. A clear pass becomes a BANK candidate, a borderline one waits for a person, the rest are kept as rejected."
        ),
      graph: %{
        "nodes" => [
          node("new_media", "instagram.new_media", gettext("New Instagram media"), 0, 120, %{
            "start" => "new",
            "kinds" => "any",
            "batch" => 20
          }),
          node("judge", "ai.judge", gettext("Judge the picture"), 300, 120, %{
            "image" => @image,
            "text" => "Caption: {{ caption }}",
            "preset" => "photography",
            "instructions" =>
              "Judge it for THE BANK, a curated collection of beautiful, artistic photography: beauty, artistic value and photographic craft.",
            "reasons" => true,
            "output_key" => "judgement"
          }),
          node("clear_pass", "automation.if", gettext("Clear pass?"), 600, 120, %{
            "rules" => [%{"path" => "judgement.normalized", "op" => "gte", "value" => "0.7"}],
            "mode" => "all"
          }),
          node("borderline", "automation.if", gettext("Borderline?"), 900, 260, %{
            "rules" => [%{"path" => "judgement.normalized", "op" => "gte", "value" => "0.5"}],
            "mode" => "all"
          }),
          node("ask", "automation.approval", gettext("Ask a person"), 1200, 260, %{
            "question" =>
              gettext(
                "Borderline ({{ judgement.total }}/{{ judgement.max }}): {{ judgement.summary }} — send it to THE BANK?"
              )
          }),
          node("candidate", "automation.save_record", gettext("BANK candidate"), 1500, 60, %{
            "collection" => "bank_candidates",
            "key" => "{{ media_uuid }}",
            "data" => "{{ item }}"
          }),
          node("rejected", "automation.save_record", gettext("Rejected"), 1500, 400, %{
            "collection" => "rejected",
            "key" => "{{ media_uuid }}",
            "data" => "{{ item }}"
          })
        ],
        "edges" => [
          edge("new_media", "out", "judge"),
          edge("judge", "out", "clear_pass"),
          edge("clear_pass", "true", "candidate"),
          edge("clear_pass", "false", "borderline"),
          edge("borderline", "true", "ask"),
          edge("borderline", "false", "rejected"),
          edge("ask", "approved", "candidate"),
          edge("ask", "rejected", "rejected")
        ]
      }
    }
  end

  defp indexing do
    %{
      key: "indexing",
      name: gettext("Indexing pipeline"),
      description:
        gettext(
          "Indexes each new Instagram picture for search: a structured description, tags, the text in the image and an embedding, kept as one index record per media item (a video is read from its poster frame)."
        ),
      graph: %{
        "nodes" => [
          node("new_media", "instagram.new_media", gettext("New Instagram media"), 0, 120, %{
            "start" => "new",
            "kinds" => "any",
            "batch" => 20
          }),
          node("describe", "ai.describe", gettext("Describe"), 300, 120, %{
            "image" => @image,
            "prompt" =>
              "Describe this photograph for a search index. The caption, for context only: {{ caption }}",
            "format" => "json",
            "schema" => describe_schema(),
            "output_key" => "description"
          }),
          node("tags", "ai.tags", gettext("Tags"), 600, 120, %{
            "image" => @image,
            "count" => 25,
            "output_key" => "tags"
          }),
          node("read_text", "ai.read_text", gettext("Read text"), 900, 120, %{
            "image" => @image,
            "output_key" => "text_in_image"
          }),
          node("embed", "ai.embed", gettext("Embed"), 1200, 120, %{
            # The description alone: a caption's hashtags and promotion
            # pull the vector away from what the picture shows.
            "text" => "{{ description.description }}",
            "role" => "document",
            "normalize" => true,
            "output_key" => "embedding"
          }),
          node("save", "automation.save_record", gettext("Save to the index"), 1500, 120, %{
            "collection" => "index",
            "key" => "{{ media_uuid }}",
            "data" => "{{ item }}"
          })
        ],
        "edges" => [
          edge("new_media", "out", "describe"),
          edge("describe", "out", "tags"),
          edge("tags", "out", "read_text"),
          edge("read_text", "out", "embed"),
          edge("embed", "out", "save")
        ]
      }
    }
  end

  defp describe_schema do
    %{
      "type" => "object",
      "properties" => %{
        "description" => %{
          "type" => "string",
          "description" => "Three to five sentences: what is shown, how it is shot"
        },
        "subjects" => %{"type" => "array", "items" => %{"type" => "string"}},
        "setting" => %{"type" => "string"},
        "mood" => %{"type" => "string"},
        "style" => %{
          "type" => "string",
          "description" => "Photographic style: editorial, street, studio portrait …"
        },
        "colors" => %{"type" => "array", "items" => %{"type" => "string"}},
        "people_count" => %{"type" => "integer"}
      },
      "required" => ["description", "subjects", "setting", "mood", "style"]
    }
  end
end
