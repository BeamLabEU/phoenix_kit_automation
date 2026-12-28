defmodule PhoenixKitAutomation.Paths do
  @moduledoc """
  The addresses of Automation's pages, with the host's URL prefix and locale
  applied (`PhoenixKit.Utils.Routes.path/1`). Every link and redirect goes
  through here; `test/paths_test.exs` fails on one written elsewhere.
  """

  alias PhoenixKit.Utils.Routes

  @base "/admin/automation"

  @doc "The list of workflows."
  def index, do: Routes.path(@base)

  @doc "The editor of a workflow (or of its uuid)."
  def workflow(%{uuid: uuid}), do: workflow(uuid)
  def workflow(uuid), do: Routes.path("#{@base}/workflows/#{uuid}")

  @doc "Live threads: the runs going on now."
  def live, do: Routes.path(@base <> "/live")

  @doc "The list of runs; `params` are its filters (`workflow`, `status`)."
  def runs(params \\ %{})
  def runs(params) when params == %{}, do: Routes.path(@base <> "/runs")
  def runs(params), do: Routes.path(@base <> "/runs?" <> URI.encode_query(params))

  @doc "The inspector of a run (or of its uuid)."
  def run(%{uuid: uuid}), do: run(uuid)
  def run(uuid), do: Routes.path("#{@base}/runs/#{uuid}")

  @doc "Saved records, of one collection when given."
  def records(collection \\ nil)
  def records(nil), do: Routes.path(@base <> "/records")

  def records(collection),
    do: Routes.path(@base <> "/records?" <> URI.encode_query(%{"c" => collection}))
end
