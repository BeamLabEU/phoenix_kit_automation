# Credo's own defaults, and one exception.
%{
  configs: [
    %{
      name: "default",
      checks: %{
        extra: [
          # The manifest is written by core's generator, which spells module
          # names out on purpose. It is regenerated, never edited.
          {Credo.Check.Design.AliasUsage,
           [
             priority: :low,
             if_nested_deeper_than: 2,
             if_called_more_often_than: 0,
             files: %{excluded: ["lib/phoenix_kit_automation/expected_schema.ex"]}
           ]}
        ]
      }
    }
  ]
}
