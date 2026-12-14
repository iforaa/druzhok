defmodule Druzhok.Reminders.Schedule do
  @moduledoc """
  The reminder schedule grammar (scale-bots step 3 spec §2) and its occurrences.

    * `at`: an ISO 8601 date-time. With an offset (or `Z`) it is that instant;
      without one it is wall time in the bot's zone. 1 minute to 366 days ahead.
    * `every`: `daily HH:MM`, `weekdays HH:MM` (Monday to Friday),
      `weekly <mon..sun> HH:MM`, or `every N hours` with N 1-24.
    * `times`: sends left, recurring only, a positive integer.

  Wall times are resolved in the zone each time (`DateTime.from_naive/2` with
  the project's tz database), so a daily 09:00 stays 09:00 across a DST change.
  A wall time that does not exist that day (the spring gap) is sent at the
  first moment after the gap; one that exists twice (autumn) at the first.
  `every N hours` is absolute time: N × 3600 s from the previous occurrence.
  Everything returned is UTC with microsecond precision.
  """

  @min_ahead_s 60
  @max_ahead_days 366
  @max_times 10_000
  @days ~w(mon tue wed thu fri sat sun)

  @type parsed :: %{
          kind: String.t(),
          schedule: String.t(),
          next_at: DateTime.t(),
          times_left: pos_integer() | nil
        }

  @doc """
  The schedule in a tool call's arguments (`"at"`, `"every"`, `"times"`) for a
  bot in `zone`: `{:ok, parsed}` or `{:error, reason}` with a short Russian reason.
  `parse_lenient/3` then `check_window/2` is the same in two steps.
  """
  def parse(args, zone, now \\ DateTime.utc_now()) when is_map(args) do
    with {:ok, parsed} <- parse_lenient(args, zone, now), do: check_window(parsed, now)
  end

  @doc """
  `parse/3` without the 1 minute to 366 days window of `at`: a retry of an
  add whose time is now close (or past) still finds the row it made.
  """
  def parse_lenient(args, zone, now \\ DateTime.utc_now()) when is_map(args) do
    at = blank_to_nil(args["at"])
    every = blank_to_nil(args["every"])

    with {:ok, times} <- times(args["times"]) do
      case {at, every} do
        {nil, nil} -> {:error, "нет времени: нужен at или every"}
        {at, nil} when times != nil and at != nil -> {:error, "times только для повторяющихся"}
        {at, nil} -> parse_at(at, zone)
        {nil, every} -> parse_every(every, zone, now, times)
        _ -> {:error, "нужен только один из at и every"}
      end
    end
  end

  @doc "A one-shot's window: 1 minute to 366 days ahead of `now`. Recurring ones pass."
  def check_window(%{kind: "once", next_at: at} = parsed, now) do
    ahead = DateTime.diff(at, now, :second)

    cond do
      ahead < @min_ahead_s -> {:error, "время уже прошло или меньше чем через минуту"}
      ahead > @max_ahead_days * 86_400 -> {:error, "дальше чем через #{@max_ahead_days} дней"}
      true -> {:ok, parsed}
    end
  end

  def check_window(parsed, _now), do: {:ok, parsed}

  defp blank_to_nil(v) when is_binary(v) do
    case String.trim(v) do
      "" -> nil
      s -> s
    end
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(_), do: :bad

  defp times(nil), do: {:ok, nil}
  defp times(n) when is_integer(n) and n >= 1 and n <= @max_times, do: {:ok, n}
  defp times(n) when is_float(n) and n == trunc(n), do: times(trunc(n))
  defp times(_), do: {:error, "times — целое число от 1 до #{@max_times}"}

  # --- at --------------------------------------------------------------------

  defp parse_at(:bad, _zone), do: {:error, "at — строка ISO 8601"}

  defp parse_at(at, zone) do
    with {:ok, instant} <- instant(at, zone) do
      {:ok,
       %{
         kind: "once",
         schedule:
           instant
           |> DateTime.shift_zone!(zone)
           |> DateTime.truncate(:second)
           |> DateTime.to_iso8601(),
         next_at: usec(instant),
         times_left: nil
       }}
    end
  end

  # "2026-12-15T09:00", "2026-12-15 09:00:00", "2026-12-15T09:00+05:00", "…Z".
  @at ~r/\A(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2})(:\d{2}(?:\.\d+)?)?(Z|[+-]\d{2}:?\d{2})?\z/i

  defp instant(at, zone) do
    case Regex.run(@at, at) do
      [_, date, hm | rest] ->
        secs = Enum.at(rest, 0) |> then(&if(&1 in [nil, ""], do: ":00", else: &1))
        offset = Enum.at(rest, 1)
        iso = "#{date}T#{hm}#{secs}"

        if offset in [nil, ""] do
          with {:ok, naive} <- NaiveDateTime.from_iso8601(iso) do
            {:ok, wall(naive, zone)}
          else
            _ -> {:error, "at — не дата ISO 8601"}
          end
        else
          case DateTime.from_iso8601(iso <> String.upcase(offset)) do
            {:ok, dt, _} -> {:ok, dt}
            _ -> {:error, "at — не дата ISO 8601"}
          end
        end

      _ ->
        {:error, "at — не дата ISO 8601 (например 2026-12-15T09:00)"}
    end
  end

  # --- every -----------------------------------------------------------------

  defp parse_every(:bad, _zone, _now, _times), do: {:error, "every — строка"}

  defp parse_every(every, zone, now, times) do
    case normalize(every) do
      {:ok, schedule} ->
        {:ok,
         %{
           kind: "every",
           schedule: schedule,
           next_at: first(schedule, zone, now),
           times_left: times
         }}

      :error ->
        {:error,
         "every не по формату: daily HH:MM, weekdays HH:MM, weekly mon..sun HH:MM или every N hours (N 1-24)"}
    end
  end

  @doc "The canonical form of an `every` value, or `:error`."
  def normalize(every) do
    words = every |> String.downcase() |> String.split()

    case words do
      ["daily", hm] ->
        with {:ok, hm} <- hm(hm), do: {:ok, "daily " <> hm}

      ["weekdays", hm] ->
        with {:ok, hm} <- hm(hm), do: {:ok, "weekdays " <> hm}

      ["weekly", day, hm] when day in @days ->
        with {:ok, hm} <- hm(hm), do: {:ok, "weekly #{day} #{hm}"}

      ["every", n, unit] when unit in ["hours", "hour", "h"] ->
        hours(n)

      _ ->
        :error
    end
  end

  defp hm(s) do
    case Regex.run(~r/\A(\d{1,2}):(\d{2})\z/, s) do
      [_, h, m] ->
        {h, m} = {String.to_integer(h), String.to_integer(m)}
        if h <= 23 and m <= 59, do: {:ok, pad(h) <> ":" <> pad(m)}, else: :error

      _ ->
        :error
    end
  end

  defp hours(n) do
    case Integer.parse(n) do
      {n, ""} when n in 1..24 -> {:ok, "every #{n} hours"}
      _ -> :error
    end
  end

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  # The first occurrence of a new recurring reminder: the next wall time after
  # now, or now + N hours (to the minute).
  defp first("every " <> _ = schedule, _zone, now) do
    step = step_s(schedule)

    now
    |> DateTime.truncate(:second)
    |> Map.put(:second, 0)
    |> DateTime.add(step, :second)
    |> usec()
  end

  defp first(schedule, zone, now), do: next_after(schedule, zone, now, now)

  @doc """
  The first occurrence of `schedule` strictly after `t`. `prev` is the
  occurrence it follows (used by `every N hours`, which steps from it).
  """
  def next_after(schedule, zone, prev, t)

  def next_after("every " <> _ = schedule, _zone, prev, t) do
    step = step_s(schedule)
    behind = DateTime.diff(t, prev, :second)
    k = if behind < 0, do: 1, else: div(behind, step) + 1
    usec(DateTime.add(prev, k * step, :second))
  end

  def next_after(schedule, zone, _prev, t) do
    {days, {h, m}} = rule(schedule)
    local = DateTime.shift_zone!(t, zone)

    Enum.find_value(0..8, fn d ->
      date = Date.add(DateTime.to_date(local), d)

      if Date.day_of_week(date) in days do
        at = wall(NaiveDateTime.new!(date, Time.new!(h, m, 0)), zone)
        if DateTime.compare(at, t) == :gt, do: usec(at)
      end
    end)
  end

  @doc """
  The latest occurrence at or before `now`, starting from `due` (an occurrence
  at or before `now`): what a recurring reminder late by more than one period
  would catch up with.
  """
  def latest_by(schedule, zone, due, now) do
    case next_after(schedule, zone, due, due) do
      next when is_struct(next, DateTime) ->
        if DateTime.compare(next, now) == :gt, do: due, else: latest_by(schedule, zone, next, now)
    end
  end

  defp step_s(schedule) do
    ["every", n, "hours"] = String.split(schedule)
    String.to_integer(n) * 3600
  end

  defp rule(schedule) do
    case String.split(schedule) do
      ["daily", hm] -> {1..7, split_hm(hm)}
      ["weekdays", hm] -> {1..5, split_hm(hm)}
      ["weekly", day, hm] -> {[Enum.find_index(@days, &(&1 == day)) + 1], split_hm(hm)}
    end
  end

  defp split_hm(hm) do
    [h, m] = String.split(hm, ":")
    {String.to_integer(h), String.to_integer(m)}
  end

  # Wall time in a zone as an instant: the first of two, the end of a gap.
  defp wall(naive, zone) do
    case DateTime.from_naive(naive, zone) do
      {:ok, dt} -> dt
      {:ambiguous, first, _second} -> first
      {:gap, _before, after_gap} -> after_gap
    end
  end

  defp usec(%DateTime{} = dt) do
    dt = DateTime.shift_zone!(dt, "Etc/UTC")
    {us, _} = dt.microsecond
    %{dt | microsecond: {us, 6}}
  end

  # --- words for people ------------------------------------------------------

  @day_words %{
    "mon" => "каждый понедельник",
    "tue" => "каждый вторник",
    "wed" => "каждую среду",
    "thu" => "каждый четверг",
    "fri" => "каждую пятницу",
    "sat" => "каждую субботу",
    "sun" => "каждое воскресенье"
  }

  @doc "A stored schedule in Russian: «каждый день в 09:00», «каждые 3 ч»."
  def describe("once", _schedule), do: "один раз"

  def describe("every", schedule) do
    case String.split(schedule) do
      ["daily", hm] -> "каждый день в #{hm}"
      ["weekdays", hm] -> "по будням в #{hm}"
      ["weekly", day, hm] -> "#{@day_words[day]} в #{hm}"
      ["every", "1", "hours"] -> "каждый час"
      ["every", n, "hours"] -> "каждые #{n} ч"
      _ -> schedule
    end
  end
end
