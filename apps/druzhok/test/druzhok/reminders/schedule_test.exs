defmodule Druzhok.Reminders.ScheduleTest do
  use ExUnit.Case, async: true

  alias Druzhok.Reminders.Schedule

  @msk "Europe/Moscow"
  @ny "America/New_York"
  # Monday, 15:00 in Moscow.
  @now ~U[2026-12-14 12:00:00.000000Z]

  defp parse(args, zone \\ @msk, now \\ @now), do: Schedule.parse(args, zone, now)

  describe "at" do
    test "without an offset it is wall time in the bot's zone" do
      assert {:ok, %{kind: "once", next_at: at, times_left: nil, schedule: sched}} =
               parse(%{"at" => "2026-12-15T09:00"})

      assert at == ~U[2026-12-15 06:00:00.000000Z]
      assert sched == "2026-12-15T09:00:00+03:00"
      assert {:ok, %{next_at: ^at}} = parse(%{"at" => "2026-12-15 09:00:00"})
    end

    test "an offset or Z is that instant" do
      assert {:ok, %{next_at: ~U[2026-12-15 04:00:00.000000Z]}} =
               parse(%{"at" => "2026-12-15T09:00+05:00"})

      assert {:ok, %{next_at: ~U[2026-12-15 09:00:00.000000Z]}} =
               parse(%{"at" => "2026-12-15T09:00:00Z"})
    end

    test "1 minute to 366 days ahead" do
      assert {:error, "время уже прошло" <> _} = parse(%{"at" => "2026-12-14T14:00"})
      assert {:error, "время уже прошло" <> _} = parse(%{"at" => "2026-12-14T15:00:30"})
      assert {:ok, _} = parse(%{"at" => "2026-12-14T15:01:00"})
      assert {:ok, _} = parse(%{"at" => "2027-12-15T14:00"})
      assert {:error, "дальше чем через 366 дней"} = parse(%{"at" => "2027-12-16T16:00"})
    end

    test "not ISO, times with at, both or neither" do
      assert {:error, "at — не дата" <> _} = parse(%{"at" => "завтра в 9"})
      assert {:error, "at — не дата" <> _} = parse(%{"at" => "2026-13-45T09:00"})
      assert {:error, "at — строка" <> _} = parse(%{"at" => 5})

      assert {:error, "times только для повторяющихся"} =
               parse(%{"at" => "2026-12-15T09:00", "times" => 2})

      assert {:error, "нужен только один" <> _} =
               parse(%{"at" => "2026-12-15T09:00", "every" => "daily 09:00"})

      assert {:error, "нет времени" <> _} = parse(%{})
      assert {:error, "нет времени" <> _} = parse(%{"at" => " ", "every" => ""})
    end

    test "a wall time in the spring gap is sent at the end of the gap; an autumn one at the first" do
      now = ~U[2026-03-01 12:00:00Z]
      # 2026-03-08 02:30 does not exist in New York; 03:00 EDT = 07:00 UTC.
      assert {:ok, %{next_at: ~U[2026-03-08 07:00:00.000000Z]}} =
               parse(%{"at" => "2026-03-08T02:30"}, @ny, now)

      # 2026-11-01 01:30 happens twice; the first is EDT (05:30 UTC).
      assert {:ok, %{next_at: ~U[2026-11-01 05:30:00.000000Z]}} =
               parse(%{"at" => "2026-11-01T01:30"}, @ny, now)
    end
  end

  describe "every" do
    test "the grammar, normalized" do
      assert Schedule.normalize("Daily 9:05") == {:ok, "daily 09:05"}
      assert Schedule.normalize("weekdays  18:30") == {:ok, "weekdays 18:30"}
      assert Schedule.normalize("weekly SUN 07:00") == {:ok, "weekly sun 07:00"}
      assert Schedule.normalize("every 3 hours") == {:ok, "every 3 hours"}
      assert Schedule.normalize("every 1 hour") == {:ok, "every 1 hours"}

      for bad <- [
            "daily 24:00",
            "daily 9",
            "weekly monday 09:00",
            "every 0 hours",
            "every 25 hours",
            "every 2 days",
            "hourly",
            "каждый день 9:00",
            "daily 09:60"
          ],
          do: assert(Schedule.normalize(bad) == :error, bad)

      assert {:error, "every не по формату" <> _} = parse(%{"every" => "monthly 1 09:00"})
      assert {:error, "times" <> _} = parse(%{"every" => "daily 09:00", "times" => 0})
      assert {:error, "times" <> _} = parse(%{"every" => "daily 09:00", "times" => "3"})
      assert {:ok, %{times_left: 3}} = parse(%{"every" => "daily 09:00", "times" => 3.0})
    end

    test "daily: today when still ahead, else tomorrow" do
      assert {:ok,
              %{kind: "every", schedule: "daily 16:00", next_at: ~U[2026-12-14 13:00:00.000000Z]}} =
               parse(%{"every" => "daily 16:00"})

      assert {:ok, %{next_at: ~U[2026-12-15 06:00:00.000000Z]}} =
               parse(%{"every" => "daily 09:00"})
    end

    test "weekdays skip the weekend; weekly finds the day" do
      # Friday 2026-12-18 20:00 MSK.
      fri = ~U[2026-12-18 17:00:00Z]

      assert {:ok, %{next_at: ~U[2026-12-21 06:00:00.000000Z]}} =
               parse(%{"every" => "weekdays 09:00"}, @msk, fri)

      assert {:ok, %{next_at: ~U[2026-12-20 07:00:00.000000Z]}} =
               parse(%{"every" => "weekly sun 10:00"}, @msk, fri)

      # The same day, later: this week; the same day, earlier: next week.
      assert {:ok, %{next_at: ~U[2026-12-14 15:00:00.000000Z]}} =
               parse(%{"every" => "weekly mon 18:00"})

      assert {:ok, %{next_at: ~U[2026-12-21 06:00:00.000000Z]}} =
               parse(%{"every" => "weekly mon 09:00"})
    end

    test "every N hours: from now, to the minute, then in steps of N hours" do
      now = ~U[2026-12-14 12:34:56.789000Z]
      assert {:ok, %{next_at: first}} = parse(%{"every" => "every 2 hours"}, @msk, now)
      assert first == ~U[2026-12-14 14:34:00.000000Z]

      assert Schedule.next_after("every 2 hours", @msk, first, first) ==
               ~U[2026-12-14 16:34:00.000000Z]

      # Far behind: the first step after the given time.
      assert Schedule.next_after("every 2 hours", @msk, first, ~U[2026-12-15 01:00:00Z]) ==
               ~U[2026-12-15 02:34:00.000000Z]
    end

    test "daily stays at wall time across DST changes" do
      # The day before New York's spring change (2026-03-08) and the day before autumn's (2026-11-01).
      sat = ~U[2026-03-07 14:00:00.000000Z]
      assert Schedule.next_after("daily 09:00", @ny, sat, sat) == ~U[2026-03-08 13:00:00.000000Z]

      assert Schedule.next_after("daily 09:00", @ny, sat, ~U[2026-03-08 13:00:00Z]) ==
               ~U[2026-03-09 13:00:00.000000Z]

      oct = ~U[2026-10-31 14:00:00.000000Z]
      assert Schedule.next_after("daily 09:00", @ny, oct, oct) == ~U[2026-11-01 14:00:00.000000Z]
      # In the spring gap: the end of the gap that day, the usual time the next.
      assert Schedule.next_after("daily 02:30", @ny, sat, sat) == ~U[2026-03-08 07:00:00.000000Z]

      assert Schedule.next_after("daily 02:30", @ny, sat, ~U[2026-03-08 07:00:00Z]) ==
               ~U[2026-03-09 06:30:00.000000Z]
    end

    test "every N hours is absolute time across DST" do
      before = ~U[2026-03-08 05:00:00.000000Z]

      assert Schedule.next_after("every 3 hours", @ny, before, before) ==
               ~U[2026-03-08 08:00:00.000000Z]
    end

    test "latest_by: the newest occurrence at or before now" do
      due = ~U[2026-12-10 06:00:00.000000Z]

      assert Schedule.latest_by("daily 09:00", @msk, due, ~U[2026-12-14 05:00:00Z]) ==
               ~U[2026-12-13 06:00:00.000000Z]

      assert Schedule.latest_by("daily 09:00", @msk, due, due) == due

      assert Schedule.latest_by("every 1 hours", @msk, due, ~U[2026-12-10 09:30:00Z]) ==
               ~U[2026-12-10 09:00:00.000000Z]
    end
  end

  test "describe" do
    assert Schedule.describe("every", "daily 09:00") == "каждый день в 09:00"
    assert Schedule.describe("every", "weekdays 08:15") == "по будням в 08:15"
    assert Schedule.describe("every", "weekly wed 10:00") == "каждую среду в 10:00"
    assert Schedule.describe("every", "weekly sun 10:00") == "каждое воскресенье в 10:00"
    assert Schedule.describe("every", "every 1 hours") == "каждый час"
    assert Schedule.describe("every", "every 6 hours") == "каждые 6 ч"
    assert Schedule.describe("once", "x") == "один раз"
  end
end
