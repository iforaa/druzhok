defmodule Druzhok.Telegram.Webhook do
  @moduledoc """
  Per-bot Telegram delivery mode (docs/superpowers/specs/2026-10-20-telegram-webhook-relay-design.md).

  A bot in `"polling"` mode long-polls `getUpdates` itself. A bot in
  `"webhook"` mode runs hermes's PTB webhook server on `127.0.0.1:<port>`
  (on its own address, `Druzhok.BotNet`, when it runs in its own netns),
  registers `public_url/1` with Telegram on every connect, and receives its
  updates from `Druzhok.Telegram.Relay` out of the `telegram_updates` queue.

  Every bot gets a port (`20000 + id`; past id 999 only in its own netns,
  see `port/1`), polling ones too: `druzhok-ctl` turns
  it into the nftables `uid . port` element, so only the bot's own uid can
  answer druzhok from that port, and `Druzhok.Telegram.ListenerOwner` checks
  the listener's uid before the relay sends anything to it. Both are for bots
  in the host netns; one in its own netns has its address to itself.

  The relay pause is a column, not process state, so a one-off
  `ops/druzhok-run.sh` BEAM can pause and resume the relay that runs inside
  druzhok.service.
  """

  require Logger
  import Ecto.Query
  alias Druzhok.{Instance, Repo}
  alias Druzhok.Telegram.Inbox

  @port_base 20_000
  # Ports 20000-20999: the block checked free on the box (spec, "Port"). The
  # nft set and the systemd drop-in take any port, so raising this means
  # checking the next block is free first.
  @max_id 999
  @block 1000
  @path_prefix "/telegram/webhook/"
  @stop_pause_s 5 * 60

  @modes ~w(polling webhook)
  def modes, do: @modes

  def webhook?(instance), do: Map.get(instance, :telegram_mode) == "webhook"

  @doc """
  The webhook port the bot's next start listens on, or nil when it has none.
  Ids 1-999 get `20000 + id`, unique on the host. A bigger id gets
  `20000 + rem(id, 1000)`, shared with other bots, so only a bot whose next
  start puts it in its own netns (`BotNet.isolate?/1`) has one: it never
  binds loopback, and `validate_isolation/1` keeps it from going back there.
  """
  def port(%{id: id}) when is_integer(id) and id > 0 and id <= @max_id, do: @port_base + id

  def port(%{id: id} = instance) when is_integer(id) and id > @max_id do
    if Druzhok.BotNet.isolate?(instance), do: @port_base + rem(id, @block)
  end

  def port(_), do: nil

  @doc """
  The port the running bot listens on, for the relay: as `port/1`, but past id
  999 only when the bot was started in its own netns (`started_net_isolated`).
  nil until then, so the relay waits rather than post to someone's loopback.
  """
  def running_port(%{id: id}) when is_integer(id) and id > 0 and id <= @max_id,
    do: @port_base + id

  def running_port(%{id: id} = instance) when is_integer(id) and id > @max_id do
    if Map.get(instance, :started_net_isolated) == true and Druzhok.BotNet.addr(instance),
      do: @port_base + rem(id, @block)
  end

  def running_port(_), do: nil

  @doc """
  Changeset check: a bot numbered over 999 may not leave its own netns, since
  its port is unique only on its own address.
  """
  def validate_isolation(changeset) do
    import Ecto.Changeset

    id = get_field(changeset, :id)

    if is_integer(id) and id > @max_id and get_change(changeset, :net_isolated) == false do
      add_error(changeset, :net_isolated, "bot ids over #{@max_id} need net_isolated=true (their webhook port is unique only in their own netns)")
    else
      changeset
    end
  end

  def path(%{name: name}), do: @path_prefix <> name

  @doc """
  The URL hermes registers with Telegram (`setWebhook`). Its host is
  `BOT_WEBHOOK_HOST` when set, a brand-free name whose Caddy block passes only
  `/telegram/webhook/*` to druzhok (a bot can read its own webhook URL back
  from Telegram); else `PHX_HOST`. The panel stays on `PHX_HOST`. A change
  reaches each bot at its next start.
  """
  def public_url(instance), do: "https://" <> webhook_host() <> path(instance)

  defp webhook_host do
    case System.get_env("BOT_WEBHOOK_HOST") do
      host when host not in [nil, ""] -> host
      _ -> public_host()
    end
  end

  defp public_host,
    do: System.get_env("PHX_HOST") || Application.get_env(:druzhok, :public_host, "localhost")

  @doc """
  Whether Telegram can reach this druzhok (`PHX_HOST` or `:public_host` set).
  Without it the webhook URL is `https://localhost/...`, so new bots poll.
  """
  def public_host?,
    do:
      System.get_env("PHX_HOST") not in [nil, ""] or
        Application.get_env(:druzhok, :public_host) != nil

  def generate_secret, do: Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

  @doc """
  Switch a bot's mode. Telegram registration changes on its next `BotManager.restart/1`.
  Newly created bots are registered separately by `BotManager.create/2`, before their first start.
  Returns `{:ok, instance, dropped_count}`.

  Leaving webhook mode while updates are still queued would strand them (a
  polling bot cannot be relayed to), so it is refused unless `force: true`,
  which drops them and reports how many.
  """
  def set_mode(name, mode, opts \\ []) when mode in @modes do
    case Repo.get_by(Instance, name: name) do
      nil -> {:error, :not_found}
      instance -> do_set_mode(instance, mode, Keyword.get(opts, :force, false))
    end
  end

  defp do_set_mode(instance, "webhook", _force) do
    if port(instance) do
      secret = instance.telegram_webhook_secret || generate_secret()

      with {:ok, inst} <-
             save(instance, %{telegram_mode: "webhook", telegram_webhook_secret: secret}),
           do: {:ok, inst, 0}
    else
      {:error, {:id_out_of_range, instance.id}}
    end
  end

  defp do_set_mode(instance, "polling", false) do
    if to_polling_if_drained(instance.id),
      do: {:ok, Repo.get!(Instance, instance.id), 0},
      else: {:error, {:pending, Inbox.pending_count(instance.id)}}
  end

  # A row stored between the drop and the switch makes the switch a no-op;
  # drop again. Inbox.enqueue/3 stores nothing once the mode is polling.
  defp do_set_mode(instance, "polling", true), do: force_polling(instance.id, 0, 3)

  # Matches python-telegram-bot 22.8 Update.ALL_TYPES, used by Hermes.
  @allowed_updates ~w(message edited_message channel_post edited_channel_post inline_query chosen_inline_result callback_query shipping_query pre_checkout_query poll poll_answer my_chat_member chat_member chat_join_request chat_boost removed_chat_boost message_reaction message_reaction_count business_connection business_message edited_business_message deleted_business_messages purchased_paid_media managed_bot guest_message)
  @doc "Best-effort registration of a newly created webhook bot before its first start."
  def register_created(%{telegram_token: nil}), do: :ok
  def register_created(inst) do
    try do
      case Druzhok.Telegram.API.set_webhook(inst.telegram_token, %{
             url: public_url(inst),
             secret_token: inst.telegram_webhook_secret,
             allowed_updates: @allowed_updates
           }) do
        {:ok, _} -> :ok
        _ -> Logger.warning("[webhook] #{inst.name}: registration failed")
      end
    rescue
      _ -> Logger.warning("[webhook] #{inst.name}: registration failed")
    end

    :ok
  end

  defp force_polling(_id, _dropped, 0), do: {:error, :busy}

  defp force_polling(id, dropped, tries) do
    {n, _} = Inbox.drop_pending(id, "mode_switch")

    if to_polling_if_drained(id),
      do: {:ok, Repo.get!(Instance, id), dropped + n},
      else: force_polling(id, dropped + n, tries - 1)
  end

  # One statement, so it cannot interleave with Inbox.enqueue/3: either a row
  # committed first and this changes nothing, or the mode is polling first and
  # that insert stores nothing.
  defp to_polling_if_drained(id) do
    pending =
      from(u in Inbox, where: u.instance_id == parent_as(:instance).id and is_nil(u.acked_at))

    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    {n, _} =
      from(i in Instance, as: :instance, where: i.id == ^id and not exists(pending))
      |> Repo.update_all(set: [telegram_mode: "polling", updated_at: now])

    n == 1
  end

  defp save(instance, attrs), do: instance |> Instance.changeset(attrs) |> Repo.update()

  @doc """
  Hold delivery for a bot. `:stopping` and `:sleeping` (set by the lifecycle
  controller before it stops a unit) lift by themselves after 5 min if
  nothing clears them first; the relay's own faults pass their retry time.
  """
  def pause(instance_id, reason, seconds \\ @stop_pause_s) do
    until = DateTime.utc_now() |> DateTime.add(seconds) |> DateTime.truncate(:second)

    from(i in Instance, where: i.id == ^instance_id)
    |> Repo.update_all(
      set: [telegram_relay_paused_until: until, telegram_relay_pause_reason: to_string(reason)]
    )

    :ok
  end

  @doc """
  Clear any pause, `wrong_owner` included: a manual operator override
  (`druzhok-run.sh`). A fault that is still there pauses again on the next
  attempt. The lifecycle controller uses `resume_if/2` and `resume_except/2`.
  """
  def resume(instance_id) do
    from(i in Instance, where: i.id == ^instance_id)
    |> Repo.update_all(set: [telegram_relay_paused_until: nil, telegram_relay_pause_reason: nil])

    :ok
  end

  @doc """
  Clear the pause only if it was set for `reason`: the lifecycle controller
  lifts its own `:stopping`/`:sleeping` holds without touching one the relay
  set meanwhile.
  """
  def resume_if(instance_id, reason) do
    reason = to_string(reason)

    from(i in Instance, where: i.id == ^instance_id and i.telegram_relay_pause_reason == ^reason)
    |> Repo.update_all(set: [telegram_relay_paused_until: nil, telegram_relay_pause_reason: nil])

    :ok
  end

  @doc "Clear any pause except one set for `reason` (a successful start keeps `:wrong_owner`)."
  def resume_except(instance_id, reason) do
    reason = to_string(reason)

    from(i in Instance,
      where:
        i.id == ^instance_id and
          (is_nil(i.telegram_relay_pause_reason) or i.telegram_relay_pause_reason != ^reason)
    )
    |> Repo.update_all(set: [telegram_relay_paused_until: nil, telegram_relay_pause_reason: nil])

    :ok
  end

  @doc "`{reason, until}` while paused, else nil."
  def paused(%{
        telegram_relay_paused_until: %DateTime{} = until,
        telegram_relay_pause_reason: reason
      }) do
    if DateTime.compare(until, DateTime.utc_now()) == :gt, do: {reason, until}, else: nil
  end

  def paused(_), do: nil
end
