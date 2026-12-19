defmodule PhoenixKitAutomation.Templates do
  @moduledoc """
  Ready-made workflows to start from. A template is a graph with a name and
  a description; it is offered only when every node type it uses is in the
  registry (the AI module and the Instagram module provide theirs), and its
  AI nodes get the first enabled AI endpoint, if there is one. Everything
  stays editable once created.

    * `instagram_judging` — new Instagram media → judge (eight photography
      criteria) → a clear pass is kept as a BANK candidate, a borderline one
      asks a person, the rest are kept as rejected.
    * `indexing` — new Instagram media → describe (JSON) → tags → read
      text → embed the description and caption → one index record per
      media item, the shape of ai.theagents.club's nightly indexing.
  """

  alias PhoenixKitAutomation.Registry

  @doc "The templates usable here: `[%{key, name, description, available, missing}]`."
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
      |> Map.merge(%{available: missing == [], missing: missing})
    end)
  end

  @doc "A template's graph, its AI nodes pointed at `endpoint` (a uuid) when given."
  def graph(key, endpoint \\ default_endpoint()) do
    case Enum.find(templates(), &(&1.key == key)) do
      nil -> nil
      t -> fill_endpoint(t.graph, endpoint)
    end
  end

  def get(key), do: Enum.find(templates(), &(&1.key == key))

  defp fill_endpoint(graph, nil), do: graph

  defp fill_endpoint(graph, endpoint) do
    Map.update!(graph, "nodes", fn nodes ->
      Enum.map(nodes, fn
        %{"type" => "ai." <> _} = n -> put_in(n, ["settings", "endpoint"], endpoint)
        n -> n
      end)
    end)
  end

  defp default_endpoint do
    # The AI module is optional here: called through a variable, no compile-time link.
    ai = Module.concat(["PhoenixKitAI"])

    if Code.ensure_loaded?(ai) and function_exported?(ai, :list_endpoints, 1) do
      case apply(ai, :list_endpoints, [[enabled: true, page: 1, page_size: 1]]) do
        {[e | _], _} -> e.uuid
        _ -> nil
      end
    end
  rescue
    _ -> nil
  end

  # ── the templates ────────────────────────────────────────────────────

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
      name: "Instagram judging",
      description:
        "Rates each new Instagram picture on eight photography criteria. A clear pass becomes a BANK candidate, a borderline one waits for a person, the rest are kept as rejected.",
      graph: %{
        "nodes" => [
          node("new_media", "instagram.new_media", "New Instagram media", 0, 120, %{
            "start" => "new",
            "kinds" => "any",
            "batch" => 20
          }),
          node("judge", "ai.judge", "Judge the picture", 300, 120, %{
            "image" => @image,
            "text" => "Caption: {{ caption }}",
            "preset" => "photography",
            "instructions" =>
              "Judge it for THE BANK, a curated collection of beautiful, artistic photography: beauty, artistic value and photographic craft.",
            "reasons" => true,
            "output_key" => "judgement"
          }),
          node("clear_pass", "automation.if", "Clear pass?", 600, 120, %{
            "rules" => [%{"path" => "judgement.normalized", "op" => "gte", "value" => "0.7"}],
            "mode" => "all"
          }),
          node("borderline", "automation.if", "Borderline?", 900, 260, %{
            "rules" => [%{"path" => "judgement.normalized", "op" => "gte", "value" => "0.5"}],
            "mode" => "all"
          }),
          node("ask", "automation.approval", "Ask a person", 1200, 260, %{
            "question" =>
              "Borderline ({{ judgement.total }}/{{ judgement.max }}): {{ judgement.summary }} — send it to THE BANK?"
          }),
          node("candidate", "automation.save_record", "BANK candidate", 1500, 60, %{
            "collection" => "bank_candidates",
            "key" => "{{ media_uuid }}",
            "data" => "{{ item }}"
          }),
          node("rejected", "automation.save_record", "Rejected", 1500, 400, %{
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
      name: "Indexing pipeline",
      description:
        "Indexes each new Instagram picture for search: a structured description, tags, the text in the image and an embedding, kept as one index record per media item (a video is read from its poster frame).",
      graph: %{
        "nodes" => [
          node("new_media", "instagram.new_media", "New Instagram media", 0, 120, %{
            "start" => "new",
            "kinds" => "any",
            "batch" => 20
          }),
          node("describe", "ai.describe", "Describe", 300, 120, %{
            "image" => @image,
            "prompt" =>
              "Describe this photograph for a search index. The caption, for context only: {{ caption }}",
            "schema" => describe_schema(),
            "output_key" => "description"
          }),
          node("tags", "ai.tags", "Tags", 600, 120, %{
            "image" => @image,
            "count" => 25,
            "output_key" => "tags"
          }),
          node("read_text", "ai.read_text", "Read text", 900, 120, %{
            "image" => @image,
            "output_key" => "text_in_image"
          }),
          node("embed", "ai.embed", "Embed", 1200, 120, %{
            "text" => "{{ description.json.description }}\n{{ caption }}",
            "role" => "document",
            "output_key" => "embedding"
          }),
          node("save", "automation.save_record", "Save to the index", 1500, 120, %{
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
