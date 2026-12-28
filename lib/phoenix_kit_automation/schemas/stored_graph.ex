defmodule PhoenixKitAutomation.Schemas.StoredGraph do
  @moduledoc """
  The type of a graph column. A value that is no object (edited by hand) does
  not fail to load, since Ecto's error would quote all of it, node settings
  included: it loads as a graph with nothing in it, marked as damaged.

  A stored JSON `null` is damaged too. Ecto loads it as `nil` without asking
  the type, and the columns are `NOT NULL`, so a loaded `nil` is that value.
  """
  use Ecto.Type

  require Logger

  @damaged %{"damaged" => true}

  @doc "Whether a loaded graph stands for a damaged value."
  def damaged?(graph), do: is_nil(graph) or graph == @damaged

  @doc "Writes to the log that a workflow's stored graph is damaged."
  def report(workflow_uuid),
    do: Logger.warning("[Automation] workflow #{workflow_uuid}: the saved graph is damaged")

  @impl Ecto.Type
  def type, do: :map

  @impl Ecto.Type
  def cast(%{} = graph), do: {:ok, graph}
  def cast(_), do: :error

  @impl Ecto.Type
  def load(%{} = graph), do: {:ok, graph}
  def load(_), do: {:ok, @damaged}

  @impl Ecto.Type
  def dump(%{} = graph), do: {:ok, graph}
  def dump(_), do: :error
end
