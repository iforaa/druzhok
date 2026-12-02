defmodule Druzhok.Music.Poller do
  @moduledoc """
  Two independent ticks, each run in its own task so neither waits for the
  other:

    * every 15 s, `Druzhok.Music.sweep/0` follows every unfinished song (the
      first pass right after boot, so jobs a restart interrupted are picked
      up again); a slow delivery can hold it for minutes;
    * every 5 s, `Druzhok.Music.send_due/0` sends the «Оплатить» message of
      a song no turn-complete sent within 20 s of the request.

  A tick that is still running when its next one is due is not started twice.
  Runs in druzhok.service only (`Druzhok.Application`): a second poller in a
  one-off BEAM would deliver a song twice.
  """

  use GenServer
  require Logger

  @sweep_ms 15_000
  @pay_ms 5_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    send(self(), {:tick, :sweep})
    send(self(), {:tick, :pay})
    {:ok, %{sweep: nil, pay: nil}}
  end

  @impl true
  def handle_info({:tick, which}, state) do
    task = Task.Supervisor.async_nolink(Druzhok.Music.TaskSup, fn -> run(which) end)
    {:noreply, Map.put(state, which, task.ref)}
  end

  # A task's result, then its :DOWN: the next tick is scheduled once it ended.
  def handle_info({ref, _result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finished(state, ref)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    Logger.error("[music] poller task died: #{inspect(reason) |> String.slice(0, 200)}")
    {:noreply, finished(state, ref)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp finished(state, ref) do
    case Enum.find(state, fn {_which, r} -> r == ref end) do
      {which, _} ->
        Process.send_after(self(), {:tick, which}, every(which))
        Map.put(state, which, nil)

      nil ->
        state
    end
  end

  defp run(:sweep), do: guarded(:sweep, &Druzhok.Music.sweep/0)
  defp run(:pay), do: guarded(:pay, &Druzhok.Music.send_due/0)

  defp guarded(which, fun) do
    fun.()
  rescue
    e -> Logger.error("[music] poller #{which} pass crashed: #{Exception.message(e)}")
  end

  defp every(:sweep), do: Application.get_env(:druzhok, :music_poll_ms, @sweep_ms)
  defp every(:pay), do: Application.get_env(:druzhok, :music_pay_poll_ms, @pay_ms)
end
