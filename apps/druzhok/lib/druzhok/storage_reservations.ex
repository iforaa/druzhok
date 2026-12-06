defmodule Druzhok.StorageReservations do
  @moduledoc """
  Space held for files a bot is about to download (bot storage spec D1.5,
  contract C2). Hermes asks before it downloads an incoming file
  (`POST /hooks/storage/reserve {"bytes"}`, twice the file: staging plus the
  retained copy) and releases the id when the download and capture are over.

  One GenServer, state per bot in memory:
  `%{bot_id => %{reading, read_at, pending: %{id => {kb, at}}}}`. A reserve
  takes a live reading (`DiskCheck.live/1`, which writes the row) when the last
  one is over 5 s old, drops pending entries over 5 min old, and grants when
  `used + pending + bytes ≤ shown limit` (`DiskLimit.shown/2`); no limit (quotas
  off, limit 0, a host without quotas) always grants. All calls go through the
  one process, so a burst of album parts for one bot is decided one at a time
  and cannot overshoot: a release also drops the cached reading, so the next
  reserve sees the file that just landed. A reading taken while downloads are
  in flight counts them twice (on the disk and pending): it errs toward refusing
  until they are released. One slow live reading delays every bot's reserve;
  a reserve that waited past hermes's 2 s gets `{:error, :late}` and holds
  nothing (hermes has already gone ahead), and past 15 s the caller gets
  `{:error, _}` (503, hermes allows). A failed live reading is `{:error, _}` (503: hermes
  allows). State is lost on a restart, toward allowing.
  """

  use GenServer
  require Logger

  alias Druzhok.{DiskCheck, DiskLimit, Instance}

  @read_every_ms 5_000
  @expire_ms 5 * 60 * 1000
  @call_timeout 15_000
  # Hermes waits 2 s for an answer, then downloads anyway: a reserve that has
  # waited longer in the queue is answered with an error, never granted, so no
  # hold is left under an id nobody got.
  @late_ms 2_000

  @type answer ::
          {:ok, id :: String.t(), used_kb :: non_neg_integer(), limit_kb :: pos_integer() | nil}
          | {:refused, used_kb :: non_neg_integer(), limit_kb :: pos_integer()}
          | {:error, term()}

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Reserves `bytes` for bot `inst`. `used_kb` in the answer counts the space
  already reserved for this bot's other downloads, so `limit − used` is what
  is free for this one.
  """
  @spec reserve(%Instance{}, non_neg_integer(), GenServer.server()) :: answer
  def reserve(%Instance{} = inst, bytes, server \\ __MODULE__)
      when is_integer(bytes) and bytes >= 0 do
    GenServer.call(server, {:reserve, inst, bytes, now_ms()}, @call_timeout)
  catch
    # A stalled reading (sudo, repquota, the database): 503, which hermes allows.
    :exit, reason -> {:error, {:exit, reason}}
  end

  @doc "Drops reservation `id` of bot `inst`, if it is there."
  def release(%Instance{id: bot_id}, id, server \\ __MODULE__) when is_binary(id) do
    GenServer.call(server, {:release, bot_id, id}, @call_timeout)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       bots: %{},
       clock: Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end),
       late_ms: Keyword.get(opts, :late_ms, @late_ms)
     }}
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  @impl true
  def handle_call({:reserve, inst, bytes, sent_at}, _from, state) do
    now = state.clock.()

    entry =
      state.bots |> Map.get(inst.id, %{reading: nil, read_at: nil, pending: %{}}) |> expire(now)

    case fresh_reading(entry, inst, now) do
      {:ok, entry} ->
        if now_ms() - sent_at > state.late_ms do
          Logger.warning("[storage] #{inst.name}: reserve answered too late, not granted")
          {:reply, {:error, :late}, put_bot(state, inst.id, entry, now)}
        else
          {answer, entry} = decide(entry, inst, bytes, now)
          {:reply, answer, put_bot(state, inst.id, entry, now)}
        end

      {:error, reason} ->
        Logger.warning(
          "[storage] #{inst.name}: no live reading: #{inspect(reason) |> String.slice(0, 160)}"
        )

        {:reply, {:error, reason}, put_bot(state, inst.id, entry, now)}
    end
  end

  def handle_call({:release, bot_id, id}, _from, state) do
    state =
      case state.bots[bot_id] do
        nil ->
          state

        # The released file is on the disk now, and the cached reading may be
        # from before it: the next reserve reads again.
        entry ->
          put_in(state, [:bots, bot_id], %{
            entry
            | pending: Map.delete(entry.pending, id),
              read_at: nil
          })
      end

    {:reply, :ok, state}
  end

  defp expire(entry, now),
    do: %{
      entry
      | pending: Map.reject(entry.pending, fn {_, {_, at}} -> now - at > @expire_ms end)
    }

  # `reading` is the shown one; `:none` = no limit to hold to.
  defp fresh_reading(%{read_at: at} = entry, _inst, now)
       when is_integer(at) and now - at <= @read_every_ms,
       do: {:ok, entry}

  defp fresh_reading(entry, inst, now) do
    case DiskCheck.live(inst) do
      {:ok, raw} -> {:ok, %{entry | reading: DiskLimit.shown(raw, inst), read_at: now}}
      other when other in [:off, :unknown] -> {:ok, %{entry | reading: :none, read_at: now}}
      {:error, reason} -> {:error, reason}
    end
  rescue
    # The row write in DiskCheck.live, say: one bot's failure must not take the
    # others' reservations down with the process.
    e -> {:error, {:raised, Exception.message(e)}}
  end

  defp decide(entry, inst, bytes, now) do
    kb = div(bytes + 1023, 1024)
    held = entry.pending |> Map.values() |> Enum.map(&elem(&1, 0)) |> Enum.sum()

    case entry.reading do
      %{limit_kb: limit, used_kb: used} when is_integer(limit) and limit > 0 ->
        used = (used || 0) + held

        if used + kb <= limit do
          grant(entry, kb, now, used, limit)
        else
          Logger.info("[storage] #{inst.name}: refused #{kb} KB (#{used} of #{limit} KB)")
          {{:refused, used, limit}, entry}
        end

      %{used_kb: used} ->
        grant(entry, kb, now, (used || 0) + held, nil)

      :none ->
        grant(entry, kb, now, held, nil)
    end
  end

  defp grant(entry, kb, now, used, limit) do
    id = "r_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    {{:ok, id, used, limit}, %{entry | pending: Map.put(entry.pending, id, {kb, now})}}
  end

  # Bots with nothing pending and an old reading are forgotten.
  defp put_bot(state, bot_id, entry, now) do
    bots =
      state.bots
      |> Map.put(bot_id, entry)
      |> Map.reject(fn {_, e} ->
        e.pending == %{} and (is_nil(e.read_at) or now - e.read_at > @expire_ms)
      end)

    %{state | bots: bots}
  end
end
