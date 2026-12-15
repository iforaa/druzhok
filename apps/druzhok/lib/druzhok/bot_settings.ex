defmodule Druzhok.BotSettings do
  @moduledoc """
  A bot's operator settings, and which of them need a restart to reach hermes
  (dashboard removal spec, step 2). `Druzhok.CLI` goes through here.

  A field that `Runtime.Hermes` reads at start (env, `config.yaml`) restarts
  the bot when it changes, but only a running bot: a restart is a start
  request, and a stopped bot stays stopped. Fields read per request or by
  druzhok itself apply at once. A stored-only field (`net_isolated`, `root_image`,
  `runtime`) is written and nothing else: it reaches the bot at its next start.
  `runtime=gvisor`, or a new `root_image` on a gvisor bot, is saved only when
  the host can run it (`Druzhok.BotSandbox.check_change/2`). A quiet-only
  field (`reminders_enabled`) never restarts the bot immediately, from the CLI
  either: it bumps `settings_seq` and reaches the bot at a quiet moment or its
  next wake, and it must be set alone.
  """

  require Logger

  alias Druzhok.{BotManager, I18n, Instance, Lifecycle, Reminders, Repo, Telegram, TenantFiles}
  alias Druzhok.Runtime.Hermes

  @restart ~w(model image_model language telegram_token mention_only
              website_hosting_enabled image_gen_enabled group_images_enabled memory_provider trigger_name
              allowed_telegram_chats owner_telegram_id timezone reminders_enabled)a

  # Restart fields applied only at a quiet moment or the next wake, from the CLI
  # too (`restart: :when_quiet`): turning plain reminders on must never restart
  # a chatting bot or wake a sleeping one. Saved alone, so a change that does
  # want the CLI's immediate restart is never mixed with one that must not.
  @quiet_only ~w(reminders_enabled)a

  # Read per request (image_gen_model and tts_model/tts_voice by the proxy), by
  # the lifecycle controller (sleep_enabled) or by druzhok (welcome_message).
  # disk_mb, the operator's disk limit override, is set on the host right after
  # the save. tts_model/tts_voice are checked together against ruoc's catalogue.
  @live ~w(sleep_enabled image_gen_model tts_model tts_voice welcome_message disk_mb)a

  # Stored only: the write is all, no restart, no wake, no settings_seq. The
  # bot takes it at its next start, which the operator makes when it is idle
  # (net_isolated: its own netns, Druzhok.BotNet; root_image: its own root
  # image, Druzhok.BotRoot, which needs net_isolated; runtime: its own gVisor
  # sandbox, Druzhok.BotSandbox, which needs both).
  @stored ~w(net_isolated root_image runtime)a

  @secret ~w(telegram_token tenant_key ruoc_api_key telegram_webhook_secret)a

  @doc "Restart fields applied only through the quiet path (`update/3`)."
  def quiet_only, do: @quiet_only

  @doc "The fields `update/2` takes."
  def fields, do: @restart ++ @live ++ @stored

  @doc """
  The bot's settings and state as `[{field, value}]`, secrets masked.
  `{:error, :not_found}` for an unknown bot.
  """
  def show(name) do
    with {:ok, inst} <- fetch(name) do
      state = [
        active: inst.active,
        sleeping: inst.sleeping,
        status: Druzhok.Lifecycle.shown_status(inst, BotManager.status(name)),
        telegram_mode: inst.telegram_mode,
        ruoc_account_id: inst.ruoc_account_id,
        started_at: inst.started_at,
        started_net_isolated: inst.started_net_isolated,
        started_root_image: inst.started_root_image,
        started_runtime: inst.started_runtime,
        started_group_reading: inst.started_group_reading,
        start_error: inst.start_error
      ]

      settings =
        for f <- fields(),
            do: {f, if(f in @secret, do: mask(Map.get(inst, f)), else: Map.get(inst, f))}

      {:ok, state ++ settings}
    end
  end

  @doc """
  Change settings. `attrs` maps fields (atoms or strings) to typed values or
  to strings parsed by the field's type (`"true"`, `"42"`, `""` for nil).
  Returns `{:ok, instance, restarted?}`; the restart itself is carried out by
  the lifecycle controller.

  `restart: :when_quiet` (the bot panel) never asks for a restart and never
  wakes a sleeping bot: a changed restart field bumps `settings_seq` in the
  same write, and the controller applies it at the next start or the next
  quiet moment (panel controls spec, «Applying a change»). `restarted?` is
  then whether a restart is pending.

  A quiet-only field (`quiet_only/0`: `reminders_enabled`) always takes that
  quiet path, from the CLI too. Saved together with another changed restart
  field, the answer is `{:error, {:set_alone, fields}}` and nothing is touched
  (checked before anything else, sites included). The instance returned says
  which path ran in `settings_path`: `:quiet` or `:now`.

  Turning `website_hosting_enabled` off takes the bot's published sites down
  (`Druzhok.Sites`) first. If the gateway will not, nothing is saved and the answer
  is `{:error, {:unpublish_failed, reason}}`: the owner was told the pages are
  gone, so "off" is not saved while they still open. Sites taken down before the
  refusal stay down.

  A change of `disk_mb` (operator only) is set on the host right after the
  write, with no restart. If the host refuses it the answer is
  `{:error, {:disk_limit_not_applied, reason}}`, and unlike the error above the
  row **was** saved: only the host's limit is not set yet (`ops/druzhok
  disk-apply`, or the bot's next start, sets it). A bot that never started has
  no Linux user yet; that is not an error, its first start sets the limit, and
  the instance returned says so in `disk_limit_result: :no_user`.
  """
  def update(name, attrs, opts \\ []) do
    with {:ok, inst} <- fetch(name),
         {:ok, changes} <- cast(attrs),
         :ok <- validate(changes),
         {:ok, path} <- path(inst, changes, opts),
         :ok <- check_voice(inst, changes),
         :ok <- check_sandbox(inst, changes),
         :ok <- take_sites_down(inst, changes) do
      restart_field? =
        Enum.any?(changes, fn {k, v} -> k in @restart and Map.get(inst, k) != v end)

      result =
        case path do
          :quiet -> update_when_quiet(inst, changes, restart_field?)
          :now -> update_now(inst, changes, inst.active and restart_field?)
        end

      result =
        with {:ok, updated, restarted?} <- result,
             do: {:ok, %{updated | settings_path: path}, restarted?}

      if match?({:ok, _, _}, result), do: sweep_sites(inst, changes)
      apply_disk_limit(result, changes)
    end
  end

  # Which way a save goes, decided before anything is touched (a site taken
  # down, a row written): the quiet path for the panel and for a changed
  # quiet-only field; a quiet-only field mixed with another changed restart
  # field is refused.
  defp path(inst, changes, opts) do
    changed = fn k, v -> Map.get(inst, k) != v end
    quiet? = Enum.any?(changes, fn {k, v} -> k in @quiet_only and changed.(k, v) end)

    other? =
      Enum.any?(changes, fn {k, v} ->
        k in @restart and k not in @quiet_only and changed.(k, v)
      end)

    cond do
      opts[:restart] == :when_quiet -> {:ok, :quiet}
      quiet? and other? -> {:error, {:set_alone, @quiet_only}}
      quiet? -> {:ok, :quiet}
      true -> {:ok, :now}
    end
  end

  # Without a restart: the limit is the bot user's, not hermes's. The row is
  # saved either way; a refusal is reported so the operator can run disk-apply.
  # :no_user (never started) and :unknown (no quotas in this backend) are not.
  defp apply_disk_limit({:ok, updated, restarted?}, %{disk_mb: _}) do
    case Druzhok.DiskLimit.apply(updated) do
      {:error, reason} -> {:error, {:disk_limit_not_applied, reason}}
      other -> {:ok, %{updated | disk_limit_result: other}, restarted?}
    end
  end

  defp apply_disk_limit(result, _changes), do: result

  defp update_now(inst, changes, restart?) do
    with {:ok, updated} <- inst |> Instance.changeset(changes) |> Reminders.update_instance() do
      if restart?, do: BotManager.restart(inst.name)
      {:ok, updated, restart?}
    end
  end

  defp update_when_quiet(inst, changes, restart_field?) do
    changeset = Instance.changeset(inst, changes)

    changeset =
      if restart_field?,
        do:
          Ecto.Changeset.change(changeset,
            settings_seq: (inst.settings_seq || 0) + 1,
            settings_saved_at: DateTime.utc_now()
          ),
        else: changeset

    with {:ok, updated} <- Reminders.update_instance(changeset),
         do: {:ok, updated, restart_field?}
  end

  # Before the write, so a refusal leaves nothing to undo: not the column, and
  # not a settings_seq the controller may already have acted on. A change that
  # will not save anyway must not cost the owner their pages.
  defp take_sites_down(inst, changes) do
    if turning_sites_off?(inst, changes) and Instance.changeset(inst, changes).valid? do
      with {:error, reason} <- Druzhok.Sites.unpublish_all(inst) do
        {:error, {:unpublish_failed, reason}}
      end
    else
      :ok
    end
  end

  # After the write: a publish that landed behind the first pass, whose own
  # re-read of the row still said on. From here on an upload ending sees "off" and
  # takes itself down (`SitesController`), so nothing can land behind this pass.
  defp sweep_sites(inst, changes) do
    if turning_sites_off?(inst, changes) do
      with {:error, reason} <- Druzhok.Sites.unpublish_all(inst) do
        Logger.error("[sites] #{inst.name}: hosting is off, but a late site may be up: #{reason}")
      end
    end
  end

  defp turning_sites_off?(inst, changes),
    do: inst.website_hosting_enabled == true and changes[:website_hosting_enabled] == false

  defp cast(attrs) do
    Enum.reduce_while(attrs, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      with {:ok, field} <- field(k),
           {:ok, value} <- parse(field, v) do
        {:cont, {:ok, Map.put(acc, field, value)}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp field(k) when is_atom(k),
    do: if(k in fields(), do: {:ok, k}, else: {:error, {:unknown_field, k}})

  defp field(k) when is_binary(k) do
    case Enum.find(fields(), &(Atom.to_string(&1) == k)) do
      nil -> {:error, {:unknown_field, k}}
      f -> {:ok, f}
    end
  end

  defp parse(field, v) when is_binary(v) do
    case {Instance.__schema__(:type, field), String.trim(v)} do
      {_, ""} -> {:ok, nil}
      {:boolean, b} when b in ~w(true on yes 1) -> {:ok, true}
      {:boolean, b} when b in ~w(false off no 0) -> {:ok, false}
      {:boolean, _} -> {:error, {:not_boolean, field, v}}
      {:integer, s} -> parse_integer(field, s)
      {_, s} -> {:ok, s}
    end
  end

  defp parse(_field, v), do: {:ok, v}

  defp parse_integer(field, s) do
    case Integer.parse(s) do
      {n, ""} -> {:ok, n}
      _ -> {:error, {:not_integer, field, s}}
    end
  end

  defp validate(%{memory_provider: p}) when is_binary(p) do
    if p in Instance.memory_providers(), do: :ok, else: {:error, {:unknown_memory_provider, p}}
  end

  defp validate(_), do: :ok

  # The voice the bot would have after the change must be one ruoc lists
  # (`Druzhok.Speech.valid_pair?/3`); nil/nil is the default.
  defp check_voice(inst, changes) do
    if Map.has_key?(changes, :tts_model) or Map.has_key?(changes, :tts_voice) do
      model = Map.get(changes, :tts_model, inst.tts_model)
      voice = Map.get(changes, :tts_voice, inst.tts_voice)

      cond do
        model == nil and voice == nil ->
          :ok

        true ->
          case Druzhok.Ruoc.audio_models() do
            {:ok, models} ->
              if Druzhok.Speech.valid_pair?(model, voice, models),
                do: :ok,
                else: {:error, {:unknown_voice, model, voice}}

            {:error, reason} ->
              {:error, {:catalogue_unavailable, reason}}
          end
      end
    else
      :ok
    end
  end

  # Only a change the changeset accepts asks the host: a refusal there says more.
  defp check_sandbox(inst, changes) do
    if Instance.changeset(inst, changes).valid?,
      do: Druzhok.BotSandbox.check_change(inst, changes),
      else: :ok
  end

  # --- users -----------------------------------------------------------------

  @doc "Telegram ids allowed to DM the bot: the DB allowlist plus hermes's pairing file."
  def allowed_users(name) do
    with {:ok, inst} <- fetch(name) do
      file =
        Hermes.read_allowed_users(Hermes.data_root(inst)) |> Enum.reject(&(&1 == "__closed__"))

      {:ok, (Instance.get_allowed_ids(inst) ++ file) |> Enum.uniq() |> Enum.sort()}
    end
  end

  @doc "Allow a Telegram id to DM the bot; restarts a running bot."
  def allow_user(name, input), do: mutate_allowlist(name, String.trim(input), :add)

  def remove_user(name, user_id), do: mutate_allowlist(name, to_string(user_id), :remove)

  defp mutate_allowlist(_name, "", _op), do: {:error, :no_user_id}

  defp mutate_allowlist(name, user_id, op) do
    with {:ok, inst} <- fetch(name) do
      case op do
        :add -> Instance.add_allowed_id(inst, user_id)
        :remove -> Instance.remove_allowed_id(inst, user_id)
      end

      if inst.active, do: BotManager.restart(name)
      :ok
    end
  end

  @doc "Allow a Telegram id (as `allow_user/2`) and send it the bot's welcome message."
  def allow_and_welcome(name, user_id) do
    user_id = to_string(user_id)

    with :ok <- allow_user(name, user_id),
         {:ok, inst} <- fetch(name) do
      welcome = inst.welcome_message || I18n.t(:welcome_default, inst.language || "ru")
      if inst.telegram_token, do: Telegram.API.send_message(inst.telegram_token, user_id, welcome)
      :ok
    end
  end

  @doc """
  Approve a hermes pairing code (`hermes pairing approve telegram <code>`).
  `{:ok, output}` or `{:error, output}`: hermes exits 0 even when the code is
  unknown, so the text is read.
  """
  def approve_code(name, code) do
    {output, exit_code} =
      BotManager.exec(name, [Hermes.bin(), "pairing", "approve", "telegram", code])

    output = String.trim(output)

    failed =
      output
      |> String.downcase()
      |> String.contains?(["not found", "expired", "invalid", "error", "failed"])

    if exit_code == 0 and not failed, do: {:ok, output}, else: {:error, output}
  end

  @doc """
  Ask the bot to start a new conversation everywhere (memory, files and
  settings stay): writes `sessions-reset.request` (the current Unix time) into
  its data root as the bot, which Hermes applies at its next start and then
  deletes. An awake bot (row active and not asleep, unit running, as
  `Lifecycle.shown_status/2` reports it) is restarted now; an asleep or
  stopped one is left alone and applies it when it next starts.

  `{:ok, :restarting}`, `{:ok, :next_start}`, `{:error, :not_found}` or the
  write's `{:error, reason}` (then nothing else is done).
  """
  def clear_history(name) do
    # The row is read again after the write: a bot that woke meanwhile may
    # have passed its startup check before the file was there.
    with {:ok, inst} <- fetch(name),
         :ok <- write_reset_request(inst),
         {:ok, inst} <- fetch(name) do
      if awake?(inst) and BotManager.restart_awake(name) == {:ok, name},
        do: {:ok, :restarting},
        else: {:ok, :next_start}
    end
  end

  @reset_request "sessions-reset.request"

  defp write_reset_request(inst) do
    case Hermes.data_root(inst) do
      "" ->
        {:error, :no_data_root}

      root ->
        TenantFiles.write(root, [@reset_request], "#{System.os_time(:second)}\n")
    end
  end

  defp awake?(inst) do
    inst.active and not inst.sleeping and not inst.delete_requested and
      Lifecycle.shown_status(inst, BotManager.status(inst.name)) in [
        "active",
        "activating",
        "waking"
      ]
  end

  defp fetch(name) do
    case Repo.get_by(Instance, name: name) do
      nil -> {:error, :not_found}
      inst -> {:ok, inst}
    end
  end

  @doc "`****` plus the last 4 characters, or nil."
  def mask(nil), do: nil
  def mask(""), do: nil
  def mask(v) when is_binary(v) and byte_size(v) <= 8, do: "****"
  def mask(v) when is_binary(v), do: "****" <> String.slice(v, -4, 4)
end
