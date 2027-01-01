# Dialyzer warnings that come from a dependency's opaque types, not from a
# defect here. Each is scoped to one file and one warning type.
[
  # `use Gettext.Backend` builds a `Gettext.Plural.plural/2` call around the
  # catalogues' `Plural-Forms` as a literal `%Expo.PluralForms{}`, which is
  # opaque in Expo. A known false positive in generated code.
  {"lib/phoenix_kit_automation/gettext.ex", :call_without_opaque}
]
