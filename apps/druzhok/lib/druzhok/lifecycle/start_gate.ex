defmodule Druzhok.Lifecycle.StartGate do
  @moduledoc """
  What stands between a controller and a bot start that needs new memory: up
  to `concurrency/0` starts at once (queue mode; one otherwise), and outside
  queue mode only with `start_min_free_mb` of `MemAvailable` left. Being
  refused is not a failure: the controller just tries again on its next tick,
  so there is no queue and no order. Every lock goes with its holder when that
  process dies.

  Two kinds of `:global` lock, each `{resource, caller pid}` (one requester
  may hold a resource several times, two different ones exclude each other):

  - a **start permit**, `{StartGate, {:permit, k}}`, held for the whole start
    (until READY). Queue mode takes the first free one of `1..concurrency()`;
    outside queue mode a start takes every permit (1..4), so it never runs
    beside a queue-mode start still in flight;
  - **admission**, `{StartGate, :admit}`, taken inside the permit and held
    only for the memory check, `admit` (the slot count and the row write that
    makes the bot a holder) and nothing else. Starters meet here within
    milliseconds of each other, so it is waited for briefly (`@admit_tries` x
    `@admit_wait_ms`), never unbounded: `Scheduler.room?/0` runs `systemctl`
    under it.

  Permit before admission, always: nothing takes admission first.

  In queue mode (`Lifecycle.Queue`) the memory check is skipped: `bot_slots`
  sized to the slice's `MemoryMax` already guarantees the memory, and the
  extra veto stalled the line (bot queue spec, "Slots").
  """

  alias Druzhok.Lifecycle.Queue

  @default_min_free_mb 900
  @max_concurrency 4
  @admit_tries 20
  @admit_wait_ms 25

  @doc """
  How many starts may run at once: Settings `start_concurrency` (app env
  `:lifecycle` key of the same name first) in queue mode, clamped to
  1..#{@max_concurrency}; anything but a positive integer is 1. Always 1
  outside queue mode, where the memory check reads `MemAvailable` before a
  start allocates and two side by side would both pass it.
  """
  def concurrency do
    if Queue.on?(), do: min(configured(), @max_concurrency), else: 1
  end

  defp configured do
    case opt(:start_concurrency) do
      n when is_integer(n) and n > 0 -> n
      _ -> Druzhok.Settings.positive_int("start_concurrency", 1)
    end
  end

  @doc "`fun.()` through the gate with nothing to admit: `with_slot(fn -> {:ok, nil} end, fn _ -> fun.() end)`."
  def with_slot(fun) when is_function(fun, 0),
    do: with_slot(fn -> {:ok, nil} end, fn _ -> fun.() end)

  @doc """
  `start.(value)` under a start permit, after `admit.()` returned
  `{:ok, value}` under admission too. `{:busy, :lock | {:memory, free_mb} |
  term}` without running `start`: no permit free, admission still held after
  the brief wait, too little memory, or what `admit` refused with.
  """
  def with_slot(admit, start) when is_function(admit, 0) and is_function(start, 1) do
    run = fn ->
      case admission(admit, @admit_tries) do
        {:ok, value} -> start.(value)
        {:busy, _} = busy -> busy
      end
    end

    permits = if Queue.on?(), do: :any, else: :all

    case with_permits(permits, run) do
      :aborted -> {:busy, :lock}
      result -> result
    end
  end

  # Queue mode: the first free permit of 1..concurrency(). Elsewhere: every
  # permit, nested, so any one held refuses the start.
  defp with_permits(:any, run), do: first_free(1, concurrency(), run)
  defp with_permits(:all, run), do: all_permits(1, run)

  defp first_free(k, n, _run) when k > n, do: :aborted

  defp first_free(k, n, run) do
    case :global.trans({{__MODULE__, {:permit, k}}, self()}, run, [node()], 0) do
      :aborted -> first_free(k + 1, n, run)
      result -> result
    end
  end

  defp all_permits(k, run) when k > @max_concurrency, do: run.()

  defp all_permits(k, run),
    do: :global.trans({{__MODULE__, {:permit, k}}, self()}, fn -> all_permits(k + 1, run) end, [node()], 0)

  defp admission(admit, tries) do
    inner = fn ->
      free = if Queue.on?(), do: nil, else: free_mb()
      if free && free < min_free_mb(), do: {:busy, {:memory, free}}, else: admit.()
    end

    case :global.trans({{__MODULE__, :admit}, self()}, inner, [node()], 0) do
      :aborted when tries > 1 ->
        Process.sleep(@admit_wait_ms)
        admission(admit, tries - 1)

      :aborted ->
        {:busy, :lock}

      result ->
        result
    end
  end

  # nil when there is no reading (macOS dev): the memory check passes.
  defp free_mb, do: Druzhok.MemInfo.available_mb(opt(:meminfo_path))

  @doc "The `MemAvailable` a start needs, in MB."
  def min_free_mb do
    case opt(:start_min_free_mb) do
      mb when is_integer(mb) -> mb
      _ -> Druzhok.Settings.positive_int("start_min_free_mb", @default_min_free_mb)
    end
  end

  defp opt(key), do: Keyword.get(Application.get_env(:druzhok, :lifecycle, []), key)
end
