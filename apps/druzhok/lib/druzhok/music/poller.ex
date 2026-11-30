defmodule Druzhok.Music.Poller do
  @moduledoc """
  Follows every unfinished song (`Druzhok.Music.sweep/0`) every 15 s, the
  first pass right after boot, so jobs a restart interrupted are picked up
  again. Runs in druzhok.service only (`Druzhok.Application`): a second poller
  in a one-off BEAM would deliver a song twice.
  """

  use GenServer
  require Logger

  @every_ms 15_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    send(self(), :tick)
    {:ok, nil}
  end

  @impl true
  def handle_info(:tick, state) do
    try do
      Druzhok.Music.sweep()
    rescue
      e -> Logger.error("[music] poller pass crashed: #{Exception.message(e)}")
    end

    Process.send_after(self(), :tick, Application.get_env(:druzhok, :music_poll_ms, @every_ms))
    {:noreply, state}
  end
end
