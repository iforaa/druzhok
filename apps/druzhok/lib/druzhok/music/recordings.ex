defmodule Druzhok.Music.Recordings do
  @moduledoc """
  The owner's last recordings per bot, for a song «по записи» (Mureka's
  reference mode, spec `mureka-refs` §5). `DruzhokWebWeb.TelegramWebhookController`
  calls `note/2` for every update it queued, so only webhook bots have any.

  Kept: a private message from the bot's owner carrying a `voice`, an `audio`,
  or a `document` whose mime is `audio/*`. The last 3 per bot, newest
  `message_id` first; a `message_id` already kept, or older than all three
  kept, is ignored (Telegram retries and may deliver out of order), so a
  redelivery never refreshes the 2 h lifetime. In memory only: after a restart
  the owner is asked to send the recording again.

  One ETS table owned by this GenServer; writes go through it (one at a time,
  so two webhook deliveries never lose one another), reads go to the table.
  """

  use GenServer

  @table __MODULE__
  @keep 3
  @ttl_s 2 * 60 * 60
  @sweep_ms 10 * 60_000

  def keep, do: @keep

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Keep the recording in `update` when it is one (see the moduledoc) for bot
  `instance`. Never raises: a webhook must answer whatever happens here.
  """
  def note(%{id: id, owner_telegram_id: owner}, update) when is_integer(id) and is_integer(owner) do
    case recording(update, owner) do
      nil -> :ok
      rec -> GenServer.call(__MODULE__, {:put, id, rec})
    end
  catch
    :exit, _ -> :ok
  end

  def note(_instance, _update), do: :ok

  @doc "The `n`th latest live recording of bot `instance_id` (1 = the latest), or nil."
  def get(instance_id, n) when is_integer(n) and n >= 1 do
    instance_id |> list() |> Enum.at(n - 1)
  end

  @doc "The bot's live recordings, newest first."
  def list(instance_id) do
    cutoff = now() - ttl_s()
    instance_id |> stored() |> Enum.filter(&(&1.at > cutoff))
  end

  # Live and expired alike (the sweep drops the expired).
  defp stored(instance_id) do
    case :ets.lookup(@table, instance_id) do
      [{_, recs}] -> recs
      [] -> []
    end
  rescue
    ArgumentError -> []
  end

  defp ttl_s, do: Application.get_env(:druzhok, :music_recording_ttl_s, @ttl_s)

  @doc false
  def clear(instance_id), do: GenServer.call(__MODULE__, {:clear, instance_id})

  @doc false
  # The recording in an update, or nil.
  def recording(%{"message" => %{"chat" => %{"type" => "private"}, "from" => %{"id" => owner}} = msg}, owner) do
    with id when is_integer(id) <- msg["message_id"],
         {kind, %{"file_id" => file_id} = f} when is_binary(file_id) <- media(msg) do
      %{
        owner: owner,
        message_id: id,
        file_id: file_id,
        file_unique_id: f["file_unique_id"],
        kind: kind,
        mime: f["mime_type"],
        size: f["file_size"],
        duration: f["duration"],
        at: now()
      }
    else
      _ -> nil
    end
  end

  def recording(_update, _owner), do: nil

  defp media(%{"voice" => %{} = f}), do: {"voice", f}
  defp media(%{"audio" => %{} = f}), do: {"audio", f}

  defp media(%{"document" => %{"mime_type" => "audio/" <> _} = f}), do: {"document", f}

  defp media(_), do: nil

  # --- server ------------------------------------------------------------------

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, nil}
  end

  @impl true
  def handle_call({:put, id, rec}, _from, state) do
    # A redelivery is ignored even after it expired: it never comes back to life.
    entries = stored(id)
    same_owner = Enum.filter(entries, &(&1.owner == rec.owner))
    # Only a change of owner needs a lookup. A delayed webhook from the old
    # owner must not evict the new owner's recordings.
    stale = entries != [] and same_owner == [] and
      not match?(%{owner_telegram_id: owner} when owner == rec.owner, Druzhok.Repo.get(Druzhok.Instance, id))

    unless stale or Enum.any?(same_owner, &(&1.message_id == rec.message_id)) do
      cutoff = now() - ttl_s()
      kept =
        [rec | Enum.filter(same_owner, &(&1.at > cutoff))]
        |> Enum.sort_by(& &1.message_id, :desc)
        |> Enum.take(@keep)

      # Older than every one kept: nothing changes.
      if Enum.any?(kept, &(&1.message_id == rec.message_id)), do: :ets.insert(@table, {id, kept})
    end

    {:reply, :ok, state}
  end

  def handle_call({:clear, id}, _from, state) do
    :ets.delete(@table, id)
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    for {id, _} <- :ets.tab2list(@table) do
      case list(id) do
        [] -> :ets.delete(@table, id)
        live -> :ets.insert(@table, {id, live})
      end
    end

    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  defp now, do: System.os_time(:second)
end
