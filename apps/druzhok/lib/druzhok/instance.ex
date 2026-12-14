defmodule Druzhok.Instance do
  use Ecto.Schema
  import Ecto.Changeset

  schema "instances" do
    field(:name, :string)
    field(:app_account_id, :string)
    field(:app_consent, :boolean, default: true)
    field(:app_voice_replies, :boolean, default: false)
    field(:app_main_session, :string)
    field(:api_server_key, :string, redact: true)
    field(:ruoc_partner, :string, default: "main")
    field(:telegram_token, :string)
    field(:model, :string)
    field(:workspace, :string)
    field(:active, :boolean, default: true)
    field(:owner_telegram_id, :integer)
    field(:timezone, :string, default: "UTC")
    field(:language, :string, default: "ru")
    field(:tenant_key, :string)
    field(:mention_only, :boolean, default: false)
    field(:welcome_message, :string)
    field(:allowed_telegram_ids, :string)
    field(:allowed_telegram_chats, :string)
    field(:allow_all_telegram_users, :boolean, default: false)
    field(:trigger_name, :string)
    field(:image_model, :string)
    field(:group_shared_memory, :boolean, default: false)
    field(:website_hosting_enabled, :boolean, default: false)
    field(:image_gen_enabled, :boolean, default: false)
    # Plain reminders sent by druzhok (`Druzhok.Reminders`): the cleohub_reminder_* tools.
    field(:reminders_enabled, :boolean, default: false)
    field(:image_gen_model, :string)
    # «Картинки в группах»: draw and see photos in approved groups, while image_gen_enabled.
    field(:group_images_enabled, :boolean, default: true)
    # The owner's voice for voice answers (ruoc `/v1/audio/models` speech entry and
    # one of its voices); nil = the default (`Druzhok.Speech.pair/2`).
    field(:tts_model, :string)
    field(:tts_voice, :string)
    field(:ruoc_account_id, :string)
    field(:ruoc_api_key, :string)
    field(:memory_provider, :string, default: "mnemosyne")
    # Telegram delivery (Druzhok.Telegram.Webhook): "polling" or "webhook".
    field(:telegram_mode, :string, default: "polling")
    field(:telegram_webhook_secret, :string)
    field(:telegram_relay_paused_until, :utc_datetime)
    field(:telegram_relay_pause_reason, :string)
    # Lifecycle (sleep/wake spec, "Model"): requests, written by anyone...
    field(:start_seq, :integer, default: 0)
    field(:stop_seq, :integer, default: 0)
    field(:delete_requested, :boolean, default: false)
    field(:sleep_enabled, :boolean, default: true)
    # ...and what the controller did, written only by Druzhok.Lifecycle.Bot.
    field(:sleeping, :boolean, default: false)
    field(:applied_seq, :integer, default: 0)
    field(:stopped_seq, :integer, default: 0)
    field(:failed_seq, :integer, default: 0)
    field(:started_at, :utc_datetime)
    field(:started_mode, :string)
    # A private network for each bot (Druzhok.BotNet): what the running bot
    # was started with. The switch itself, net_isolated, is below.
    field(:started_net_isolated, :boolean, default: false)
    # Its own root image (Druzhok.BotRoot): the date the running bot was
    # started on, nil = the host's root. The choice itself, root_image, is below.
    field(:started_root_image, :string)
    # Its own gVisor sandbox (Druzhok.BotSandbox): the runtime the running bot
    # was started with, "native" or "gvisor". The choice itself, runtime, is below.
    field(:started_runtime, :string)
    # Group reading (Druzhok.GroupReading): whether the running bot was started
    # with it on. The switch itself is Settings `group_reading`.
    field(:started_group_reading, :boolean, default: false)
    field(:woke_at, :utc_datetime)
    field(:start_error, :string)
    field(:start_failed_at, :utc_datetime_usec)
    field(:start_failures, :integer, default: 0)
    field(:delete_error, :string)
    field(:delete_failed_at, :utc_datetime_usec)
    field(:delete_failures, :integer, default: 0)
    # Bot cabinet (Druzhok.Cabinet): "<bot_id>:<owner_tg_id>" of the last
    # binding ruoc accepted, the cabinet's address it returned, and whether
    # the owner's menu button was set for that binding.
    field(:cabinet_binding, :string)
    field(:cabinet_url, :string)
    field(:cabinet_menu_set, :boolean, default: false)
    field(:cabinet_off, :boolean, default: false)
    field(:support_notified_at, :utc_datetime_usec)
    # Unused since the first-tasks keyboard went (2026-12): kept, no migration.
    # Never in a cast list.
    field(:first_tasks_sent_at, :utc_datetime_usec)
    # A new bot's first message (Druzhok.Greeting): "new" (not decided yet, only
    # rows BotManager.insert/3 creates), "sending", "sent" or "skipped" (the
    # column default). Never in a cast list.
    field(:greeting_state, :string, default: "skipped")
    field(:greeting_start_at, :utc_datetime_usec)
    field(:greeting_owner_spoke_at, :utc_datetime_usec)
    field(:greeting_claimed_at, :utc_datetime_usec)
    field(:greeted_at, :utc_datetime_usec)
    field(:greeting_reply_pending, :boolean, default: false)
    # The bot's voice (Runtime.Hermes.Voice): its Telegram name, and the hash
    # of what druzhok last wrote to SOUL.md and AGENTS.md ("deleted" when the
    # migration removed AGENTS.md).
    field(:display_name, :string)
    # The character picked at creation (`Voice.soul_presets/0`), nil = none.
    field(:soul_preset, :string)
    field(:soul_sha256, :string)
    field(:soul_version, :integer)
    field(:agents_md_sha256, :string)
    # Panel controls (spec 2026-10-26-panel-controls-design.md): a save that
    # needs a restart bumps settings_seq; a successful start records the seq
    # it ran with. A delete started in the panel waits for the superbot tap.
    field(:settings_seq, :integer, default: 0)
    field(:settings_applied_seq, :integer, default: 0)
    field(:settings_saved_at, :utc_datetime_usec)
    field(:delete_confirm_token, :string)
    field(:delete_confirm_expires_at, :utc_datetime)
    # Disk limit (spec 2026-11-21-bot-disk-limit-design.md). `disk_mb` is the
    # operator's override of Settings `bot_disk_mb` (`ops/druzhok set`); the
    # rest is server-owned (`Druzhok.DiskCheck`) and never in a cast list:
    # nil | "80" | "full", when the operator was told about this full
    # episode, and what the last check read.
    field(:disk_mb, :integer)
    field(:disk_warned, :string)
    field(:disk_operator_alerted_at, :utc_datetime_usec)
    field(:disk_used_kb, :integer)
    field(:disk_limit_kb, :integer)
    field(:disk_files, :integer)
    field(:disk_file_limit, :integer)
    field(:disk_checked_at, :utc_datetime)
    # Its own netns at the next start (Druzhok.BotNet; `ops/druzhok set`, stored only).
    field(:net_isolated, :boolean, default: false)
    # Its own root image at the next start, a date `YYYYMMDD` (Druzhok.BotRoot;
    # `ops/druzhok set`, stored only); nil = the host's root.
    field(:root_image, :string)
    # Its runtime at the next start, "native" or "gvisor" (Druzhok.BotSandbox;
    # `ops/druzhok set`, stored only); gvisor needs root_image and net_isolated.
    field(:runtime, :string, default: "native")
    # Not stored: what setting `disk_mb` on the host answered in
    # `BotSettings.update/3` (`:ok`, `:no_user`, `:unknown`), for the CLI to say.
    field(:disk_limit_result, :any, virtual: true)
    # Which way BotSettings.update/3 saved it: :quiet (settings_seq) or :now.
    field(:settings_path, :any, virtual: true)

    timestamps()
  end

  @doc """
  The bot's numeric Telegram id: the part of its token before the colon. nil
  for a missing or malformed token. A token change changes it, and the next
  start rebinds the cabinet.
  """
  def telegram_bot_id(%__MODULE__{telegram_token: token}) when is_binary(token) do
    with [id, _secret] <- String.split(token, ":", parts: 2),
         {n, ""} when n > 0 <- Integer.parse(id) do
      n
    else
      _ -> nil
    end
  end

  def telegram_bot_id(_), do: nil

  # Hermes memory providers druzhok knows how to configure (Runtime.Hermes).
  @memory_providers ~w(builtin mnemosyne)
  def memory_providers, do: @memory_providers

  def changeset(instance, attrs) do
    instance
    |> cast(attrs, [
      :name,
      :telegram_token,
      :model,
      :workspace,
      :active,
      :owner_telegram_id,
      :timezone,
      :language,
      :tenant_key,
      :mention_only,
      :welcome_message,
      :allowed_telegram_ids,
      :allowed_telegram_chats,
      :allow_all_telegram_users,
      :trigger_name,
      :image_model,
      :group_shared_memory,
      :website_hosting_enabled,
      :image_gen_enabled,
      :reminders_enabled,
      :image_gen_model,
      :group_images_enabled,
      :tts_model,
      :tts_voice,
      :ruoc_account_id,
      :ruoc_api_key,
      :memory_provider,
      :telegram_mode,
      :telegram_webhook_secret,
      :telegram_relay_paused_until,
      :telegram_relay_pause_reason,
      :sleep_enabled,
      :display_name,
      :soul_preset,
      :disk_mb,
      :net_isolated,
      :root_image,
      :runtime
    ])
    |> validate_required([:name, :model, :workspace, :net_isolated])
    |> validate_number(:disk_mb, greater_than: 0)
    |> validate_format(:root_image, ~r/\A[0-9]{8}\z/, message: "must be a date YYYYMMDD")
    |> Druzhok.BotRoot.validate_netns()
    |> Druzhok.Telegram.Webhook.validate_isolation()
    |> validate_inclusion(:runtime, Druzhok.BotSandbox.runtimes())
    |> Druzhok.BotSandbox.validate()
    |> validate_inclusion(:memory_provider, @memory_providers)
    |> validate_inclusion(:soul_preset, Druzhok.Runtime.Hermes.Voice.soul_presets())
    |> validate_inclusion(:telegram_mode, Druzhok.Telegram.Webhook.modes())
    |> unique_constraint(:name)
  end

  def generate_tenant_key(name) do
    random = :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)
    "dk-#{name}-#{random}"
  end

  @doc "The initial group trigger, when the display name fits the panel limit."
  def trigger_from_display_name(name) when is_binary(name) do
    trimmed = String.trim(name)
    if trimmed != "" and String.length(trimmed) <= 32, do: trimmed
  end

  def trigger_from_display_name(_), do: nil

  def get_allowed_ids(instance) do
    case Map.get(instance, :allowed_telegram_ids) do
      nil -> []
      "" -> []
      json -> Jason.decode!(json) |> Enum.map(&to_string/1)
    end
  end

  def add_allowed_id(instance, user_id) do
    ids = get_allowed_ids(instance)
    user_id = to_string(user_id)

    if user_id in ids do
      {:ok, instance}
    else
      instance
      |> changeset(%{allowed_telegram_ids: Jason.encode!(ids ++ [user_id])})
      |> Druzhok.Repo.update()
    end
  end

  def remove_allowed_id(instance, user_id) do
    ids = get_allowed_ids(instance) |> Enum.reject(&(&1 == to_string(user_id)))

    instance
    |> changeset(%{allowed_telegram_ids: Jason.encode!(ids)})
    |> Druzhok.Repo.update()
  end
end
