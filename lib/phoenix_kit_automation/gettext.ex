defmodule PhoenixKitAutomation.Gettext do
  @moduledoc """
  The module's own translations: its pages, tabs, permission labels, node
  texts and messages. The catalogues are in `priv/gettext/` (`default.pot`
  and one `<locale>/LC_MESSAGES/default.po` per language).

  The LiveViews `use PhoenixKitWeb`, which binds `gettext/1` to core's
  backend; they additionally `use Gettext, backend:
  PhoenixKitAutomation.Gettext`, which rebinds the macros to this one.

  There is no locale wiring here: the backend reads the process locale core
  sets with `Gettext.put_locale/1`, the base code of the visitor's dialect
  (`ru`, not `ru-RU`), so a catalogue is named by that code. A process with
  no locale of its own (an Oban worker) gets English.

  What is stored stays English and is translated where it is shown.
  """
  use Gettext.Backend, otp_app: :phoenix_kit_automation, split_module_by: [:locale]
end
