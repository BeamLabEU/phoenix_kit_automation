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

  defp sources, do: for(path <- Path.wildcard("lib/**/*.ex"), do: {path, File.read!(path)})
end
