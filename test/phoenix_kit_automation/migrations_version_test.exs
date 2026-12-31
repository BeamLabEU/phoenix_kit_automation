defmodule PhoenixKitAutomation.MigrationsVersionTest do
  @moduledoc """
  How the chain reads its installed version, through core's
  `PhoenixKit.Migrations.ModuleChain`: a missing table, each marker form, and a
  table without a marker. These are the answers the module's own reader gave
  before it moved to core, so an installed site reads the same version.

  Two differences are deliberate and reach no install the chain wrote: the
  old reader trimmed whitespace around the number (`"2 "` read 2, now 1), and
  read a marker below 1 as itself (`"0"` read 0, now 1). The chain only ever
  writes a bare number of 1 or more.
  """
  use PhoenixKitAutomation.DataCase, async: false

  alias PhoenixKitAutomation.Migrations, as: Chain
  alias PhoenixKitAutomation.Test.Repo, as: VersionRepo

  @moduletag :integration
  @moduletag :needs_unreleased_core

  @prefix "pk_mc_version_test"
  @table "phoenix_kit_automation_workflows"

  setup do
    VersionRepo.query!("CREATE SCHEMA #{@prefix}")
    :ok
  end

  defp create_version_table(comment) do
    VersionRepo.query!("CREATE TABLE #{@prefix}.#{@table} (id integer)")

    if comment do
      VersionRepo.query!("COMMENT ON TABLE #{@prefix}.#{@table} IS '#{comment}'")
    end
  end

  test "a schema without the version table reads 0" do
    assert Chain.migrated_version_runtime(prefix: @prefix) == 0
    assert Chain.migrated_version_runtime(%{prefix: @prefix}) == 0
  end

  for {comment, expected} <- [
        {nil, 1},
        {"2", 2},
        {"1", 1},
        {"0", 1},
        {"not a version", 1},
        {"2x", 1},
        {"2 ", 1}
      ] do
    test "a version table commented #{inspect(comment)} reads #{expected}" do
      create_version_table(unquote(comment))
      assert Chain.migrated_version_runtime(prefix: @prefix) == unquote(expected)
    end
  end

  test "the test database's own install reads the current version" do
    assert Chain.migrated_version_runtime() == Chain.current_version()
  end

  test "an invalid prefix raises instead of reading 0" do
    assert_raise ArgumentError, fn -> Chain.migrated_version_runtime(prefix: "bad prefix") end
  end
end
