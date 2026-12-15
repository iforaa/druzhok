defmodule Druzhok.BotManager do
  @moduledoc """
  Top-level API for bot lifecycle. `start/restart/stop/delete` record a
  request in the instance row; `Druzhok.Lifecycle` (one controller per bot in
  druzhok.service) carries it out, using `prepare_start/1` for the env and
  config files and `destroy_instance/1` for a delete.
  """

  import Ecto.Query, only: [from: 2]
  alias Druzhok.{Instance, Repo}
  alias Druzhok.Runtime.Hermes
  require Logger

  @doc """
  Create a stopped bot. `{:error, :name_taken}` when the name exists: two
  usernames can derive the same name (`@foo_bot`, `@fooBot`), and the check
  comes before the ruoc account so a refusal spends no invite.

  One create per name at a time: the lock is held from the name check through
  the insert, so a second create of the name waits, then sees `:name_taken`
  and never calls ruoc (whose 409 + key reissue would revoke the first one's
  key).

  The new row gets its isolation from `Druzhok.NewBotIsolation.attrs/0`, asked
  before ruoc: `{:error, :isolation_unavailable}` when prod wants isolation and
  the host cannot give it (no row, no account, no invite spent).
  """
  def create(name, opts) do
    :global.trans({{:bot_create, name}, self()}, fn ->
      with :ok <- name_free(name),
           {:ok, isolation} <- Druzhok.NewBotIsolation.attrs(),
           :ok <- check_app_port(opts[:app_account_id], isolation),
           {:ok, opts} <- provision_ruoc(name, Map.new(opts)) do
        do_create(name, Map.put(opts, :isolation, isolation))
      end
    end)
  end

  defp check_app_port(nil, _), do: :ok
  defp check_app_port(_, isolation), do: Druzhok.AppPort.check_next(isolation)

  defp name_free(name) do
    if Repo.exists?(from(i in Instance, where: i.name == ^name)),
      do: {:error, :name_taken},
      else: :ok
  end

  # Once ruoc-gateway is configured every new bot gets its own account there
  # before anything is written locally, so a failed provision leaves no row.
  # Funding is ruoc's business: the account joins the operator's default plan
  # on creation and its first period is granted there.
  defp provision_ruoc(name, opts) do
    cond do
      opts[:ruoc_api_key] ->
        {:ok, opts}

      opts[:app_account_id] || Druzhok.Ruoc.configured?() ->
        label = ruoc_label(name, opts[:owner_telegram_id])
        partner = if opts[:app_account_id], do: "app", else: "main"
        ref = external_ref(name, opts[:owner_telegram_id], opts[:app_account_id])

        case Druzhok.Ruoc.create_account(label, ref, partner: partner, invite: opts[:invite]) do
          {:ok, %{account_id: id, api_key: key}} ->
            {:ok,
             opts
             |> Map.merge(%{ruoc_account_id: id, ruoc_api_key: key})
             |> Map.update(:model, Druzhok.Ruoc.default_model(), &Druzhok.Ruoc.remap_model/1)}

          {:error, {:invite, _} = refused} ->
            # The gate held: no account, no row, and the person is told the
            # code did not work. Not logged as an error — it is theirs to fix.
            {:error, refused}

          {:error, :ruoc_quota} ->
            # Druzhok.Ruoc logged it for the operator; the superbot says so.
            {:error, :ruoc_quota}

          {:error, reason} ->
            Logger.error("ruoc account for #{name} failed: #{reason}")
            {:error, "ruoc-gateway account creation failed: #{reason}"}
        end

      true ->
        {:ok, opts}
    end
  end

  defp do_create(name, opts) do
    if blank?(opts[:telegram_token]) and is_nil(opts[:app_account_id]) do
      {:error, "telegram token required"}
    else
      # Only the path: the dir is made at the first start (`prepare_start/1`).
      workspace = Path.join([data_root_base(), name, "workspace"])

      case insert(name, opts, workspace) do
        {:ok, instance} ->
          use_webhook(instance)
          admit_owner(opts)
          # The row is created stopped and the caller asks for the start, so
          # a slow or failed first start is never a creation error.
          {:ok, %{name: name, model: instance.model}}

        error ->
          error
      end
    end
  end

  defp blank?(v), do: v in [nil, ""]

  # Seed files (config.yaml, SOUL.md) are written at start
  # (`prepare_start/1`); here the row, stopped until a start is asked for.
  # `name_free/1` ran first; the unique index answers a race. New bots run on
  # Moscow time with pictures and websites on (ruoc's default image model); the
  # schema defaults stay, so rows made before keep theirs.
  defp insert(name, opts, workspace) do
    app = opts[:app_account_id]
    # greeting_state "new": only a bot created here is greeted (Druzhok.Greeting).
    %Instance{app_account_id: app, ruoc_partner: if(app, do: "app", else: "main"),
      api_server_key: app && Druzhok.AppPort.key(), greeting_state: "new"}
    |> Instance.changeset(%{
      name: name,
      telegram_token: opts[:telegram_token],
      model: opts[:model] || "default",
      workspace: workspace,
      tenant_key: Instance.generate_tenant_key(name),
      language: opts[:language] || "ru",
      owner_telegram_id: opts[:owner_telegram_id],
      mention_only: opts[:mention_only] || false,
      allow_all_telegram_users: opts[:allow_all_telegram_users] || false,
      ruoc_account_id: opts[:ruoc_account_id],
      ruoc_api_key: opts[:ruoc_api_key],
      display_name: opts[:display_name],
      trigger_name: Instance.trigger_from_display_name(opts[:display_name]),
      soul_preset: opts[:soul_preset],
      timezone: "Europe/Moscow",
      image_gen_enabled: true,
      website_hosting_enabled: true,
      active: false
    }
    |> Map.merge(opts[:isolation] || %{}))
    |> insert_with_port(app)
  end

  defp insert_with_port(changeset, nil), do: Repo.insert(changeset)

  # A Telegram creation can take the predicted id while ruoc provisions.
  defp insert_with_port(changeset, _account) do
    Repo.transaction(fn ->
      case Repo.insert(changeset) do
        {:ok, bot} -> if Druzhok.AppPort.port(bot), do: bot, else: Repo.rollback(:no_slots)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc "Every bot, running ones first."
  def list, do: Repo.all(from(i in Instance, order_by: [desc: i.active, asc: i.name]))

  @doc """
  Ask for a fresh start with what is in the row now (also wakes an asleep
  bot; in queue mode, puts it in the line). Start and restart are the same request: `active = true` and
  `start_seq + 1`. The lifecycle controller in druzhok.service carries it out
  (`Druzhok.Lifecycle`). With `wait: true`, returns once it is done:
  `{:ok, name}`, `{:error, reason}` for a failed start of this request, or
  `{:error, :timeout}`.

  In queue mode (`Lifecycle.Queue`) a start of a stopped or new bot also writes
  `sleeping`, so the bot waits in the line for a slot like any other wake
  instead of taking one; a restart of an awake bot keeps its slot. With
  `wait: true` a bot still in the line ends in `{:error, :timeout}` while its
  request stays queued.
  """
  def start(name, opts \\ []) do
    changes =
      if Druzhok.Lifecycle.Queue.on?() do
        # In SQL a SET reads the row as it was: `active` here is before the update.
        fn q ->
          from(i in q,
            update: [
              set: [
                active: true,
                sleeping: fragment("CASE WHEN ? THEN ? ELSE 1 END", i.active, i.sleeping)
              ],
              inc: [start_seq: 1]
            ]
          )
        end
      else
        [set: [active: true], inc: [start_seq: 1]]
      end

    case bump(name, changes, :start_seq) do
      nil ->
        {:error, :not_found}

      {id, seq} ->
        Druzhok.Lifecycle.Scheduler.poke()
        if opts[:wait], do: wait_started(id, name, seq, opts), else: {:ok, name}
    end
  end

  def restart(name, opts \\ []), do: start(name, opts)

  @doc """
  A restart only of an awake bot: one conditional update (`active`, not
  `sleeping`, not deleting), so it never wakes, starts or puts in the line a
  bot that went to sleep or was stopped since the caller looked.
  `{:ok, name}` or `:not_awake`.
  """
  def restart_awake(name) do
    awake = fn q ->
      from(i in q,
        where: i.active and not i.sleeping and not i.delete_requested,
        update: [inc: [start_seq: 1]]
      )
    end

    case bump(name, awake, :start_seq) do
      nil ->
        :not_awake

      {_id, _seq} ->
        Druzhok.Lifecycle.Scheduler.poke()
        {:ok, name}
    end
  end

  @doc """
  Ask for the bot to stop and stay stopped (`active = false`). The relay
  holds its updates at once; the controller pauses, drains and stops the unit.
  With `wait: true`, returns `:ok` once the controller has acknowledged it.
  """
  def stop(name, opts \\ []) do
    case bump(name, [set: [active: false], inc: [stop_seq: 1]], :stop_seq) do
      nil -> :ok
      {id, seq} -> if opts[:wait], do: wait_stopped(id, seq, opts), else: :ok
    end
  end

  # One update, then a poke. Returns {id, value of `field` after it}.
  # `changes` is update_all's keyword list, or a function that puts an
  # `update:` with expressions into the query.
  defp bump(name, changes, field) do
    query = from(i in Instance, where: i.name == ^name, select: {i.id, field(i, ^field)})

    {query, changes} =
      if is_function(changes, 1), do: {changes.(query), []}, else: {query, changes}

    case Repo.update_all(query, changes) do
      {1, [{id, seq}]} ->
        Druzhok.Lifecycle.poke(id)
        {id, seq}

      _ ->
        nil
    end
  end

  defp wait_started(id, name, seq, opts) do
    wait_for(id, opts, fn
      nil -> {:error, :not_found}
      %Instance{applied_seq: a} when a >= seq -> {:ok, name}
      %Instance{failed_seq: f, start_error: err} when f >= seq -> {:error, err}
      _ -> nil
    end)
  end

  defp wait_stopped(id, seq, opts) do
    wait_for(id, opts, fn
      nil -> :ok
      %Instance{stopped_seq: s} when s >= seq -> :ok
      _ -> nil
    end)
  end

  defp wait_for(id, opts, done) do
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, wait_timeout())
    poll(id, deadline, done)
  end

  defp poll(id, deadline, done) do
    case done.(Repo.get(Instance, id)) do
      nil ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, :timeout}
        else
          Process.sleep(wait_poll_ms())
          poll(id, deadline, done)
        end

      result ->
        result
    end
  end

  defp wait_timeout, do: Application.get_env(:druzhok, :lifecycle_wait_ms, 120_000)
  defp wait_poll_ms, do: Application.get_env(:druzhok, :lifecycle_wait_poll_ms, 250)

  @doc false
  # The start action's file work, run by the controller before Host.start:
  # workspace seed files and config.yaml. Returns `{env, data_root}`.
  def prepare_start(%Instance{} = instance) do
    # One reading of the switch for the env and the config both.
    instance = Druzhok.GroupReading.resolve(instance)
    env = Hermes.base_env(instance) |> Map.merge(Hermes.env_vars(instance))
    data_root = Hermes.data_root(instance)

    # The bot's user and its dir come first: the files below are written as
    # that user.
    case Druzhok.Host.prepare(instance.name, env, data_root) do
      :ok -> :ok
      {:error, reason} -> raise "cannot prepare #{instance.name}: #{inspect(reason)}"
    end

    write_workspace_files(data_root, Hermes.workspace_files(instance))

    # Hermes runs in the workspace (terminal.cwd); a tenant can leave a file
    # or a link there.
    case Druzhok.TenantFiles.ensure_dir(data_root, ["workspace"]) do
      {:ok, _} -> :ok
      {:error, reason} -> raise "cannot use workspace in #{data_root}: #{inspect(reason)}"
    end

    # The operator is the hermes slash-command admin on every bot
    # (Runtime.Hermes.sync_config/2), and what the model can do (photos, its
    # context window) comes from ruoc's catalogue; the instance row carries
    # neither.
    model = instance.model || Druzhok.Ruoc.default_model()

    Hermes.sync_config(
      instance
      |> Map.put(:operator_telegram_id, Druzhok.Settings.operator_telegram_id())
      |> Map.put(:model_facts, Druzhok.Ruoc.model_facts(model)),
      data_root
    )

    {env, data_root}
  end

  @doc """
  Turn the image tool on or off and name the ruoc image model (nil = ruoc's
  default). A row update only: the caller restarts when `enabled?` changed,
  since only the on/off state reaches hermes's config.
  """
  def update_image_gen(name, enabled?, model) when is_boolean(enabled?) do
    case Repo.get_by(Instance, name: name) do
      nil ->
        {:error, :not_found}

      inst ->
        inst
        |> Instance.changeset(%{image_gen_enabled: enabled?, image_gen_model: model})
        |> Repo.update()
    end
  end

  @doc """
  Ask for the bot to be deleted: stop and remove its unit and user, wipe its
  on-disk data dir (config, SOUL, memory, history, logs), release its
  Telegram token to the pool, suspend its ruoc account and drop the row.
  Irreversible. The controller does it (`destroy_instance/1`); with
  `wait: true`, returns `:ok` once the row is gone, or `{:error, reason}`
  at the first failed attempt after this request (the controller retries it
  on its backoff).
  """
  def delete(name, opts \\ []) do
    query = from(i in Instance, where: i.name == ^name, select: {i.id, i.delete_failures})

    case Repo.update_all(query, set: [active: false, delete_requested: true]) do
      {1, [{id, failures}]} ->
        Druzhok.Lifecycle.poke(id)
        if opts[:wait], do: wait_deleted(id, failures || 0, opts), else: :ok

      _ ->
        :ok
    end
  end

  defp wait_deleted(id, failures, opts) do
    wait_for(id, opts, fn
      nil -> :ok
      %Instance{delete_failures: n, delete_error: err} when n > failures -> {:error, err}
      _ -> nil
    end)
  end

  @doc false
  # Rule 3 of the controller, once the unit is stopped. Every step is
  # idempotent, so a controller that died part way, or a retry after a failed
  # suspend, simply runs it again. A suspend that fails keeps the row, so the
  # live account stays visible and the delete is retried.
  def destroy_instance(%Instance{} = instance) do
    with :ok <- destroy_host(instance),
         :ok <- wipe_data_dir(instance),
         :ok <- delete_sites(instance),
         :ok <- suspend_ruoc(instance) do
      Repo.delete(instance, stale_error_field: :id)
      :ok
    end
  end

  # What the ruoc console shows for the account: the bot name and, when
  # known, the owner's Telegram id so a top-up request can be matched.
  def ruoc_label(name, nil), do: "druzhok:" <> name
  def ruoc_label(name, owner_id), do: "druzhok:#{name} tg:#{owner_id}"

  @doc """
  The partner reference of a bot's ruoc account: deterministic, the same rule
  as `ruocd partner adopt`. At most one active account holds it.
  """
  def external_ref(name, owner_id, app_account_id \\ nil)
  def external_ref(name, owner_id, nil), do: "#{name}:#{owner_id || "-"}"
  def external_ref(name, _, app_account_id), do: "#{name}:app:#{app_account_id}"

  # Creating a bot is what admission means. With a code the hint is its first
  # characters; without one (the operator, a grandfathered owner, a recreate)
  # the row says "owner" so the console can tell the two apart.
  defp admit_owner(%{owner_telegram_id: owner} = opts) when is_integer(owner) do
    hint = if code = opts[:invite], do: String.slice(code, 0, 4), else: "owner"
    Druzhok.Admissions.admit(owner, hint)
  end

  defp admit_owner(_), do: :ok

  # Telegram bots on prod sleep with a relay. App-only bots sleep without one. A failure leaves the
  # new bot polling, which still works, so it is not a creation error.
  defp use_webhook(%{telegram_token: nil}), do: :ok
  defp use_webhook(instance) do
    if Druzhok.Telegram.Webhook.public_host?() do
      case Druzhok.Telegram.Webhook.set_mode(instance.name, "webhook") do
        {:ok, inst, _} -> Druzhok.Telegram.Webhook.register_created(inst)
        error -> Logger.warning("#{instance.name} stays on polling: #{inspect(error)}")
      end
    end
  end

  # Before the suspend: the panel promises that deleting a bot removes its site,
  # and a suspended account's pages only stop being served, they stay on disk and
  # keep the slug.
  defp delete_sites(%Instance{ruoc_account_id: id, ruoc_partner: partner}) when is_binary(id) and id != "" do
    case Druzhok.Ruoc.delete_account_sites(id, partner) do
      :ok -> :ok
      {:error, reason} -> {:error, {:ruoc_sites, reason}}
    end
  end

  defp delete_sites(_), do: :ok

  # The ruoc account is suspended, never deleted, so its usage keeps its
  # explanation.
  defp suspend_ruoc(%Instance{ruoc_account_id: id, ruoc_partner: partner}) when is_binary(id) and id != "" do
    case Druzhok.Ruoc.suspend(id, partner) do
      :ok -> :ok
      {:error, reason} -> {:error, {:ruoc_suspend, reason}}
    end
  end

  defp suspend_ruoc(_), do: :ok

  # A bot whose user or data stays behind is not deleted: the row is kept and
  # the delete tried again, or a later bot of the same name would start with
  # this one's memory.
  defp destroy_host(instance) do
    case Druzhok.Host.destroy(instance.name) do
      :ok -> :ok
      {:error, reason} -> {:error, {:host_destroy, reason}}
    end
  end

  defp wipe_data_dir(instance) do
    data_root = Hermes.data_root(instance)

    if safe_to_wipe?(data_root) do
      case Druzhok.Host.wipe(instance.name, data_root) do
        :ok ->
          Logger.info("Wiped data dir for #{instance.name}: #{data_root}")
          :ok

        {:error, reason} ->
          Logger.error("Failed to wipe #{data_root}: #{inspect(reason)}")
          {:error, {:wipe, reason}}
      end
    else
      Logger.warning(
        "Refusing to wipe unsafe data dir for #{instance.name}: #{inspect(data_root)}"
      )

      :ok
    end
  end

  # Only ever remove a path that sits strictly *under* the configured data
  # root — never the root itself, "/", a blank, or anything outside it. Guards
  # against a malformed instance.workspace nuking something unexpected.
  def safe_to_wipe?(nil), do: false
  def safe_to_wipe?(""), do: false

  def safe_to_wipe?(path) when is_binary(path) do
    root = data_root_base()
    abs = Path.expand(path)
    abs not in ["/", root] and String.starts_with?(abs <> "/", root <> "/")
  end

  def safe_to_wipe?(_), do: false

  @doc """
  Canonical host path under which every bot's data dir lives
  (`<data_root_base>/<bot>/workspace/...`).
  """

  def data_root_base do
    (System.get_env("DRUZHOK_DATA_ROOT") || Application.get_env(:druzhok, :data_root_default))
    |> Path.expand()
  end

  @doc "A bot's tenant dir, `<data_root_base>/<name>` (its HERMES_HOME)."
  def tenant_dir(bot_name) when is_binary(bot_name), do: Path.join(data_root_base(), bot_name)

  @doc "Unit/process state as a string: active | activating | restarting | stopping | inactive | failed | unknown"
  def status(name), do: name |> Druzhok.Host.status() |> Atom.to_string()

  @doc "Run a command inside the bot's environment. Returns `{output, exit_code}`."
  def exec(name, args) when is_list(args), do: Druzhok.Host.exec(name, args)

  # Through TenantFiles: the bot owns its data root and could leave a symlink
  # (even a dangling one) where a seed goes. A refused write is never
  # followed; it fails the start, which the controller records and retries.
  defp write_workspace_files(data_root, files) do
    for entry <- files do
      {rel_path, content, mode} =
        case entry do
          {p, c} -> {p, c, :always}
          {p, c, m} -> {p, c, m}
        end

      case Druzhok.TenantFiles.write(data_root, Path.split(rel_path), content,
             create: mode == :create_only
           ) do
        :ok ->
          :ok

        {:ok, :exists} ->
          :ok

        {:error, reason} ->
          raise "cannot write #{rel_path} in #{data_root}: #{inspect(reason)}"
      end
    end

    :ok
  end
end
