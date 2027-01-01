defmodule PhoenixKitAutomation.Cron do
  @moduledoc """
  Cron lines on the site's clock: whether one is due, and what it says in
  words ("Every day at 03:00"). The editor's schedule picker builds only the
  shapes `describe/1` reads; anything else is shown as the line itself.
  """

  use Gettext, backend: PhoenixKitAutomation.Gettext

  alias Oban.Cron.Expression
  alias PhoenixKit.Utils.TimeZone

  @catch_up 15

  @doc "Whether `cron` names the current minute on the site's clock."
  @spec due?(String.t() | nil, DateTime.t()) :: boolean()
  def due?(cron, now \\ DateTime.utc_now()) do
    case parse(cron) do
      {:ok, expr} -> matches?(expr, wall(now))
      _ -> false
    end
  end

  @doc """
  The minutes `cron` named on the site's clock after the slot `since` and up
  to `now` (both included in the sense "after since, up to now"), as slots,
  oldest first; at most #{@catch_up} minutes back, so a tick that came late
  still starts a minute it missed. `since` nil means only the current minute.
  """
  def due_slots(cron, since, now \\ DateTime.utc_now()) do
    case parse(cron) do
      {:ok, expr} -> slots_between(expr, since, now)
      _ -> []
    end
  end

  defp slots_between(expr, since, now) do
    current = now |> wall() |> minute()

    first =
      case since && NaiveDateTime.from_iso8601(since <> ":00") do
        {:ok, s} -> NaiveDateTime.add(s, 60)
        _ -> current
      end

    first = Enum.max([first, NaiveDateTime.add(current, -(@catch_up - 1) * 60)], NaiveDateTime)

    if NaiveDateTime.compare(first, current) == :gt,
      do: [],
      else:
        Stream.iterate(first, &NaiveDateTime.add(&1, 60))
        |> Enum.take_while(&(NaiveDateTime.compare(&1, current) != :gt))
        |> Enum.filter(&matches?(expr, DateTime.from_naive!(&1, "Etc/UTC")))
        |> Enum.map(&naive_slot/1)
  end

  @doc """
  The minute's slot on the site's clock (`"2026-12-21T03:00"`), as kept to
  start a batch once per minute: a wall minute that happens twice when the
  clocks go back is still one slot.
  """
  def slot(now \\ DateTime.utc_now()), do: now |> wall() |> minute() |> naive_slot()

  def valid?(cron), do: match?({:ok, _}, parse(cron))

  # `@reboot` would match every minute here: refused.
  defp parse(cron) when is_binary(cron) and cron != "" do
    case Expression.parse(cron) do
      {:ok, %{reboot?: true}} -> :error
      other -> other
    end
  end

  defp parse(_), do: :error

  # Matching on the wall clock's fields, never through a named zone: the
  # host's time zone database may be UTC-only (Oban's own matcher builds a
  # DateTime in the zone and would raise there).
  defp matches?(expr, %DateTime{} = wall) do
    dow = wall |> DateTime.to_date() |> Date.day_of_week(:sunday) |> Kernel.-(1)

    MapSet.member?(expr.months, wall.month) and MapSet.member?(expr.weekdays, dow) and
      MapSet.member?(expr.days, wall.day) and MapSet.member?(expr.hours, wall.hour) and
      MapSet.member?(expr.minutes, wall.minute)
  end

  # The site's wall clock as a UTC-labelled DateTime (fields only matter).
  defp wall(now) do
    local = TimeZone.shift(now, TimeZone.for_viewer(nil))

    local
    |> DateTime.to_naive()
    |> DateTime.from_naive!("Etc/UTC")
  end

  defp minute(%DateTime{} = dt),
    do: dt |> DateTime.to_naive() |> NaiveDateTime.truncate(:second) |> Map.put(:second, 0)

  defp naive_slot(%NaiveDateTime{} = n),
    do: n |> NaiveDateTime.to_iso8601() |> String.slice(0, 16)

  @doc """
  The picker's choice for a cron line: `{:daily, "03:00"}`, `{:hours, 6}`,
  `{:weekly, 1, "09:30"}` or `{:custom, line}`.
  """
  def read(cron) when is_binary(cron) do
    case String.split(String.trim(cron)) do
      ["0", "*/" <> n, "*", "*", "*"] ->
        read_hours(n, cron)

      ["0", "*", "*", "*", "*"] ->
        {:hours, 1}

      [m, h, "*", "*", "*"] ->
        case time(h, m) do
          {:ok, t} -> {:daily, t}
          _ -> {:custom, cron}
        end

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

  defp read_hours(n, cron) do
    case Integer.parse(n) do
      {n, ""} when n in 1..23 -> {:hours, n}
      _ -> {:custom, cron}
    end
  end

  @doc "The cron line for a picker choice."
  def build({:daily, t}) do
    case hm(t) do
      {h, m} -> "#{m} #{h} * * *"
      _ -> nil
    end
  end

  def build({:hours, 1}), do: "0 * * * *"
  def build({:hours, n}), do: "0 */#{n} * * *"

  def build({:weekly, d, t}) do
    case hm(t) do
      {h, m} -> "#{m} #{h} * * #{d}"
      _ -> nil
    end
  end

  def build({:custom, line}), do: String.trim(line)

  @doc "A cron line in words."
  def describe(cron) do
    case read(cron) do
      {:daily, t} -> gettext("Every day at %{time}", time: t)
      {:hours, 1} -> gettext("Every hour")
      {:hours, n} -> ngettext("Every %{count} hour", "Every %{count} hours", n)
      {:weekly, d, t} -> weekly(d, t)
      {:custom, line} -> gettext("On the schedule %{line}", line: line)
    end
  end

  # A sentence per day: in several languages "every" agrees with the day.
  defp weekly(0, t), do: gettext("Every Sunday at %{time}", time: t)
  defp weekly(1, t), do: gettext("Every Monday at %{time}", time: t)
  defp weekly(2, t), do: gettext("Every Tuesday at %{time}", time: t)
  defp weekly(3, t), do: gettext("Every Wednesday at %{time}", time: t)
  defp weekly(4, t), do: gettext("Every Thursday at %{time}", time: t)
  defp weekly(5, t), do: gettext("Every Friday at %{time}", time: t)
  defp weekly(6, t), do: gettext("Every Saturday at %{time}", time: t)

  @doc "The days as the picker offers them: `{name, number}`."
  def days do
    Enum.with_index([
      gettext("Sunday"),
      gettext("Monday"),
      gettext("Tuesday"),
      gettext("Wednesday"),
      gettext("Thursday"),
      gettext("Friday"),
      gettext("Saturday")
    ])
  end

  defp time(h, m) do
    with {h, ""} when h in 0..23 <- Integer.parse(h),
         {m, ""} when m in 0..59 <- Integer.parse(m),
         do: {:ok, pad(h) <> ":" <> pad(m)}
  end

  defp hm(t) when is_binary(t) do
    # "HH:MM", or "HH:MM:SS" as some browsers send a time field.
    case String.split(String.trim(t), ":") do
      [h, m | rest] when length(rest) <= 1 ->
        with {h, ""} when h in 0..23 <- Integer.parse(h),
             {m, ""} when m in 0..59 <- Integer.parse(m),
             do: {h, m},
             else: (_ -> :error)

      _ ->
        :error
    end
  end

  defp hm(_), do: :error

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")
end
