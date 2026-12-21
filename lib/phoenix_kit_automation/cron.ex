defmodule PhoenixKitAutomation.Cron do
  @moduledoc """
  Cron lines on the site's clock: whether one is due, and what it says in
  words ("Every day at 03:00"). The editor's schedule picker builds only the
  shapes `describe/1` reads; anything else is shown as the line itself.
  """

  @days ~w(Sunday Monday Tuesday Wednesday Thursday Friday Saturday)

  @doc "Whether `cron` names the current minute on the site's clock."
  @spec due?(String.t() | nil, DateTime.t()) :: boolean()
  def due?(cron, now \\ DateTime.utc_now()) do
    case parse(cron) do
      {:ok, expr} -> Oban.Cron.Expression.now?(expr, local(now))
      _ -> false
    end
  end

  @doc "The minute's slot, as kept to start a batch once per minute."
  def slot(now \\ DateTime.utc_now()),
    do: now |> DateTime.truncate(:second) |> Map.put(:second, 0) |> DateTime.to_iso8601()

  def valid?(cron), do: match?({:ok, _}, parse(cron))

  defp parse(cron) when is_binary(cron) and cron != "", do: Oban.Cron.Expression.parse(cron)
  defp parse(_), do: :error

  defp local(now),
    do: PhoenixKit.Utils.TimeZone.shift(now, PhoenixKit.Utils.TimeZone.for_viewer(nil))

  @doc """
  The picker's choice for a cron line: `{:daily, "03:00"}`, `{:hours, 6}`,
  `{:weekly, 1, "09:30"}` or `{:custom, line}`.
  """
  def read(cron) when is_binary(cron) do
    case String.split(String.trim(cron)) do
      ["0", "*/" <> n, "*", "*", "*"] ->
        case Integer.parse(n) do
          {n, ""} when n in 1..23 -> {:hours, n}
          _ -> {:custom, cron}
        end

      ["0", "*", "*", "*", "*"] ->
        {:hours, 1}

      [m, h, "*", "*", "*"] ->
        with {:ok, t} <- time(h, m), do: {:daily, t}, else: (_ -> {:custom, cron})

      [m, h, "*", "*", d] ->
        with {d, ""} when d in 0..6 <- Integer.parse(d),
             {:ok, t} <- time(h, m),
             do: {:weekly, d, t},
             else: (_ -> {:custom, cron})

      _ ->
        {:custom, cron}
    end
  end

  def read(_), do: {:daily, "03:00"}

  @doc "The cron line for a picker choice."
  def build({:daily, t}), do: with({h, m} <- hm(t), do: "#{m} #{h} * * *")
  def build({:hours, 1}), do: "0 * * * *"
  def build({:hours, n}), do: "0 */#{n} * * *"
  def build({:weekly, d, t}), do: with({h, m} <- hm(t), do: "#{m} #{h} * * #{d}")
  def build({:custom, line}), do: String.trim(line)

  @doc "A cron line in words."
  def describe(cron) do
    case read(cron) do
      {:daily, t} -> "Every day at #{t}"
      {:hours, 1} -> "Every hour"
      {:hours, n} -> "Every #{n} hours"
      {:weekly, d, t} -> "Every #{Enum.at(@days, d)} at #{t}"
      {:custom, line} -> "On the schedule #{line}"
    end
  end

  def days, do: Enum.with_index(@days)

  defp time(h, m) do
    with {h, ""} when h in 0..23 <- Integer.parse(h),
         {m, ""} when m in 0..59 <- Integer.parse(m),
         do: {:ok, pad(h) <> ":" <> pad(m)}
  end

  defp hm(t) when is_binary(t) do
    case String.split(t, ":") do
      [h, m] ->
        with {h, ""} when h in 0..23 <- Integer.parse(h),
             {m, ""} when m in 0..59 <- Integer.parse(m),
             do: {h, m},
             else: (_ -> {3, 0})

      _ ->
        {3, 0}
    end
  end

  defp hm(_), do: {3, 0}

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")
end
