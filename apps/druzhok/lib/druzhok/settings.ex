defmodule Druzhok.Settings do
  use Ecto.Schema
  import Ecto.Changeset

  schema "settings" do
    field(:key, :string)
    field(:value, :string)

    timestamps()
  end

  def changeset(setting, attrs) do
    setting
    |> cast(attrs, [:key, :value])
    |> validate_required([:key])
    |> unique_constraint(:key)
  end

  # cleohub_notice is what bots answer to «что-то сломалось?» (`cleohub_notices`),
  # one line, set with `ops/druzhok settings set cleohub_notice=-` (stdin reads the first line
  # only), cleared with `cleohub_notice=`.
  # tts_default_model / tts_default_voice: the voice of a bot whose owner chose none
  # (`Druzhok.Speech.pair/2`); music_default_model: the song model a bot uses when it
  # names none, listed first (`Druzhok.Music`). Unset or unlisted falls to ruoc's first.
  # group_reading: `on`, or a comma-separated list of bot names, turns group reading
  # on for every bot or those (`Druzhok.GroupReading`); anything else is off. The CLI
  # applies a change at once (`GroupReading.apply_change/2`).
  # start_cpu_boost: `on`, or a comma-separated list of bot names, gives those gvisor bots
  # more CPU until READY at their next start (`Druzhok.CpuBoost`); anything else is off.
  # openai_api_key is read by nothing since voice answers moved to ruoc; it goes later.
  # ruoc_admin_host / ruoc_admin_token are read by nothing since partner
  # access (RUOC_PARTNER_TOKEN); they stay listed for a rollback to the
  # previous druzhok and go in a later release.
  @keys ~w(openai_api_key manager_bot_token operator_telegram_id
           ruoc_url ruoc_admin_host ruoc_admin_token ruoc_catalog_key fetch_secret bot_creation
           sleep_idle_minutes start_min_free_mb docs_min_free_mb ruoc_site_url
           group_rate_user_per_min group_rate_chat_per_hour
           app_bot_cap bot_slots start_concurrency slice_minutes max_bots min_free_disk_mb cleohub_notice
           bot_disk_mb bot_disk_files bot_disk_reserve_mb tts_default_model tts_default_voice music_default_model
           group_reading start_cpu_boost)
  @secret ~w(openai_api_key manager_bot_token ruoc_admin_token ruoc_catalog_key
             fetch_secret)

  @doc "The keys an operator sets (`ops/druzhok settings set`)."
  def keys, do: @keys

  @doc "The keys whose values are never shown whole."
  def secret_keys, do: @secret

  @doc "Setting value, or nil when unset or blank."
  def get(key) do
    case Druzhok.Repo.get_by(__MODULE__, key: key) do
      %{value: v} when is_binary(v) and v != "" -> v
      _ -> nil
    end
  end

  def set(key, value) do
    %__MODULE__{}
    |> changeset(%{key: key, value: value})
    |> Druzhok.Repo.insert(
      on_conflict: [set: [value: value, updated_at: DateTime.utc_now()]],
      conflict_target: :key
    )
  end

  @doc """
  Telegram user id of the platform operator, or nil. Hermes makes this id the
  slash-command admin on every bot; tenants get the user tier.
  """
  def operator_telegram_id do
    Application.get_env(:druzhok, :operator_telegram_id) || get("operator_telegram_id")
  end

  @doc """
  Shared secret ruoc-gateway presents to `POST /internal/fetch` (its
  `FETCH_SECRET`): env wins, otherwise `ops/druzhok settings`. Nil closes the endpoint.
  """
  def fetch_secret do
    Application.get_env(:druzhok, :fetch_secret) || get("fetch_secret")
  end

  @doc "Answered messages a minute one person may send in a group (default 5)."
  def group_rate_user_per_min, do: positive_int("group_rate_user_per_min", 5)

  @doc "Answered messages an hour one group may send (default 30)."
  def group_rate_chat_per_hour, do: positive_int("group_rate_chat_per_hour", 30)

  @doc "A positive integer setting, or `default` when unset or not one: a typo must not open a limit or close a gate."
  def positive_int(key, default) do
    case Integer.parse(get(key) || "") do
      {n, ""} when n > 0 -> n
      _ -> default
    end
  end

  @doc """
  Every bot's disk limit in MB (default 1024), or `:off`: then no bot should
  have one, an override included. Only the exact word `off` turns it off; unset
  or a typo is the default, so a typo cannot remove the limit.

  Changing it changes only what `Druzhok.DiskLimit.limit/1` answers. The limits
  already set on the host stay until `sudo ops/druzhok disk-apply` sets every
  bot's (or each bot's own next start or wake does), so turning limits off is
  this setting and then disk-apply.
  """
  def bot_disk_mb do
    if get("bot_disk_mb") == "off", do: :off, else: positive_int("bot_disk_mb", 1024)
  end

  @doc "Every bot's file-count limit at `bot_disk_mb` (default 100000); an override scales it."
  def bot_disk_files, do: positive_int("bot_disk_files", 100_000)

  @doc """
  MB the kernel allows each bot beyond its shown limit (default 256; `0` = none),
  hidden from owners: headroom so chat history stays writable for a while after
  files fill the shown limit (`Druzhok.DiskLimit.enforced/1`). A typo is the default.
  Like `bot_disk_mb`, it reaches the host through disk-apply or each bot's next start.
  """
  def bot_disk_reserve_mb do
    case Integer.parse(get("bot_disk_reserve_mb") || "") do
      {n, ""} when n >= 0 -> n
      _ -> 256
    end
  end

  @doc """
  Whether the filesystem with the tenant dirs had user quotas on at the last
  disk check: "on", "off", or nil on a host where they never were (dev, a box
  before its window). Kept by `Druzhok.DiskCheck`, not an operator key.
  """
  def disk_quota do
    if get("disk_quota_seen"), do: get("disk_quota")
  end

  @doc """
  Whether the superbot has stopped making bots for anyone but the operator.
  Set with `ops/druzhok settings set bot_creation=closed`; unset is open. Bots that exist keep running.
  """
  def bot_creation_closed?, do: get("bot_creation") == "closed"
end
