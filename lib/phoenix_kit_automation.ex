defmodule PhoenixKitAutomation do
  @moduledoc """
  Workflows for PhoenixKit: nodes from any module, wired on a canvas, run
  durably on Oban, watched live, paused, stepped and inspected.

    * `PhoenixKitAutomation.Node` — the contract a module implements to offer
      nodes (`automation_nodes/0`);
    * `PhoenixKitAutomation.Workflows` — workflows and runs;
    * `PhoenixKitAutomation.Engine` — how runs move.
  """

  use PhoenixKit.Module
  # The tab and permission labels are only marked here: core translates them
  # with the backend each declares.
  use Gettext, backend: PhoenixKitAutomation.Gettext

  alias PhoenixKit.Dashboard.Tab
  alias PhoenixKit.Settings

  @version Mix.Project.config()[:version]

  @impl PhoenixKit.Module
  def module_key, do: "automation"

  @impl PhoenixKit.Module
  def module_name, do: "Automation"

  @impl PhoenixKit.Module
  def enabled? do
    Settings.get_boolean_setting("automation_enabled", false)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @impl PhoenixKit.Module
  def enable_system,
    do: Settings.update_boolean_setting_with_module("automation_enabled", true, module_key())

  @impl PhoenixKit.Module
  def disable_system,
    do: Settings.update_boolean_setting_with_module("automation_enabled", false, module_key())

  @impl PhoenixKit.Module
  def version, do: @version

  @impl PhoenixKit.Module
  def migration_module, do: PhoenixKitAutomation.Migrations

  @impl PhoenixKit.Module
  def expected_schema, do: PhoenixKitAutomation.ExpectedSchema

  @impl PhoenixKit.Module
  def permission_metadata do
    %{
      key: module_key(),
      label: gettext_noop("Automation"),
      icon: "hero-bolt",
      description: gettext_noop("Workflows: see them and their runs"),
      gettext_backend: PhoenixKitAutomation.Gettext,
      sub_permissions: [
        %{
          key: "edit",
          label: gettext_noop("Edit workflows"),
          description:
            gettext_noop(
              "Create, change, switch on and off. A workflow can read any stored file and send it to an AI provider"
            )
        },
        %{
          key: "operate",
          label: gettext_noop("Operate runs"),
          description:
            gettext_noop(
              "Start, pause, step, retry, skip, edit and approve. Editing a step can send any stored file to an AI provider"
            )
        }
      ]
    }
  end

  @impl PhoenixKit.Module
  def admin_tabs do
    [
      %Tab{
        id: :admin_automation,
        label: gettext_noop("Automation"),
        gettext_backend: PhoenixKitAutomation.Gettext,
        icon: "hero-bolt",
        path: "automation",
        priority: 640,
        level: :admin,
        permission: module_key(),
        match: :prefix,
        group: :admin_modules,
        subtab_display: :when_active,
        highlight_with_subtabs: false,
        live_view: {PhoenixKitAutomation.Web.WorkflowsLive, :index}
      },
      %Tab{
        id: :admin_automation_workflows,
        label: gettext_noop("Workflows"),
        gettext_backend: PhoenixKitAutomation.Gettext,
        icon: "hero-squares-2x2",
        path: "automation",
        priority: 641,
        level: :admin,
        permission: module_key(),
        match: {:regex, ~r{^/admin/automation(/workflows(/.*)?)?$}},
        parent: :admin_automation,
        live_view: {PhoenixKitAutomation.Web.WorkflowsLive, :index}
      },
      %Tab{
        id: :admin_automation_editor,
        label: gettext_noop("Workflow"),
        gettext_backend: PhoenixKitAutomation.Gettext,
        path: "automation/workflows/:uuid",
        level: :admin,
        permission: module_key(),
        parent: :admin_automation_workflows,
        visible: false,
        live_view: {PhoenixKitAutomation.Web.EditorLive, :edit}
      },
      %Tab{
        id: :admin_automation_live,
        label: gettext_noop("Live threads"),
        gettext_backend: PhoenixKitAutomation.Gettext,
        icon: "hero-signal",
        path: "automation/live",
        priority: 642,
        level: :admin,
        permission: module_key(),
        parent: :admin_automation,
        live_view: {PhoenixKitAutomation.Web.LiveThreadsLive, :index}
      },
      %Tab{
        id: :admin_automation_runs,
        label: gettext_noop("Runs"),
        gettext_backend: PhoenixKitAutomation.Gettext,
        icon: "hero-queue-list",
        path: "automation/runs",
        priority: 643,
        level: :admin,
        permission: module_key(),
        match: {:regex, ~r{^/admin/automation/runs(/.*)?$}},
        parent: :admin_automation,
        live_view: {PhoenixKitAutomation.Web.RunsLive, :index}
      },
      %Tab{
        id: :admin_automation_run,
        label: gettext_noop("Run"),
        gettext_backend: PhoenixKitAutomation.Gettext,
        path: "automation/runs/:uuid",
        level: :admin,
        permission: module_key(),
        parent: :admin_automation_runs,
        visible: false,
        live_view: {PhoenixKitAutomation.Web.RunLive, :show}
      },
      %Tab{
        id: :admin_automation_records,
        label: gettext_noop("Records"),
        gettext_backend: PhoenixKitAutomation.Gettext,
        icon: "hero-archive-box",
        path: "automation/records",
        priority: 644,
        level: :admin,
        permission: module_key(),
        parent: :admin_automation,
        live_view: {PhoenixKitAutomation.Web.RecordsLive, :index}
      }
    ]
  end

  @impl PhoenixKit.Module
  def children, do: [PhoenixKitAutomation.Triggers.Listener]

  @impl PhoenixKit.Module
  def oban_queues, do: [automation: 10]

  @impl PhoenixKit.Module
  def oban_crons, do: [{"* * * * *", PhoenixKitAutomation.Workers.Tick}]

  @impl PhoenixKit.Module
  def css_sources, do: [:phoenix_kit_automation, :phoenix_live_flow]

  @impl PhoenixKit.Module
  def js_sources do
    [
      %{
        app: :phoenix_live_flow,
        file: "static/assets/phoenix_live_flow.js",
        global: "PhoenixLiveFlowHooks",
        hooks: ["PhoenixLiveFlow"],
        scope: :admin
      }
    ]
  end
end
