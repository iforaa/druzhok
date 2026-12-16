defmodule Druzhok.CLI do
  @moduledoc """
  The operator's command line, replacing the dashboard (dashboard removal
  spec, step 2). On the server: `sudo ops/druzhok <command> [args]`; in dev:
  `mix druzhok <command> [args]`. `main/1` prints and returns the exit status.
  """

  import Ecto.Query, only: [from: 2]
  alias Druzhok.{BotManager, BotSettings, DiskLimit, GroupReading, Instance, Repo, Ruoc, Settings}

  @help """
  usage: druzhok <command> [args]

    list                          bots with status
    show <bot>                    settings and state (secrets masked)
    set <bot> key=value...        change settings; a running bot restarts when a
                                  field needs it. value "-" reads it from stdin
    start|stop|restart <bot>      waits for the lifecycle controller's outcome
    users <bot>                   allowed Telegram ids
    allow <bot> <telegram id>     allow a user (restarts the bot)
    disallow <bot> <telegram id>  remove a user (restarts the bot)
    approve <bot> <user id|CODE>  allow a Telegram id and send the welcome,
                                  or approve a hermes pairing code
    clear-history <bot>           start a new conversation in every chat (memory,
                                  files, settings stay): an awake bot restarts now,
                                  an asleep or stopped one at its next start
    ruoc-check [--suspend-orphans]
                                  compare ruoc's partner accounts with the bots;
                                  exits 1 when anything is off. --suspend-orphans
                                  suspends orphans created over an hour ago
    bind-cabinet [<bot>]          bind each bot (or one) to ruoc's bot cabinet now and
                                  set its owner's «Кабинет» menu button; prints each
    bind-cabinet --off [<bot>]    put the owners' menu buttons back to the default
    disk-apply                    set every bot's disk limit on the host now (bot_disk_mb,
                                  bot_disk_files, disk_mb, plus bot_disk_reserve_mb hidden
                                  from owners), no restarts; after a settings change,
                                  a deploy that changes the reserve, and to reach sleeping bots
    reminders list [<bot>]        plain reminders sent by druzhok (active, failed); no text
    reminders cancel <bot>|--all  cancel a bot's (or every bot's) active plain reminders
    reminders classify '<user words>' '<text>'
                                  the reminder gate on one example: pre-check and the
                                  gateway classifier's verdict (nothing stored or logged)
    settings                      global settings (secrets masked)
    settings set key=value...     change global settings; value "-" reads stdin.
                                  group_reading=on|<bot>,<bot>|(empty): quiet-restarts the
                                  awake bots whose mode changed; on → off drops their
                                  queued group chatter
                                  start_cpu_boost=on|<bot>,<bot>|(empty): more CPU until READY
                                  for those gvisor bots, from their next start
    group-privacy-off [--apply] [<bot>]
                                  let each bot (or one) read every group message
                                  (Telegram's privacy mode off); a dry run unless --apply

  bot fields: #{Enum.join(BotSettings.fields(), " ")}
  """

  def main(args) do
    case run(args) do
      :ok ->
        0

      {:error, message} ->
        IO.puts(:stderr, "error: #{message}")
        1
    end
  end

  defp run([]), do: run(["help"])
  defp run([h]) when h in ["help", "-h", "--help"], do: IO.write(@help)

  defp run(["list"]) do
    for inst <- BotManager.list() do
      status = Druzhok.Lifecycle.shown_status(inst, BotManager.status(inst.name))
      sleep = if inst.sleep_enabled, do: " sleep-on", else: ""
      disk = DiskLimit.short(inst) <> kernel_limit(inst)
      IO.puts("#{pad(inst.name, 28)} #{pad(status, 10)} #{pad(disk, 36)} #{inst.model}#{sleep}")
    end

    :ok
  end

  defp run(["show", bot]) do
    with {:ok, rows} <- BotSettings.show(bot) |> explain() do
      for {k, v} <- rows, do: IO.puts("#{pad(to_string(k), 26)} #{format(v)}")
      inst = Repo.get_by(Instance, name: bot)
      IO.puts("#{pad("cabinet", 26)} #{cabinet_state(inst)}")
      for {k, v} <- disk_rows(inst), do: IO.puts("#{pad(k, 26)} #{v}")
      IO.puts("#{pad("reminders", 26)} #{Druzhok.Reminders.active(inst.id)} active")
      :ok
    end
  end

  defp run(["reminders", "list" | rest]) when length(rest) <= 1 do
    with {:ok, id} <- bot_id(rest) do
      rows = Druzhok.Reminders.operator_list(id)

      for {name, r} <- rows do
        next = if r.state == "active", do: format(r.next_at), else: "-"
        left = if r.times_left, do: " left=#{r.times_left}", else: ""
        err = if r.last_error, do: " error=#{r.last_error}", else: ""

        IO.puts(
          "#{pad(name, 24)} ##{pad(Integer.to_string(r.id), 6)} #{pad(r.state, 7)} #{pad(r.kind, 5)} " <>
            "#{pad(r.schedule, 26)} next=#{next} sent=#{r.sent_count}#{left} chars=#{String.length(r.text)}#{err}"
        )
      end

      if rows == [], do: IO.puts("no active or failed reminders")
      :ok
    end
  end

  defp run(["reminders", "cancel", "--all"]) do
    IO.puts("canceled #{Druzhok.Reminders.cancel_all(nil)}")
  end

  defp run(["reminders", "cancel", bot]) do
    with {:ok, id} <- bot_id([bot]), do: IO.puts("canceled #{Druzhok.Reminders.cancel_all(id)}")
  end

  # The gate on one example, for the rollout's fixed list (spec «Rollout» 2).
  defp run(["reminders", "classify", user_words, text]) do
    fields = %{text: text, user_request: user_words, turn_text: ""}
    alias Druzhok.Reminders.Gate

    pre =
      case Gate.precheck(fields) do
        :ok -> "pass"
        {:error, reason} -> "refuse (#{Gate.describe(reason)})"
      end

    model =
      case Gate.classify(fields) do
        {:ok, p} -> "fixed p_fixed=#{inspect(p)}"
        {:error, reason} -> "refuse (#{Gate.describe(reason)})"
      end

    IO.puts("pre-check: #{pre}")
    IO.puts("model:     #{model}")
  end

  defp run(["reminders" | _]),
    do: {:error, "usage: reminders list [<bot>] | reminders cancel <bot>|--all | reminders classify '<user words>' '<text>'"}

  # Each bot's enforced limit (`DiskLimit.enforced/1`: Settings `bot_disk_mb`/
  # `bot_disk_files` or its `instances.disk_mb`, plus `bot_disk_reserve_mb`), set on the host with no start or
  # restart; nothing the disk check wrote is read. A bot being deleted is left
  # alone. With quotas off nothing could be set, so nothing is tried.
  defp run(["disk-apply"]) do
    case Druzhok.Host.quotas() do
      :on ->
        apply_disk_limits()

      :off ->
        IO.puts("quotas are off on this host: nothing is set")

      :unknown ->
        IO.puts("this host has no quotas (dev backend): nothing is set")

      {:error, reason} ->
        {:error, "cannot tell whether quotas are on: #{inspect(reason)}"}
    end
  end

  # One-off BEAM: Druzhok.Cabinet does not run here, so this calls its work
  # directly and waits for each answer rather than casting.
  defp run(["bind-cabinet" | args]) when length(args) <= 2 do
    {off?, names} = Enum.split_with(args, &(&1 == "--off"))
    off? = off? != []

    bots =
      case names do
        [] -> Repo.all(from(i in Instance, where: i.delete_requested == false, order_by: i.name))
        [name] -> List.wrap(Repo.get_by(Instance, name: name))
        _ -> :usage
      end

    case bots do
      :usage ->
        {:error, "usage: bind-cabinet [--off] [<bot>]"}

      [] ->
        {:error, "no such bot"}

      bots ->
        results =
          for inst <- bots do
            result =
              if off?, do: Druzhok.Cabinet.unset_now(inst), else: Druzhok.Cabinet.resume_now(inst)

            IO.puts("#{pad(inst.name, 28)} #{describe_cabinet(result)}")
            result
          end

        # A skipped bot and an owner who has not opened the bot yet are not
        # failures: the second is retried on its own.
        if Enum.any?(results, &failed_cabinet?/1),
          do: {:error, "some bots were not done; see above"},
          else: :ok
    end
  end

  defp run(["set", bot | pairs]) when pairs != [] do
    with {:ok, attrs} <- pairs(pairs),
         {:ok, inst, restarted?} <- BotSettings.update(bot, attrs) |> explain() do
      IO.puts(
        cond do
          inst.settings_path == :quiet and restarted? -> "saved; applied at the bot's next quiet moment or wake (no restart now)"
          restarted? -> "saved; restart requested"
          true -> "saved"
        end
      )

      if inst.disk_limit_result == :no_user,
        do: IO.puts("disk limit: set at first start (the bot never started)")

      for key <- ~w(net_isolated root_image runtime),
          Enum.any?(Map.keys(attrs), &(to_string(&1) == key)),
          do: IO.puts("#{key}: takes effect at the bot's next start (restart it when idle)")

      :ok
    end
  end

  defp run([op, bot]) when op in ["start", "restart"] do
    result = apply(BotManager, String.to_existing_atom(op), [bot, [wait: true]])

    case result do
      {:ok, _} -> IO.puts("#{bot}: started")
      {:error, reason} -> {:error, "#{bot}: #{inspect(reason)}"}
    end
  end

  defp run(["stop", bot]) do
    case BotManager.stop(bot, wait: true) do
      :ok -> IO.puts("#{bot}: stopped")
      {:error, reason} -> {:error, "#{bot}: #{inspect(reason)}"}
    end
  end

  defp run(["users", bot]) do
    with {:ok, ids} <- BotSettings.allowed_users(bot) |> explain() do
      Enum.each(ids, &IO.puts/1)
    end
  end

  defp run(["allow", bot, id]),
    do: BotSettings.allow_user(bot, id) |> explain() |> done("allowed")

  defp run(["disallow", bot, id]),
    do: BotSettings.remove_user(bot, id) |> explain() |> done("removed")

  defp run(["approve", bot, who]) do
    case Integer.parse(who) do
      {user_id, ""} ->
        BotSettings.allow_and_welcome(bot, user_id) |> explain() |> done("approved")

      _ ->
        case BotSettings.approve_code(bot, String.upcase(who)) do
          {:ok, out} -> IO.puts(out)
          {:error, out} -> {:error, out}
        end
    end
  end

  defp run(["clear-history", bot]) do
    case BotSettings.clear_history(bot) |> explain() do
      {:ok, :restarting} -> IO.puts("cleared: restarting #{bot}")
      {:ok, :next_start} -> IO.puts("cleared: applies at #{bot}'s next start")
      error -> error
    end
  end

  defp run(["ruoc-check" | flags]) when flags in [[], ["--suspend-orphans"]] do
    with {:ok, main} <- Ruoc.list_accounts() |> explain(),
         {:ok, app} <- (if Ruoc.partner_token("app"), do: Ruoc.list_accounts(partner: "app"), else: {:ok, []}) |> explain() do
      accounts = main ++ Enum.map(app, &Map.put(&1, :partner, "app"))
      findings = ruoc_findings(accounts, Repo.all(Instance))
      Enum.each(findings, &IO.puts(describe_finding(&1)))

      if flags == ["--suspend-orphans"], do: suspend_orphans(findings)

      case findings do
        [] -> IO.puts("ok: #{length(accounts)} accounts, all matched")
        list -> {:error, "#{length(list)} problem(s)"}
      end
    end
  end

  defp run(["settings"]) do
    for key <- Settings.keys() do
      v = Settings.get(key)
      v = if key in Settings.secret_keys(), do: BotSettings.mask(v), else: v
      IO.puts("#{pad(key, 22)} #{format(v)}")
    end

    :ok
  end

  defp run(["settings", "set" | pairs]) when pairs != [] do
    with {:ok, attrs} <- pairs(pairs) do
      case Enum.reject(Map.keys(attrs), &(&1 in Settings.keys())) do
        [] ->
          old_reading = Settings.get("group_reading")
          Enum.each(attrs, fn {k, v} -> {:ok, _} = Settings.set(k, v) end)
          IO.puts("saved")

          if Map.has_key?(attrs, "group_reading") do
            new = attrs["group_reading"]
            report_reading(GroupReading.apply_change(old_reading, new))
            warn_unknown_bots(new)
          end

          :ok

        unknown ->
          {:error,
           "unknown setting #{Enum.join(unknown, ", ")}; known: #{Enum.join(Settings.keys(), " ")}"}
      end
    end
  end

  defp run(["group-privacy-off" | args]) when length(args) <= 2 do
    {apply, names} = Enum.split_with(args, &(&1 == "--apply"))

    bots =
      case names do
        [] -> Repo.all(from(i in Instance, where: i.delete_requested == false, order_by: i.name))
        [name] -> List.wrap(Repo.get_by(Instance, name: name))
        _ -> :usage
      end

    case bots do
      :usage ->
        {:error, "usage: group-privacy-off [--apply] [<bot>]"}

      [] ->
        {:error, "no such bot"}

      bots ->
        results = for inst <- bots, do: privacy_off(inst, apply != [])
        if apply == [], do: IO.puts("dry run: nothing changed; --apply to switch")

        if Enum.any?(results, &(&1 == :error)),
          do: {:error, "some bots were not switched; see above"},
          else: :ok
    end
  end

  defp run(args), do: {:error, "unknown command: #{Enum.join(args, " ")} (try: druzhok help)"}

  defp report_reading(%{restart: restart, dropped: dropped}) do
    IO.puts(
      "group_reading: settings_seq bumped for " <>
        if(restart == [], do: "no bot", else: Enum.join(restart, ", ")) <>
        " (awake ones restart when quiet, asleep ones take it at their wake)"
    )

    for {name, n} <- Enum.sort(dropped),
        do: IO.puts("group_reading: #{name}: #{n} queued group message(s) dropped (mode_switch)")
  end

  # A typo in a list turns nobody on; say so rather than leave it quiet.
  defp warn_unknown_bots(value) do
    case GroupReading.names(value) do
      :all ->
        :ok

      names ->
        known = Repo.all(from(i in Instance, where: i.name in ^names, select: i.name))

        for name <- names -- known,
            do: IO.puts("group_reading: no bot named #{name} (ignored)")
    end
  end

  # One bot of group-privacy-off: what getMe says, then (with --apply) the switch.
  defp privacy_off(%Instance{telegram_token: token} = inst, apply?)
       when is_binary(token) and token != "" do
    {line, result} =
      case Druzhok.Telegram.API.get_me(token) do
        {:ok, %{"can_read_all_group_messages" => true}} ->
          {"reads every group message already", :ok}

        {:ok, %{"can_read_all_group_messages" => false}} when not apply? ->
          {"privacy on: would turn it off", :ok}

        {:ok, %{"can_read_all_group_messages" => false}} ->
          case Druzhok.Telegram.GroupPrivacy.set(token, true) do
            # The panel's getMe cache is the server's: it shows this within the hour.
            {:ok, true, _me} ->
              {"privacy turned off", :ok}

            {:error, reason} ->
              {"error: #{inspect(reason) |> String.slice(0, 200)}", :error}
          end

        {:ok, _me} ->
          {"getMe does not say (older Bot API?): skipped", :ok}

        {:error, reason} ->
          {"getMe failed: #{inspect(reason) |> String.slice(0, 200)}", :error}
      end

    IO.puts("#{pad(inst.name, 28)} #{line}")
    result
  end

  defp privacy_off(inst, _apply?) do
    IO.puts("#{pad(inst.name, 28)} no token: skipped")
    :ok
  end

  defp describe_limit(:off), do: "off"
  defp describe_limit({mb, files}), do: "#{mb} MB, #{files} files"

  # The enforced (kernel) size limit after the shown one in `list`, «!» when it
  # is not what the settings say.
  defp kernel_limit(%Instance{disk_checked_at: %DateTime{}, disk_limit_kb: kb} = inst)
       when is_integer(kb) and kb > 0 do
    mark = if DiskLimit.matches?(DiskLimit.reading(inst), inst), do: "", else: "!"
    " (#{DiskLimit.size(kb)}#{mark})"
  end

  defp kernel_limit(_inst), do: ""

  # Shown to the owner, and what the kernel enforces (shown + bot_disk_reserve_mb).
  defp describe_limits(inst) do
    case DiskLimit.limit(inst) do
      :off -> "off"
      shown -> "#{describe_limit(shown)} (enforced #{describe_limit(DiskLimit.enforced(inst))})"
    end
  end

  defp apply_disk_limits do
    results =
      for inst <-
            Repo.all(from(i in Instance, where: i.delete_requested == false, order_by: i.name)) do
        result = DiskLimit.apply(inst)
        limit = describe_limits(inst)
        IO.puts("#{pad(inst.name, 28)} #{limit}: #{describe_apply(result)}")
        result
      end

    if Enum.any?(results, &match?({:error, _}, &1)),
      do: {:error, "some limits were not set; see above"},
      else: :ok
  end

  defp describe_apply(:ok), do: "set"
  defp describe_apply(:no_user), do: "set at first start (never started)"
  defp describe_apply(:unknown), do: "no quotas here"
  defp describe_apply({:error, reason}), do: "error: #{inspect(reason)}"

  # The disk check's last reading (disk limit spec, "Where usage shows").
  defp disk_rows(%Instance{disk_checked_at: %DateTime{} = at} = inst) do
    raw = DiskLimit.reading(inst)
    r = DiskLimit.shown(raw, inst)

    usage =
      if DiskLimit.pct(raw) == nil and Settings.disk_quota() == "on",
        do: "без лимита",
        else:
          "#{DiskLimit.size(r.used_kb)} из #{DiskLimit.size(r.limit_kb)}, " <>
            "#{r.files} из #{r.file_limit} файлов"

    kernel =
      "#{DiskLimit.size(raw.limit_kb || 0)}, #{raw.file_limit} files" <>
        if(DiskLimit.matches?(raw, inst), do: "", else: " (differs: sudo ops/druzhok disk-apply)")

    [
      {"disk", usage},
      {"disk_limit (kernel)", kernel},
      {"disk_limit (should be)", describe_limits(inst)},
      {"disk_warned", format(inst.disk_warned)},
      {"disk_checked_at", format(at)}
    ]
  end

  defp disk_rows(%Instance{} = inst),
    do: [
      {"disk", "unknown (not checked yet, or quotas off)"},
      {"disk_limit (should be)", describe_limits(inst)}
    ]

  defp disk_rows(_), do: []

  defp failed_cabinet?({:error, :not_eligible}), do: false
  defp failed_cabinet?({:error, {:menu_button, :not_opened}}), do: false
  defp failed_cabinet?({:error, _}), do: true
  defp failed_cabinet?(_), do: false

  defp cabinet_state(nil), do: "-"
  defp cabinet_state(%Instance{cabinet_off: true}), do: "выключен"
  defp cabinet_state(%Instance{cabinet_binding: nil}), do: "не привязан"

  defp cabinet_state(%Instance{} = inst),
    do:
      "bot:owner:lang #{inst.cabinet_binding}, button #{if inst.cabinet_menu_set, do: "set", else: "not set yet"}"

  defp describe_cabinet({:ok, :unchanged}), do: "без изменений"
  defp describe_cabinet({:ok, :bound}), do: "привязан, кнопка поставлена"
  defp describe_cabinet({:ok, :button}), do: "кнопка поставлена"
  defp describe_cabinet({:ok, :unset}), do: "кнопка снята"

  defp describe_cabinet({:error, :not_eligible}),
    do: "пропущен: нет ruoc-аккаунта, владельца или токена"

  defp describe_cabinet({:ok, :off}), do: "выключен (bind-cabinet без --off включит)"

  defp describe_cabinet({:error, {:menu_button, :not_opened}}),
    do: "привязан, кнопка не поставлена (владелец ещё не открывал бота)"

  defp describe_cabinet({:error, {:menu_button, reason}}),
    do: "привязан, кнопка не поставлена: #{reason}"

  defp describe_cabinet({:error, reason}), do: "ошибка: #{reason}"

  # The reconcile report (partner access spec, `ruoc-check`). It reads both
  # sides and changes nothing unless asked to suspend orphans.
  @orphan_min_age_s 3600

  @doc false
  def ruoc_findings(accounts, instances) do
    by_id = Map.new(accounts, &{&1.account_id, &1})
    owned = MapSet.new(instances, & &1.ruoc_account_id)

    orphans =
      for a <- accounts,
          a.status == "active",
          not MapSet.member?(owned, a.account_id),
          do: {:orphan, a}

    per_bot =
      Enum.flat_map(instances, fn inst ->
        account = by_id[inst.ruoc_account_id]
        app = if Map.get(inst, :ruoc_partner) == "app", do: inst.app_account_id
        ref = BotManager.external_ref(inst.name, inst.owner_telegram_id, app)

        account_finding =
          cond do
            is_nil(account) -> [{:missing, inst}]
            account.status != "active" -> [{:suspended, inst, account}]
            account.external_ref != ref -> [{:ref_mismatch, inst, account, ref}]
            true -> []
          end

        stuck =
          if inst.delete_requested and is_binary(inst.delete_error),
            do: [{:stuck_delete, inst}],
            else: []

        account_finding ++ stuck
      end)

    orphans ++ per_bot
  end

  defp describe_finding({:orphan, a}),
    do:
      "orphan: account #{a.account_id} (#{a.label}, ref #{a.external_ref}, created #{format(a.created_at)}) has no bot"

  defp describe_finding({:missing, inst}),
    do:
      "missing: bot #{inst.name} has account #{format(inst.ruoc_account_id)}, not among the partner's accounts"

  defp describe_finding({:suspended, inst, a}),
    do: "suspended: bot #{inst.name} has account #{a.account_id}, which is #{a.status}"

  defp describe_finding({:ref_mismatch, inst, a, ref}),
    do:
      "ref mismatch: bot #{inst.name} account #{a.account_id} has ref #{format(a.external_ref)}, expected #{ref}"

  defp describe_finding({:stuck_delete, inst}),
    do: "stuck delete: bot #{inst.name} (#{inst.delete_failures} attempts): #{inst.delete_error}"

  defp suspend_orphans(findings) do
    cutoff = DateTime.add(DateTime.utc_now(), -@orphan_min_age_s)

    for {:orphan, a} <- findings do
      cond do
        not (a.created_at && DateTime.compare(a.created_at, cutoff) == :lt) ->
          IO.puts("left orphan #{a.account_id}: created under an hour ago")

        # A create retried since the snapshot may have claimed it (409, then
        # a reissued key): look again right before acting.
        Repo.exists?(from(i in Instance, where: i.ruoc_account_id == ^a.account_id)) ->
          IO.puts("left orphan #{a.account_id}: a bot holds it now")

        true ->
          case Ruoc.suspend(a.account_id, Map.get(a, :partner, "main")) do
            :ok -> IO.puts("suspended orphan #{a.account_id}")
            {:error, reason} -> IO.puts("could not suspend orphan #{a.account_id}: #{reason}")
          end
      end
    end
  end

  # key=value pairs; "-" reads the value from stdin, so a secret stays out of
  # the shell history and the process list.
  defp pairs(pairs) do
    Enum.reduce_while(pairs, {:ok, %{}}, fn pair, {:ok, acc} ->
      case String.split(pair, "=", parts: 2) do
        [k, "-"] -> {:cont, {:ok, Map.put(acc, k, read_stdin())}}
        [k, v] when k != "" -> {:cont, {:ok, Map.put(acc, k, v)}}
        _ -> {:halt, {:error, "expected key=value, got #{inspect(pair)}"}}
      end
    end)
  end

  defp read_stdin do
    case IO.read(:stdio, :line) do
      line when is_binary(line) -> String.trim(line)
      _ -> ""
    end
  end

  defp bot_id([]), do: {:ok, nil}

  defp bot_id([name]) do
    case Repo.get_by(Instance, name: name) do
      nil -> {:error, "no such bot"}
      inst -> {:ok, inst.id}
    end
  end

  defp done(:ok, message), do: IO.puts(message)
  defp done(error, _message), do: error

  defp explain({:error, :not_found}), do: {:error, "no such bot"}

  defp explain({:error, {:unknown_field, f}}),
    do: {:error, "unknown field #{f}; fields: #{Enum.join(BotSettings.fields(), " ")}"}

  defp explain({:error, %Ecto.Changeset{} = cs}), do: {:error, inspect(cs.errors)}

  defp explain({:error, {:unpublish_failed, reason}}),
    do:
      {:error,
       "could not take all the sites down, nothing saved (some may be down already): #{reason}"}

  defp explain({:error, {:disk_limit_not_applied, reason}}),
    do:
      {:error,
       "saved, but the disk limit was not set on the host: #{inspect(reason)}; try disk-apply"}

  defp explain({:error, {:set_alone, fields}}),
    do: {:error, "set #{Enum.join(fields, ", ")} on its own (it applies at a quiet moment, never with a restart now)"}

  defp explain({:error, {:sandbox_check, date, why}}),
    do: {:error, "not saved: this host cannot run a gvisor bot on root-#{date}: #{why}"}

  defp explain({:error, reason}) when not is_binary(reason), do: {:error, inspect(reason)}
  defp explain(other), do: other

  defp format(nil), do: "-"
  defp format(v) when is_binary(v), do: v
  defp format(%DateTime{} = v), do: DateTime.to_iso8601(v)
  defp format(v), do: inspect(v)

  defp pad(s, n), do: String.pad_trailing(s, n)
end
