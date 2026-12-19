defmodule PhoenixKitAutomation.Test.SchemaMigration do
  @moduledoc false
  use Ecto.Migration
  def up, do: PhoenixKitAutomation.Migrations.up(prefix: "public")
  def down, do: PhoenixKitAutomation.Migrations.down(prefix: "public")
end
