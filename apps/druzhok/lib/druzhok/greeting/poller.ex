defmodule Druzhok.Greeting.Poller do
  @moduledoc """
  Sends a new bot's welcome when its owner's /start never reached druzhok
  (`Druzhok.Greeting`). Every 10 s, the first pass right after boot:

    * a row stuck in "sending" over 2 min (druzhok died mid-send) becomes
      "sent": it may have reached Telegram, so it is never sent again;
    * the note for the owner's reply is dropped 24 h after the welcome;
    * a webhook bot whose state is "new", whose owner has not written, that is
      active and not deleting, gets its welcome once its owner is proven to
      have pressed Start: a /start druzhok saw (`greeting_start_at`, under
      24 h old; sent at once), or Telegram accepting the owner's menu button
      (`cabinet_menu_set`, the row created 45 s to 24 h ago, so a slow
      /start gets 30 s to arrive first);
    * the same rows without that proof, under 24 h old, get their menu button
      retried (`Druzhok.Cabinet.sync/1`), at most once a minute each.

  Polling bots are left alone: druzhok sees none of their updates, so it
  cannot know whether the owner has written. Runs in druzhok.service only
  (`Druzhok.Application`).
  """

  use GenServer
  import Ecto.Query
  require Logger

  alias Druzhok.{Greeting, Instance, Repo}

  @every_ms 10_000
  @stuck_s 120
  @window_s 24 * 60 * 60
  @wait_s 45
  @sync_every_ms 60_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    send(self(), :tick)
    {:ok, %{synced: %{}}}
  end

  @impl true
  def handle_info(:tick, state) do
    state =
      try do
        run(state)
      rescue
        e ->
          Logger.error(
            "[greeting] poller pass failed: #{Exception.message(e) |> String.slice(0, 200)}"
          )

          state
      end

    Process.send_after(self(), :tick, @every_ms)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @doc false
  # One pass; `state.synced` is when each bot's menu button was last retried.
  def run(state, now \\ DateTime.utc_now()) do
    settle_stuck(now)
    drop_old_notes(now)
    Enum.each(due(now), &send_one/1)
    %{state | synced: retry_buttons(state.synced, now)}
  end

  defp settle_stuck(now) do
    stuck = DateTime.add(now, -@stuck_s, :second)

    {n, _} =
      from(i in Instance, where: i.greeting_state == "sending" and i.greeting_claimed_at < ^stuck)
      |> Repo.update_all(set: [greeting_state: "sent"])

    if n > 0, do: Logger.warning("[greeting] #{n} welcome(s) stuck in sending: counted as sent")
  end

  defp drop_old_notes(now) do
    old = DateTime.add(now, -@window_s, :second)

    from(i in Instance, where: i.greeting_reply_pending and i.greeted_at < ^old)
    |> Repo.update_all(set: [greeting_reply_pending: false])
  end

  defp waiting(now) do
    created_since = naive_ago(now, @window_s)

    from(i in Instance,
      where:
        i.greeting_state == "new" and is_nil(i.greeting_owner_spoke_at) and
          i.telegram_mode == "webhook" and i.active and not i.delete_requested and
          not is_nil(i.owner_telegram_id) and not is_nil(i.telegram_token),
      where: i.inserted_at > ^created_since or not is_nil(i.greeting_start_at)
    )
  end

  @doc false
  def due(now) do
    window = DateTime.add(now, -@window_s, :second)

    created_before = naive_ago(now, @wait_s)
    created_since = naive_ago(now, @window_s)

    from(i in waiting(now),
      where:
        i.greeting_start_at > ^window or
          (i.cabinet_menu_set and i.inserted_at < ^created_before and
             i.inserted_at > ^created_since),
      select: i.id
    )
    |> Repo.all()
  end

  # inserted_at is a naive UTC timestamp in seconds.
  defp naive_ago(now, seconds),
    do:
      now
      |> DateTime.add(-seconds, :second)
      |> DateTime.to_naive()
      |> NaiveDateTime.truncate(:second)

  defp send_one(id) do
    if Greeting.claim(id), do: Greeting.deliver(id)
  end

  defp retry_buttons(synced, now) do
    at = System.monotonic_time(:millisecond)

    ids =
      from(i in waiting(now),
        where: is_nil(i.greeting_start_at) and not i.cabinet_menu_set,
        select: i.id
      )
      |> Repo.all()

    Enum.reduce(ids, Map.take(synced, ids), fn id, acc ->
      case acc do
        %{^id => last} when at - last < @sync_every_ms ->
          acc

        _ ->
          Druzhok.Cabinet.sync(id)
          Map.put(acc, id, at)
      end
    end)
  end
end
