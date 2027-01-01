defmodule PhoenixKitAutomation.GettextTest do
  @moduledoc """
  The translation catalogues are complete and well-formed.

  A msgid added to the code reaches every catalogue through
  `mix gettext.extract --merge` with an empty msgstr, and a reworded one comes
  back `fuzzy`; Gettext answers both with English, so the page switches
  language half-way. These tests turn both into a failure, and check each
  translation keeps the source's placeholders (a missing `%{count}` prints
  nothing, a renamed one raises at render) and has the locale's plural forms.
  """
  use ExUnit.Case, async: false

  alias Expo.Message
  alias PhoenixKit.Dashboard.Tab
  alias PhoenixKit.ModuleRegistry
  alias PhoenixKit.Users.Permissions

  @root Path.expand("../priv/gettext", __DIR__)
  @locales ~w(en et ru uk)
  # The source language: an empty msgstr is the msgid itself, as intended.
  @source_locale "en"
  @plurals %{"en" => 2, "et" => 2, "ru" => 3, "uk" => 3}

  defp pot, do: Expo.PO.parse_file!(Path.join(@root, "default.pot"))

  defp po(locale),
    do: Expo.PO.parse_file!(Path.join([@root, locale, "LC_MESSAGES", "default.po"]))

  defp text(iodata), do: IO.iodata_to_binary(iodata)

  defp placeholders(string),
    do:
      ~r/%\{(\w+)\}/
      |> Regex.scan(string, capture: :all_but_first)
      |> List.flatten()
      |> MapSet.new()

  defp nplurals(%Expo.Messages{headers: headers}) do
    [_, n] = Regex.run(~r/nplurals\s*=\s*(\d+)/, Enum.join(headers))
    String.to_integer(n)
  end

  defp translations(%Message.Singular{msgstr: msgstr}), do: [text(msgstr)]

  defp translations(%Message.Plural{msgstr: msgstr}),
    do: msgstr |> Enum.sort() |> Enum.map(fn {_index, value} -> text(value) end)

  defp source_placeholders(%Message.Singular{msgid: id}), do: placeholders(text(id))

  # A plural's forms may each use the plural msgid's placeholders.
  defp source_placeholders(%Message.Plural{msgid: id, msgid_plural: plural}),
    do: MapSet.union(placeholders(text(id)), placeholders(text(plural)))

  test "every language the module supports has a catalogue, and no other" do
    found =
      @root
      |> File.ls!()
      |> Enum.filter(&File.dir?(Path.join(@root, &1)))
      |> Enum.sort()

    assert found == @locales
  end

  for locale <- @locales do
    @locale locale

    test "#{locale}: carries every msgid of the template, and nothing else" do
      keys = fn messages -> messages.messages |> Enum.map(&Message.key/1) |> MapSet.new() end
      template = keys.(pot())
      catalogue = keys.(po(@locale))

      assert MapSet.difference(template, catalogue) == MapSet.new(),
             "run `mix gettext.extract --merge`"

      assert MapSet.difference(catalogue, template) == MapSet.new(),
             "obsolete entries; run `mix gettext.extract --merge`"
    end

    test "#{locale}: no fuzzy entry" do
      fuzzy =
        for message <- po(@locale).messages,
            "fuzzy" in List.flatten(message.flags),
            do: text(message.msgid)

      assert fuzzy == []
    end

    test "#{locale}: plural entries have the language's number of forms" do
      catalogue = po(@locale)
      assert nplurals(catalogue) == @plurals[@locale]

      wrong =
        for %Message.Plural{} = message <- catalogue.messages,
            map_size(message.msgstr) != @plurals[@locale],
            do: text(message.msgid)

      assert wrong == []
    end

    unless locale == @source_locale do
      test "#{locale}: every entry is translated and keeps its placeholders" do
        problems =
          for message <- po(@locale).messages,
              value <- translations(message),
              problem = problem(message, value),
              do: {text(message.msgid), problem}

        assert problems == []
      end
    end
  end

  defp problem(_message, ""), do: :untranslated

  # Every placeholder kept, none invented. Even a plural's first form keeps
  # `%{count}`: in Russian it is also the form for 21, 31, …
  defp problem(message, value) do
    expected = source_placeholders(message)
    got = placeholders(value)

    if got == expected,
      do: nil,
      else: {:placeholders, expected: MapSet.to_list(expected), got: MapSet.to_list(got)}
  end

  test "a translation keeps the marks of the sentence and the expressions it shows" do
    # `{{ … }}` is what a person types, and a mark is where the page puts markup.
    kept = ~r/\{\{[^}]*\}\}/

    problems =
      for locale <- @locales -- [@source_locale],
          %Message.Singular{msgid: id, msgstr: msgstr} <- po(locale).messages,
          Enum.sort(Regex.scan(kept, text(id))) != Enum.sort(Regex.scan(kept, text(msgstr))),
          do: {locale, text(id)}

    assert problems == []
  end

  test "labels core translates at render time are in the template" do
    msgids = pot().messages |> Enum.map(&text(&1.msgid)) |> MapSet.new()

    meta = PhoenixKitAutomation.permission_metadata()
    tabs = PhoenixKitAutomation.admin_tabs()

    labels =
      [meta.label, meta.description] ++
        Enum.flat_map(meta.sub_permissions, &[&1.label, &1.description]) ++
        Enum.map(tabs, & &1.label)

    assert meta.gettext_backend == PhoenixKitAutomation.Gettext
    assert Enum.all?(tabs, &(&1.gettext_backend == PhoenixKitAutomation.Gettext))
    assert Enum.reject(labels, &MapSet.member?(msgids, &1)) == []
  end

  # Through core's own functions, as its sidebar and permission matrix do.
  test "core shows the tabs and the permission names in the viewer's language" do
    labels =
      Gettext.with_locale("ru", fn ->
        Map.new(PhoenixKitAutomation.admin_tabs(), &{&1.id, Tab.localized_label(&1)})
      end)

    assert labels == %{
             admin_automation: "Автоматизация",
             admin_automation_workflows: "Рабочие процессы",
             admin_automation_editor: "Рабочий процесс",
             admin_automation_live: "Активные запуски",
             admin_automation_runs: "Запуски",
             admin_automation_run: "Запуск",
             admin_automation_records: "Записи"
           }

    unless PhoenixKitAutomation in ModuleRegistry.all_modules() do
      ModuleRegistry.register(PhoenixKitAutomation)
      on_exit(fn -> ModuleRegistry.unregister(PhoenixKitAutomation) end)
    end

    Gettext.with_locale("uk", fn ->
      assert Permissions.localized_module_label("automation") == "Автоматизація"

      assert Permissions.localized_module_label("automation.edit") ==
               "Редагування робочих процесів"

      assert Permissions.localized_module_label("automation.operate") == "Керування запусками"
    end)
  end
end
