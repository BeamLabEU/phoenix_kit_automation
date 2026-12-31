defmodule PhoenixKitAutomation.ConventionsTest do
  @moduledoc """
  Rules shared by every PhoenixKit module that nothing else here would notice
  being broken: they fail in a host, not in this repo.
  """
  use ExUnit.Case, async: true

  # Without it the queries miss a host installed under a named schema.
  test "every table-backed schema uses PhoenixKit.SchemaPrefix" do
    offenders =
      for {path, source} <- sources(),
          source =~ ~s(schema "phoenix_kit),
          not (source =~ "use PhoenixKit.SchemaPrefix"),
          do: path

    assert offenders == []
  end

  # A host may allow inline code by nonce only, and no nonce covers an attribute.
  test "no page has an inline <script>, <style> or event handler" do
    offenders =
      for {path, source} <- sources(),
          source =~ ~r/<(script|style)\b/ or source =~ ~r/\son(?!ly=)[a-z]+=["'{]/,
          do: path

    assert offenders == []
  end

  # They match nothing in daisyUI 5: a label written with one is just dimmed.
  test "no daisyUI 4 class is used" do
    offenders =
      for {path, source} <- sources(),
          source =~
            ~r/\b(form-control|label-text|(input|select|textarea|file-input|tabs)-bordered)\b/,
          do: path

    assert offenders == []
  end

  # Oban's default states include `suspended`, which an Oban schema older than
  # version 14 does not have. The insert raises there, and cron inserts a
  # minute's jobs in one transaction: every other job of that minute goes too.
  test "every unique worker names its states, without suspended" do
    {:ok, modules} = :application.get_key(:phoenix_kit_automation, :modules)

    # `<-` and not `=`: a `for` drops the line whose `=` gives nil.
    unique =
      for module <- modules,
          Code.ensure_loaded?(module),
          function_exported?(module, :__opts__, 0),
          unique <- [module.__opts__()[:unique]],
          unique != nil,
          do: {module, unique[:states]}

    # Tick and Poll: without them the scan would say nothing.
    assert length(unique) >= 2

    offenders =
      for {module, states} <- unique,
          not is_list(states) or :suspended in states,
          do: module

    assert offenders == []
  end

  defp sources, do: for(path <- Path.wildcard("lib/**/*.ex"), do: {path, File.read!(path)})
end
