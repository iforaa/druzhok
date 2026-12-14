defmodule Druzhok.Telegram.Inbox do
  @moduledoc """
  The `telegram_updates` queue: what Telegram pushed to druzhok for a
  webhook-mode bot, waiting for (or already handed to) the bot.

  A row is pending while `acked_at` is nil. The bot's 2xx sets it; a row that
  is dropped instead gets it too, with `dropped_reason`: `"rejected"` (the bot
  answered it with a 4xx other than 403/404/429), `"expired"` (waited past
  Telegram's own 24 h retention; group chatter, `wakes: false`, waits 7 days),
  `"mode_switch"` (dropped by a forced switch back to polling, or chatter when
  group reading went off, `Druzhok.GroupReading`), `"group_refused"` (its group was
  blocked or removed, `Druzhok.GroupChats`), `"chatter_cap"` (chatter past the
  newest 500 of its chat) or `"vote_cap"` (a vote past the bot's newest 2000).

  Votes (`poll` and `poll_answer` updates, `Druzhok.GroupChats.vote?/1`) are
  `wakes: false` too and wait 7 days like chatter, but they are not group chatter:
  they name no chat, so they are capped per bot, and a group reading switch
  (`drop_chatter/2`) keeps them.
  """

  use Ecto.Schema
  import Ecto.Query
  alias Druzhok.{Instance, Repo}

  # A vote row (`GroupChats.vote?/1`) in SQL: a top-level `poll` or `poll_answer`
  # key. A poll a person posted is `message.poll`, a message like any other.
  defmacrop vote(payload) do
    quote do
      fragment(
        "(json_type(?, '$.poll') IS NOT NULL OR json_type(?, '$.poll_answer') IS NOT NULL)",
        unquote(payload),
        unquote(payload)
      )
    end
  end

  schema "telegram_updates" do
    field(:instance_id, :integer)
    field(:update_id, :integer)
    field(:payload, :string)
    field(:received_at, :utc_datetime_usec)
    field(:acked_at, :utc_datetime_usec)
    field(:attempts, :integer, default: 0)
    field(:last_error, :string)
    field(:dropped_reason, :string)
    field(:wakes, :boolean, default: true)
  end

  @expire_after_s 24 * 60 * 60
  # Chatter (`wakes: false`) waits for the bot's next real wake, which can be days
  # away for a group that only talks among itself: with group reading on, the bot
  # reads it then as context. Bounded per chat instead.
  @chatter_expire_after_s 7 * 24 * 60 * 60
  @chatter_cap 500
  # Votes name no chat, so the per-chat cap cannot see them; a busy poll is bounded
  # per bot instead.
  @vote_cap 2000
  @prune_after_s 3 * 24 * 60 * 60

  @doc """
  Store one update for a bot that is in webhook mode *at the moment of the
  insert*: the mode check and the insert are one statement, so a concurrent
  switch to polling (`Webhook.set_mode/3`, which refuses while rows are
  pending) either sees this row or makes this insert a no-op. A row is never
  queued for a bot that already polls.

  A redelivery of an `update_id` already stored is a no-op, so Telegram
  retrying a late ack cannot queue a message twice. `wakes: false` marks an
  update that must not wake a sleeping bot (`Druzhok.Telegram.Addressed`).
  Returns `:ok` or `{:error, :not_webhook}`.
  """
  def enqueue(instance_id, update_id, payload, opts \\ [])
      when is_integer(update_id) and is_binary(payload) do
    wakes = Keyword.get(opts, :wakes, true)
    now = DateTime.utc_now()

    source =
      from(i in Instance,
        where: i.id == ^instance_id and i.telegram_mode == "webhook",
        select: %{
          instance_id: i.id,
          update_id: type(^update_id, :integer),
          payload: type(^payload, :string),
          received_at: type(^now, :utc_datetime_usec),
          attempts: 0,
          wakes: type(^wakes, :boolean)
        }
      )

    case Repo.insert_all(__MODULE__, source,
           on_conflict: :nothing,
           conflict_target: [:instance_id, :update_id]
         ) do
      {1, _} ->
        unless wakes, do: cap_quiet(instance_id, payload)
        :ok

      {0, _} -> if stored?(instance_id, update_id), do: :ok, else: {:error, :not_webhook}
    end
  end

  defp cap_quiet(instance_id, payload) do
    case Jason.decode(payload) do
      {:ok, %{} = update} ->
        if Druzhok.GroupChats.vote?(update),
          do: cap_votes(instance_id),
          else: cap_chatter(instance_id, update)

      _ ->
        :ok
    end
  end

  # Keeps the bot's newest @vote_cap pending vote rows; older ones are dropped.
  defp cap_votes(instance_id) do
    if count_rows(vote_rows(instance_id)) > @vote_cap do
      ids =
        from(u in vote_rows(instance_id),
          order_by: [desc: u.update_id],
          limit: 1_000_000,
          offset: @vote_cap,
          select: u.id
        )
        |> Repo.all()

      from(u in __MODULE__, where: u.id in ^ids and is_nil(u.acked_at))
      |> Repo.update_all(set: [acked_at: DateTime.utc_now(), dropped_reason: "vote_cap"])
    end

    :ok
  end

  # Keeps the newest @chatter_cap pending chatter rows of the new row's chat; older
  # ones are dropped. Counted for the bot first, so a quiet queue costs one count
  # (over its pending `wakes: false` rows, each payload read to tell votes apart).
  defp cap_chatter(instance_id, update) do
    with true <- count_rows(chatter_rows(instance_id)) > @chatter_cap,
         chat_id when is_integer(chat_id) <- chatter_chat(update) do
      ids =
        from(u in chatter_rows(instance_id),
          where:
            fragment(
                "coalesce(json_extract(?, '$.message.chat.id'), json_extract(?, '$.edited_message.chat.id'))",
                u.payload,
                u.payload
              ) == ^chat_id,
          order_by: [desc: u.update_id],
          limit: 1_000_000,
          offset: @chatter_cap,
          select: u.id
        )
        |> Repo.all()

      from(u in __MODULE__, where: u.id in ^ids and is_nil(u.acked_at))
      |> Repo.update_all(set: [acked_at: DateTime.utc_now(), dropped_reason: "chatter_cap"])
    end

    :ok
  end

  defp count_rows(query), do: from(u in query, select: count()) |> Repo.one()

  # The bot's pending `wakes: false` rows are its votes and its group chatter.
  defp vote_rows(instance_id), do: from(u in pending_quiet(instance_id), where: vote(u.payload))

  defp chatter_rows(instance_id),
    do: from(u in pending_quiet(instance_id), where: not vote(u.payload))

  defp pending_quiet(instance_id) do
    from(u in __MODULE__,
      where: u.instance_id == ^instance_id and is_nil(u.acked_at) and not u.wakes
    )
  end

  # Only a group message is ever stored as chatter (`Telegram.Addressed`); a vote
  # (`poll`, `poll_answer`) is `wakes: false` too but names no chat.
  defp chatter_chat(update) do
    get_in(update, ["message", "chat", "id"]) || get_in(update, ["edited_message", "chat", "id"])
  end

  defp stored?(instance_id, update_id) do
    from(u in __MODULE__, where: u.instance_id == ^instance_id and u.update_id == ^update_id)
    |> Repo.exists?()
  end

  @doc "The oldest pending row by Telegram's own order, or nil."
  def next_pending(instance_id) do
    from(u in __MODULE__,
      where: u.instance_id == ^instance_id and is_nil(u.acked_at),
      order_by: [asc: u.update_id],
      limit: 1
    )
    |> Repo.one()
  end

  @doc """
  The oldest pending row that may wake a sleeping bot, or nil: one marked
  `wakes`. A row that does not wake (group chatter a mention-only bot skips,
  which privacy mode off makes common) waits for the next real wake and is
  delivered then, in order, or expires unread at 7 days; it never wakes the bot
  or puts it in the queue's line on its own.
  """
  def next_waking(instance_id) do
    from(u in __MODULE__,
      where: u.instance_id == ^instance_id and is_nil(u.acked_at) and u.wakes,
      order_by: [asc: u.update_id],
      limit: 1
    )
    |> Repo.one()
  end

  @doc """
  `%{instance_id => received_at}` of every bot's oldest pending row that may
  wake it, by the rule of `next_waking/1`, in one query: the queue
  scheduler's line key for `:update`.
  """
  def oldest_waking do
    from(u in __MODULE__,
      where: is_nil(u.acked_at) and u.wakes,
      group_by: u.instance_id,
      select: {u.instance_id, min(u.received_at)}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  The last row handed to the bot (not dropped), or nil. Votes are left out: they
  name no chat, and the caller wants the chat that spoke last.
  """
  def last_delivered(instance_id) do
    from(u in __MODULE__,
      where:
        u.instance_id == ^instance_id and not is_nil(u.acked_at) and is_nil(u.dropped_reason) and
          not vote(u.payload),
      order_by: [desc: u.acked_at],
      limit: 1
    )
    |> Repo.one()
  end


  def ack(%__MODULE__{id: id}), do: set(id, acked_at: DateTime.utc_now())

  def reject(%__MODULE__{id: id}, error),
    do: set(id, acked_at: DateTime.utc_now(), dropped_reason: "rejected", last_error: trim(error))

  def record_failure(%__MODULE__{id: id}, error) do
    from(u in __MODULE__, where: u.id == ^id)
    |> Repo.update_all(inc: [attempts: 1], set: [last_error: trim(error)])

    :ok
  end

  defp set(id, fields) do
    from(u in __MODULE__, where: u.id == ^id) |> Repo.update_all(set: fields)
    :ok
  end

  defp trim(error), do: error |> to_string() |> String.slice(0, 200)

  def pending_count(instance_id) do
    from(u in __MODULE__,
      where: u.instance_id == ^instance_id and is_nil(u.acked_at),
      select: count()
    )
    |> Repo.one()
  end

  @doc "`%{instance_id => {pending rows, oldest received_at}}`."
  def pending_by_instance do
    from(u in __MODULE__,
      where: is_nil(u.acked_at),
      group_by: u.instance_id,
      select: {u.instance_id, {count(), min(u.received_at)}}
    )
    |> Repo.all()
    |> Map.new()
  end

  def drop_pending(instance_id, reason) do
    from(u in __MODULE__, where: u.instance_id == ^instance_id and is_nil(u.acked_at))
    |> Repo.update_all(set: [acked_at: DateTime.utc_now(), dropped_reason: reason])
  end

  @doc """
  Drops the bot's pending chatter (`wakes: false`) rows, votes kept: they are not
  chatter, and hermes reads them in either mode. Returns how many.
  """
  def drop_chatter(instance_id, reason) do
    {dropped, _} =
      chatter_rows(instance_id)
      |> Repo.update_all(set: [acked_at: DateTime.utc_now(), dropped_reason: reason])

    dropped
  end

  @doc "Drops the pending rows whose decoded update satisfies `fun`. Returns how many."
  def drop_pending_where(instance_id, fun, reason) do
    ids =
      from(u in __MODULE__,
        where: u.instance_id == ^instance_id and is_nil(u.acked_at),
        select: {u.id, u.payload}
      )
      |> Repo.all()
      |> Enum.filter(fn {_id, payload} ->
        case Jason.decode(payload) do
          {:ok, %{} = update} -> fun.(update)
          _ -> false
        end
      end)
      |> Enum.map(&elem(&1, 0))

    {dropped, _} =
      from(u in __MODULE__, where: u.id in ^ids and is_nil(u.acked_at))
      |> Repo.update_all(set: [acked_at: DateTime.utc_now(), dropped_reason: reason])

    dropped
  end

  @doc "Ids of the bots that have any rows, whatever their mode now."
  def instance_ids do
    from(u in __MODULE__, distinct: true, select: u.instance_id) |> Repo.all()
  end

  @doc """
  Expire pending rows older than 24 h (chatter and votes, `wakes: false`: 7 days) and
  delete handled rows older than 3 days. Returns `{expired, pruned}`.
  """
  def housekeep(instance_id, now \\ DateTime.utc_now()) do
    expire_before = DateTime.add(now, -@expire_after_s)
    chatter_expire_before = DateTime.add(now, -@chatter_expire_after_s)
    prune_before = DateTime.add(now, -@prune_after_s)

    {expired, _} =
      from(u in __MODULE__,
        where:
          u.instance_id == ^instance_id and is_nil(u.acked_at) and
            ((u.wakes and u.received_at < ^expire_before) or
               (not u.wakes and u.received_at < ^chatter_expire_before))
      )
      |> Repo.update_all(set: [acked_at: now, dropped_reason: "expired"])

    {pruned, _} =
      from(u in __MODULE__,
        where:
          u.instance_id == ^instance_id and not is_nil(u.acked_at) and u.acked_at < ^prune_before
      )
      |> Repo.delete_all()

    {expired, pruned}
  end
end
