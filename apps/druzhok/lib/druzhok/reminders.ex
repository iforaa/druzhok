defmodule Druzhok.Reminders do
  @moduledoc """
  Plain reminders druzhok sends itself, without waking the bot (scale-bots step 3
  spec, `~/Documents/cleo/scale-bots/step3-reminders.md`).

  A bot with `instances.reminders_enabled` gets the CleoHub tool
  `cleohub_reminder_add`: a text fixed now, sent to the owner's private chat at
  a time or on a schedule (`Druzhok.Reminders.Schedule`). Nothing that needs
  the model, a tool or fresh data at send time is stored here: the add passes
  `Druzhok.Reminders.Gate` (pre-checks, then ruoc-gateway's classifier, only an
  exact `fixed` passes) and every refusal of any kind tells the bot to use its
  `cronjob` tool instead, which is today's behaviour. `cleohub_reminder_list`
  and `cleohub_reminder_cancel` are offered while the switch is on or the bot
  has an active reminder (`exposed?/1`), so a switch-off never hides one.

  `add` and `list` of one bot hold one `:global` lock (`{Druzhok.Reminders,
  instance_id}`), and `add` stores nothing once 20 s passed since the request
  came in (the plugin waits 30 s): a bot whose add got no answer calls `list`
  first, which then shows exactly whether the row exists.

  `Druzhok.Reminders.Poller` sends due rows (`send_due/1`) with the bot's token
  through `Druzhok.Telegram.API`: no wake, no relay, no `Druzhok.Inflight`, not
  in the queue's line. A send that may have reached Telegram is never repeated.

  The text, `user_request` and the turn's text are the owner's: never logged.
  """

  require Logger
  import Ecto.Query

  alias Druzhok.{Cleohub, Instance, Repo}
  alias Druzhok.Reminders.{Gate, Pending, Reminder, Schedule}
  alias Druzhok.Telegram.API

  @fallback "используй инструмент cronjob для этого напоминания"
  @max_active 50
  @deadline_ms 20_000
  @list_wait_ms 25_000
  @dup_window_s 600
  @lease_s 120
  @once_late_s 86_400
  @catch_up_s 3600
  @max_tries 5
  @max_fail_streak 3
  @default_retry_s 60
  # The answer of an add whose row is stored (`add/3`).
  @committed :druzhok_reminder_add_committed
  @batch 200
  @row_timeout_ms 30_000
  @default_tz "Europe/Moscow"
  @unknown "не знаем, дошло ли"

  @doc "The fallback every refusal of add ends with."
  def fallback, do: @fallback

  # --- tools -----------------------------------------------------------------

  @add_tool %{
    name: "cleohub_reminder_add",
    description:
      "Поставить простое напоминание: в нужное время я пришлю владельцу в этот личный чат готовый текст, " <>
        "слово в слово, даже если ты спишь. Только когда текст известен уже сейчас: «Позвонить маме», " <>
        "«Выпить таблетку», «Встреча в 15:30». Всё, что в момент отправки нужно проверить, найти, узнать, " <>
        "собрать, посчитать, сравнить, написать заново (отчёт, сводка, погода, курс, новости, цены, почта) " <>
        "или что зависит от того, что случится до отправки, — ставь инструментом cronjob, не этим. " <>
        "Если этот инструмент отказал — поставь через cronjob. Если он не ответил (ошибка связи, таймаут), " <>
        "сначала вызови cleohub_reminder_list: напоминание там — значит, оно поставлено; нет — ставь через cronjob.",
    inputSchema: %{
      type: "object",
      properties: %{
        text: %{
          type: "string",
          description: "Точный текст, который придёт владельцу, до 1000 символов.",
          maxLength: 1000
        },
        user_request: %{
          type: "string",
          description:
            "Всё, что владелец сказал об этом напоминании, его словами: все сообщения, которые для этого " <>
              "понадобились, и что было в голосовом. Не пересказ."
        },
        at: %{
          type: "string",
          description:
            "Один раз: дата и время ISO 8601, например 2026-12-15T09:00. Без смещения — по часовому поясу " <>
              "владельца. От 1 минуты до 366 дней вперёд."
        },
        every: %{
          type: "string",
          description:
            "Повторять: «daily HH:MM», «weekdays HH:MM» (пн-пт), «weekly mon HH:MM» (mon..sun) " <>
              "или «every N hours» (N от 1 до 24). Время — по часовому поясу владельца."
        },
        times: %{
          type: "integer",
          minimum: 1,
          description: "Сколько раз прислать, только для every. Без него — пока не отменят."
        }
      },
      required: ["text", "user_request"]
    }
  }

  @list_tool %{
    name: "cleohub_reminder_list",
    description:
      "Простые напоминания этого бота (поставленные через cleohub_reminder_add): активные, не отправленные " <>
        "с причиной и последние отправленные. Напоминаний из cronjob здесь нет: когда владелец спрашивает " <>
        "о напоминаниях, смотри и тут, и в cronjob.",
    inputSchema: %{type: "object", properties: %{}, required: []}
  }

  @cancel_tool %{
    name: "cleohub_reminder_cancel",
    description:
      "Отменить простое напоминание по его номеру из cleohub_reminder_list. Задачи cronjob отменяй в cronjob.",
    inputSchema: %{
      type: "object",
      properties: %{id: %{type: "integer", description: "Номер напоминания."}},
      required: ["id"]
    }
  }

  @doc "Every reminder tool, for `Cleohub.tool?/1` (global)."
  def all_tools, do: [@add_tool, @list_tool, @cancel_tool]

  @doc "Whether `name` is a reminder tool."
  def tool?(name),
    do: name in ~w(cleohub_reminder_add cleohub_reminder_list cleohub_reminder_cancel)

  @doc """
  The reminder tools this bot's `tools/list` offers: add with the switch on;
  list and cancel while `exposed?/1`.
  """
  def tools(%Instance{} = inst) do
    add = if enabled?(inst), do: [@add_tool], else: []
    rest = if exposed?(inst), do: [@list_tool, @cancel_tool], else: []
    add ++ rest
  end

  @doc "The per-bot switch."
  def enabled?(inst), do: Map.get(inst, :reminders_enabled) == true

  @doc """
  Reminder tools exposed: the switch on, or an active reminder left after a
  switch-off. Reads the table only for a stored bot with the switch off.
  """
  def exposed?(inst) do
    enabled?(inst) or
      (is_integer(Map.get(inst, :id)) and
         Repo.exists?(
           from(r in Reminder, where: r.instance_id == ^inst.id and r.state == "active")
         ))
  end

  @doc """
  Run a reminder tool: `{:ok, text, structured}` or `{:error, text}`. `args`
  are the call's arguments with the plugin's `_origin` (and, for add,
  `_turn_text`). `opts[:started_ms]`: `System.monotonic_time(:millisecond)`
  when the request came in (the add's deadline counts from it).
  """
  def call(inst, "cleohub_reminder_add", args, opts), do: add(inst, args, opts)
  def call(inst, "cleohub_reminder_list", args, _opts), do: list_tool(inst, args["_origin"])

  def call(inst, "cleohub_reminder_cancel", args, _opts),
    do: cancel_tool(inst, args["id"], args["_origin"])

  # --- add -------------------------------------------------------------------

  @doc false
  def add(%Instance{} = inst, args, opts \\ []) do
    Process.delete(@committed)

    try do
      started = Keyword.get(opts, :started_ms) || System.monotonic_time(:millisecond)
      deadline = started + Application.get_env(:druzhok, :reminder_deadline_ms, @deadline_ms)

      # Pending from the very start, so a list that comes after waits for it.
      # (`opts[:register]`: tests number an add earlier than they enter it.)
      register = Keyword.get(opts, :register, &Pending.register/1)

      pending(inst.id, register, fn seq ->
        with :ok <- check_enabled(inst),
             {:ok, origin} <- origin(inst, args["_origin"]),
             {:ok, fields} <- fields(args),
             zone = zone(inst),
             # The time window is checked under the lock, after the duplicate lookup.
             {:ok, sched} <- Schedule.parse_lenient(args, zone, DateTime.utc_now()) do
          locked(inst.id, deadline, fn ->
            add_locked(inst, origin, fields, zone, sched, deadline, seq, opts)
          end)
          |> case do
            {:error, :busy} -> refuse(inst, :busy, "не успел")
            other -> other
          end
        else
          {:refuse, why, text} -> refuse(inst, why, text)
          {:error, text} when is_binary(text) -> refuse(inst, :schedule, text)
        end
      end)
    rescue
      e -> crashed(inst, crash_class(e))
    catch
      kind, reason -> crashed(inst, "#{kind} #{crash_class(reason)}")
    after
      Process.delete(@committed)
    end
  end

  # A crash after the row was stored answers the stored row: never a refusal
  # that would make the bot set the same reminder again through cronjob.
  defp crashed(inst, class) do
    case Process.get(@committed) do
      {:ok, _, _} = stored ->
        Logger.error("[reminders] #{inst.name} add crashed after storing: #{class}")
        stored

      _ ->
        Logger.error("[reminders] #{inst.name} add crashed: #{class}")
        {:error, "Не поставлено (внутренняя ошибка) — " <> @fallback <> "."}
    end
  end

  # Cleanup that must never turn an answer into a crash.
  defp quietly(what, fun) do
    fun.()
  rescue
    e -> Logger.error("[reminders] #{what} failed: #{crash_class(e)}")
  catch
    kind, reason -> Logger.error("[reminders] #{what} failed: #{kind} #{crash_class(reason)}")
  end

  # A crash message may quote the arguments (the owner's text): the log names
  # the exception's module, or the reason's shape, only.
  defp crash_class(%{__struct__: mod}), do: inspect(mod)
  defp crash_class(reason) when is_atom(reason), do: inspect(reason)

  defp crash_class(reason) when is_tuple(reason),
    do: "tuple #{inspect(elem(reason, 0)) |> String.slice(0, 40)}"

  defp crash_class(_), do: "term"

  defp refuse(inst, why, text) do
    Logger.info("[reminders] #{inst.name} add refused: #{reason_tag(why)}")
    {:error, "Не поставлено (#{text}) — " <> @fallback <> "."}
  end

  defp reason_tag({:gate, reason}), do: "gate " <> Gate.describe(reason)
  defp reason_tag(why) when is_atom(why), do: Atom.to_string(why)
  defp reason_tag(why), do: inspect(why)

  defp check_enabled(inst) do
    if enabled?(inst), do: :ok, else: {:refuse, :off, "простые напоминания здесь выключены"}
  end

  # v1: the owner's private Telegram chat only, the one the turn came from.
  defp origin(%Instance{owner_telegram_id: owner}, %{} = o) when is_integer(owner) do
    thread = str(o["thread_id"])

    cond do
      str(o["platform"]) != "telegram" ->
        {:refuse, :origin, "это не Telegram"}

      str(o["chat_type"]) != "dm" ->
        {:refuse, :origin, "это не личный чат владельца"}

      str(o["chat_id"]) != Integer.to_string(owner) ->
        {:refuse, :origin, "это не личный чат владельца"}

      thread != "" and not Regex.match?(~r/\A\d{1,19}\z/, thread) ->
        {:refuse, :origin, "непонятная тема чата"}

      true ->
        {:ok, %{chat_id: owner, thread_id: if(thread == "", do: nil, else: thread)}}
    end
  end

  defp origin(%Instance{owner_telegram_id: owner}, _) when is_integer(owner),
    do: {:refuse, :origin, "неизвестно, из какого чата просьба"}

  defp origin(_inst, _), do: {:refuse, :origin, "у бота нет владельца"}

  defp str(v) when is_binary(v), do: v
  defp str(_), do: ""

  defp fields(args) do
    text = if is_binary(args["text"]), do: String.trim(args["text"]), else: ""
    req = if is_binary(args["user_request"]), do: args["user_request"], else: ""
    turn = if is_binary(args["_turn_text"]), do: args["_turn_text"], else: ""
    fields = %{text: text, user_request: req, turn_text: turn}

    case Gate.precheck(fields) do
      :ok -> {:ok, fields}
      {:error, reason} -> {:refuse, {:gate, reason}, precheck_text(reason)}
    end
  end

  defp precheck_text(:text_empty), do: "нет текста"
  defp precheck_text(:text_too_long), do: "текст длиннее 1000 символов"
  defp precheck_text(:request_empty), do: "нет слов владельца в user_request"
  defp precheck_text(:request_too_long), do: "user_request длиннее 4000 символов"
  defp precheck_text(:turn_too_long), do: "сообщение длиннее 8000 символов"
  defp precheck_text(:url), do: "в тексте ссылка"

  defp precheck_text({:stem, _}),
    do: "в момент отправки нужно что-то сделать, а не только прислать текст"

  @doc "The zone a bot's times are in: its own, Moscow when it has none or an unknown one."
  def zone(inst) do
    tz = Map.get(inst, :timezone)

    if is_binary(tz) and tz != "" and
         match?({:ok, _}, DateTime.shift_zone(DateTime.utc_now(), tz)),
       do: tz,
       else: @default_tz
  end

  defp add_locked(inst, origin, fields, zone, sched, deadline, seq, opts) do
    row = %{
      instance_id: inst.id,
      chat_id: origin.chat_id,
      thread_id: origin.thread_id,
      text: fields.text,
      kind: sched.kind,
      schedule: sched.schedule,
      timezone: zone,
      next_at: sched.next_at,
      times_left: sched.times_left
    }

    with :ok <- before(deadline),
         nil <- duplicate(row),
         :ok <- window(sched),
         :ok <- under_cap(inst),
         :ok <- gate(inst, fields, deadline, opts),
         :ok <- still_pending(inst.id, seq),
         :ok <- before(deadline) do
      # Built before the insert: once the row is stored nothing can turn into a refusal.
      shape = struct(Reminder, row)
      insert(inst, row, reply_for(shape), shape, deadline)
    else
      %Reminder{} = dup ->
        # A retry after a lost reply: the row it made, not a second one.
        Logger.info("[reminders] #{inst.name} add: duplicate of ##{dup.id}")
        {:ok, reply_for(dup).(dup.id), structured(dup, dup.id)}

      {:refuse, why, text} ->
        refuse(inst, why, text)
    end
  end

  defp window(sched) do
    case Schedule.check_window(sched, DateTime.utc_now()) do
      {:ok, _} -> :ok
      {:error, text} -> {:refuse, :schedule, text}
    end
  end

  defp under_cap(inst) do
    if active_count(inst.id) < @max_active,
      do: :ok,
      else: {:refuse, :cap, "уже #{@max_active} активных напоминаний"}
  end

  # The switch read again: it may have gone off while the gate ran.
  # The bot as it is at the insert (the gate took seconds): still on, and
  # still owned by the chat the reminder is for.
  defp still_ours(inst, chat_id) do
    case Repo.get(Instance, inst.id) do
      nil ->
        {:refuse, :off, "бота нет"}

      %Instance{owner_telegram_id: ^chat_id} = fresh ->
        check_enabled(fresh)

      %Instance{} ->
        {:refuse, :origin, "владелец бота сменился"}
    end
  end

  defp before(deadline) do
    if System.monotonic_time(:millisecond) < deadline,
      do: :ok,
      else: {:refuse, :deadline, "не успел"}
  end

  defp gate(inst, fields, deadline, opts) do
    left = deadline - System.monotonic_time(:millisecond)
    gate_opts = Keyword.take(opts, [:classify]) |> Keyword.put(:timeout_ms, max(left, 1))

    case Gate.check(fields, gate_opts) do
      {:ok, p} ->
        Logger.info("[reminders] #{inst.name} gate: fixed p_fixed=#{inspect(p)}")
        :ok

      {:error, {:task, _} = reason} ->
        {:refuse, {:gate, reason}, "это задача, а не простой текст"}

      {:error, reason} ->
        {:refuse, {:gate, reason}, "проверка не ответила"}
    end
  end

  # Conditional on the bot as it is now, in one transaction with the insert
  # (an owner change cancels in a transaction too: `update_instance/1`).
  # The deadline holds inside it too: checked right before the insert, and the
  # wait for a connection is bounded by what is left.
  defp insert(inst, row, reply, shape, deadline) do
    changeset = Ecto.Changeset.change(%Reminder{}, row)
    left = deadline - System.monotonic_time(:millisecond)

    result =
      if left <= 0 do
        {:error, {:refuse, :deadline, "не успел"}}
      else
        try do
          Repo.transaction(
            fn ->
              # `:reminders_before_insert` (tests): time spent here, as a slow write would.
              hook = Application.get_env(:druzhok, :reminders_before_insert)
              if hook, do: hook.()

              with :ok <- still_ours(inst, row.chat_id),
                   :ok <- before(deadline),
                   {:ok, stored} <- Repo.insert(changeset) do
                stored
              else
                {:refuse, _, _} = refusal -> Repo.rollback(refusal)
                {:error, _} -> Repo.rollback({:refuse, :insert, "не сохранилось"})
              end
            end,
            timeout: left
          )
        rescue
          # No connection within what was left (the wait counts): nothing stored.
          DBConnection.ConnectionError -> {:error, {:refuse, :deadline, "не успел"}}
          # The database busy with another writer: rolled back, nothing stored.
          Exqlite.Error -> {:error, {:refuse, :insert, "не сохранилось"}}
        end
      end

    case result do
      {:ok, stored} ->
        # Committed: from here on the answer is this success, whatever fails.
        answer = committed_answer(reply, shape, stored.id)
        Process.put(@committed, answer)
        quietly("after insert", fn -> after_insert(inst, stored) end)
        answer

      {:error, {:refuse, why, text}} ->
        refuse(inst, why, text)
    end
  end

  defp committed_answer(reply, shape, id) do
    {:ok, reply.(id), structured(shape, id)}
  rescue
    _ -> {:ok, "Напоминание ##{id} поставлено.", %{id: id}}
  end

  defp after_insert(inst, stored) do
    # `:reminders_after_insert` (tests): a failure after the commit.
    hook = Application.get_env(:druzhok, :reminders_after_insert)
    if hook, do: hook.()
    log_stored(inst, stored)
  end

  defp log_stored(inst, stored) do
    Logger.info(
      "[reminders] #{inst.name} add: stored ##{stored.id} #{stored.kind} chars=#{String.length(stored.text)}"
    )
  rescue
    _ -> :ok
  end

  defp duplicate(row) do
    since = DateTime.add(DateTime.utc_now(), -@dup_window_s, :second)

    from(r in Reminder,
      where:
        r.instance_id == ^row.instance_id and r.state == "active" and r.created_at >= ^since and
          r.chat_id == ^row.chat_id and r.text == ^row.text and r.kind == ^row.kind and
          r.schedule == ^row.schedule and r.timezone == ^row.timezone,
      order_by: [desc: r.id]
    )
    |> Repo.all()
    |> Enum.find(fn r ->
      r.thread_id == row.thread_id and times(r) == row.times_left
    end)
  end

  defp times(%Reminder{times_left: nil}), do: nil
  defp times(%Reminder{times_left: left, sent_count: sent}), do: left + (sent || 0)

  defp active_count(instance_id),
    do:
      Repo.aggregate(
        from(r in Reminder, where: r.instance_id == ^instance_id and r.state == "active"),
        :count
      )

  # The reply as a function of the id, everything else computed now.
  defp reply_for(%Reminder{} = r) do
    when_text = Cleohub.local(r.next_at, r.timezone)
    sched = if r.kind == "once", do: "один раз", else: Schedule.describe("every", r.schedule)
    times = if r.times_left, do: ", всего #{r.times_left} раз", else: ""
    text = r.text

    fn id ->
      "Напоминание ##{id} поставлено: #{sched}#{times}, следующее — #{when_text}. " <>
        "Придёт владельцу так: «⏰ #{text}». Отменить — cleohub_reminder_cancel с этим номером."
    end
  end

  defp structured(%Reminder{} = r, id) do
    %{
      id: id,
      kind: r.kind,
      schedule: r.schedule,
      next_at: Cleohub.local(r.next_at, r.timezone),
      times_left: r.times_left,
      text: r.text
    }
  end

  # --- lock ------------------------------------------------------------------

  # One add or list of a bot at a time (spec §2). Waits until `until_ms`
  # (monotonic), else `{:error, :busy}`. A holder that dies releases it.
  defp locked(instance_id, until_ms, fun) do
    id = {{__MODULE__, instance_id}, self()}

    if acquire(id, until_ms) do
      try do
        fun.()
      after
        quietly("lock release", fn -> :global.del_lock(id, [node()]) end)
      end
    else
      {:error, :busy}
    end
  end

  # An add is pending from before it asks for the lock until it is done, so a
  # list can wait for every add that started before it (the lock is not FIFO).
  defp pending(instance_id, register, fun) do
    # Numbered and entered in one step, inside Pending.
    seq = register.(instance_id)

    try do
      fun.(seq)
    after
      quietly("pending cleanup", fn -> Pending.unregister(instance_id, seq) end)
    end
  end

  # The registry restarted since the add registered (it would no longer hold
  # a later list back): refuse rather than store unseen.
  # Still entered (not lost to a table restart), and not numbered below a
  # list that has already run (it could not have waited for this add).
  defp still_pending(instance_id, seq) do
    if Pending.registered?(instance_id, seq) and seq > Pending.covered(instance_id),
      do: :ok,
      else: {:refuse, :pending, "не успел"}
  end

  defp wait_adds(instance_id, seq, until_ms) do
    earlier? =
      try do
        Pending.seqs(instance_id) |> Enum.any?(&(&1 < seq))
      rescue
        # The table restarting: wait for it like for an add.
        ArgumentError -> true
      end

    cond do
      not earlier? ->
        :ok

      System.monotonic_time(:millisecond) >= until_ms ->
        {:error, :busy}

      true ->
        Process.sleep(20)
        wait_adds(instance_id, seq, until_ms)
    end
  end

  defp acquire(id, until_ms) do
    cond do
      :global.set_lock(id, [node()], 0) ->
        true

      System.monotonic_time(:millisecond) >= until_ms ->
        false

      true ->
        Process.sleep(20)
        acquire(id, until_ms)
    end
  end

  # --- list / cancel ---------------------------------------------------------

  @doc false
  # Like add: the owner's private chat only, the owner as they are now.
  def list_tool(%Instance{} = inst, origin) do
    # From Pending, so every add with a lower number is already in its table.
    seq = Pending.next_seq()
    until = System.monotonic_time(:millisecond) + @list_wait_ms

    result =
      with :ok <- wait_adds(inst.id, seq, until),
           do: locked(inst.id, until, fn -> list_checked(inst, origin, seq) end)

    case result do
      {:error, :busy} -> {:error, "Не удалось прочитать напоминания: попробуй ещё раз."}
      other -> other
    end
  end

  defp list_checked(inst, origin, seq) do
    case owners_chat(inst, origin) do
      {:ok, owner} ->
        # Every add numbered below this list is now covered by it: one that
        # was not yet in the table (and so not waited for) must not store.
        Pending.cover(inst.id, seq)
        list_now(inst, owner)

      :refused ->
        {:error, "Список напоминаний — только в личном чате владельца."}
    end
  end

  # `{:ok, chat_id}` (the owner, as validated now; the one value every query
  # of the operation uses) or `:refused`.
  defp owners_chat(inst, origin) do
    case Repo.get(Instance, inst.id) do
      %Instance{} = fresh ->
        case origin(fresh, origin) do
          {:ok, %{chat_id: chat_id}} -> {:ok, chat_id}
          _ -> :refused
        end

      nil ->
        :refused
    end
  end

  defp list_now(inst, owner) do
    active = rows(inst.id, owner, "active", [asc: :next_at], @max_active)
    failed = rows(inst.id, owner, "failed", [desc: :updated_at], 20)

    sent =
      from(r in Reminder,
        where: r.instance_id == ^inst.id and not is_nil(r.last_sent_at),
        order_by: [desc: r.last_sent_at],
        limit: 20
      )
      |> owned(owner)
      |> Repo.all()

    lines =
      case active do
        [] -> ["Активных простых напоминаний нет."]
        list -> ["Активные:" | Enum.map(list, &active_line/1)]
      end ++
        if(failed == [], do: [], else: ["Не отправлены:" | Enum.map(failed, &failed_line/1)]) ++
        if(sent == [], do: [], else: ["Последние отправленные:" | Enum.map(sent, &sent_line/1)]) ++
        ["Напоминания, поставленные через cronjob, смотри в cronjob."]

    {:ok, Enum.join(lines, "\n"),
     %{
       active: Enum.map(active, &item/1),
       failed: Enum.map(failed, &item/1),
       sent: Enum.map(sent, &item/1)
     }}
  end

  defp rows(instance_id, owner, state, order, limit) do
    from(r in Reminder,
      where: r.instance_id == ^instance_id and r.state == ^state,
      order_by: ^order,
      limit: ^limit
    )
    |> owned(owner)
    |> Repo.all()
  end

  # Owner-facing reads and cancels: only the current owner's chat (rows made
  # for a former owner stay for the operator, never for the new owner).
  defp current_owner(instance_id) do
    from(i in Instance, where: i.id == ^instance_id, select: i.owner_telegram_id)
    |> Repo.one()
  end

  defp owned(q, owner) when is_integer(owner), do: where(q, [r], r.chat_id == ^owner)
  defp owned(q, _), do: where(q, [r], false)

  defp active_line(r) do
    left = if r.times_left, do: ", осталось #{r.times_left} раз", else: ""

    "- ##{r.id}: #{human(r)}#{left}; следующее — #{Cleohub.local(r.next_at, r.timezone)}. «#{r.text}»"
  end

  defp failed_line(r),
    do: "- ##{r.id}: #{human(r)}; не отправлено: #{r.last_error || "ошибка"}. «#{r.text}»"

  defp sent_line(r) do
    note = if r.last_error, do: " (#{r.last_error})", else: ""
    "- ##{r.id}: отправлено #{Cleohub.local(r.last_sent_at, r.timezone)}#{note}. «#{r.text}»"
  end

  defp human(%Reminder{kind: "once"} = r) do
    at =
      case DateTime.from_iso8601(r.schedule) do
        {:ok, dt, _} -> dt
        _ -> r.next_at
      end

    "один раз, " <> Cleohub.local(at, r.timezone)
  end

  defp human(%Reminder{} = r), do: Schedule.describe("every", r.schedule)

  defp item(r) do
    %{
      id: r.id,
      state: r.state,
      kind: r.kind,
      schedule: r.schedule,
      next_at: if(r.state == "active", do: Cleohub.local(r.next_at, r.timezone)),
      times_left: r.times_left,
      sent_count: r.sent_count,
      last_sent_at: Cleohub.local(r.last_sent_at, r.timezone),
      last_error: r.last_error,
      text: r.text
    }
  end

  @doc false
  def cancel_tool(%Instance{} = inst, id, origin) do
    case {owners_chat(inst, origin), int(id)} do
      {:refused, _} ->
        {:error, "Отменять напоминания можно только в личном чате владельца."}

      {{:ok, _}, nil} ->
        {:error, "Нужен номер напоминания (id) из cleohub_reminder_list."}

      {{:ok, owner}, n} ->
        case cancel(inst.id, owner, n) do
          1 ->
            Logger.info("[reminders] #{inst.name} ##{n} canceled by the bot")
            {:ok, "Напоминание ##{n} отменено.", %{id: n, canceled: true}}

          0 ->
            {:error,
             "Активного напоминания ##{n} нет. Посмотри cleohub_reminder_list (или cronjob)."}
        end
    end
  end

  defp int(n) when is_integer(n), do: n
  defp int(n) when is_float(n) and n == trunc(n), do: trunc(n)

  defp int(s) when is_binary(s) do
    case Integer.parse(String.trim_leading(String.trim(s), "#")) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp int(_), do: nil

  defp cancel(instance_id, owner, id) do
    {n, _} =
      from(r in Reminder,
        where: r.id == ^id and r.instance_id == ^instance_id and r.state == "active"
      )
      |> owned(owner)
      |> Repo.update_all(set: [state: "canceled", updated_at: now()])

    n
  end

  @doc """
  Save a bot's changeset. A new owner (`owner_telegram_id`) cancels the bot's
  active reminders in the same transaction (they were made for the old
  owner's chat): `last_error` «владелец бота сменился». A send already
  connecting is not stopped (its mark then finds the row canceled).
  """
  def update_instance(%Ecto.Changeset{} = cs) do
    if Map.has_key?(cs.changes, :owner_telegram_id) and cs.data.id do
      Repo.transaction(fn ->
        case Repo.update(cs) do
          {:ok, inst} ->
            from(r in Reminder, where: r.instance_id == ^inst.id and r.state == "active")
            |> Repo.update_all(
              set: [state: "canceled", last_error: "владелец бота сменился", updated_at: now()]
            )

            inst

          {:error, cs} ->
            Repo.rollback(cs)
        end
      end)
    else
      Repo.update(cs)
    end
  end

  @doc "Cancel every active reminder of a bot (nil: of every bot). The count."
  def cancel_all(instance_id) do
    q = from(r in Reminder, where: r.state == "active")
    q = if instance_id, do: where(q, [r], r.instance_id == ^instance_id), else: q
    {n, _} = Repo.update_all(q, set: [state: "canceled", updated_at: now()])
    n
  end

  # --- panel -----------------------------------------------------------------

  @doc """
  The bot's reminders for the panel's «Задачи» (`Panel.jobs/2`), in its job
  shape, read only: active and failed ones, marked «напоминание». `owner` is
  the Telegram user the panel authenticated; none unless the bot is still
  theirs, and only their chat's.
  """
  def panel_jobs(%Instance{id: id}, owner) when is_integer(id) and is_integer(owner) do
    # The owner the panel authenticated, and the bot still theirs.
    owner = if current_owner(id) == owner, do: owner

    from(r in Reminder,
      where: r.instance_id == ^id and r.state in ["active", "failed"],
      order_by: [asc: r.state, asc: r.next_at],
      limit: 70
    )
    |> owned(owner)
    |> Repo.all()
    |> Enum.map(fn r ->
      %{
        id: "reminder-#{r.id}",
        kind: "reminder",
        origin_platform: "telegram",
        enabled: r.state == "active",
        name: "Напоминание: " <> String.slice(r.text, 0, 50),
        prompt: r.text,
        schedule: "напоминание · " <> human(r),
        state: if(r.state == "active", do: "scheduled", else: "error"),
        next_run_at: if(r.state == "active", do: DateTime.to_iso8601(r.next_at)),
        last_run_at: r.last_sent_at && DateTime.to_iso8601(r.last_sent_at),
        last_status: r.last_error,
        repeat: if(r.times_left, do: %{times: times(r), completed: r.sent_count})
      }
    end)
  end

  def panel_jobs(_, _), do: []

  # --- sending ---------------------------------------------------------------

  @doc """
  One poller pass: claim and send every due row of a bot that is active and
  not being deleted (spec §5). A claim is an optimistic lock on the row as the
  pass read it (`next_at`, `due_at`, `tries`, `sent_count`, the previous claim)
  and sets a fresh `claim_token`; every mark is conditional on that token, so a
  stale pass can neither claim nor mark, and a row is sent at most once per
  due time. Each row's work is bounded (`:reminders_send_timeout_ms`, 30 s,
  well under the 2-minute lease); one cut off keeps its claim, and the lease
  recovery counts it as maybe delivered. Returns `:full` when the pass claimed
  and handled a whole batch (more may be due: the poller runs again at once),
  else how many rows it handled.
  """
  def send_due(now \\ DateTime.utc_now()) do
    now = usec(now)
    cutoff = DateTime.add(now, -@lease_s, :second)
    batch = Application.get_env(:druzhok, :reminders_batch, @batch)
    row_timeout = Application.get_env(:druzhok, :reminders_send_timeout_ms, @row_timeout_ms)
    # Each row's own time: `now` plus what the pass has taken so far, so a retry
    # delay or a next time counts from that row's send, not the pass's start.
    started = System.monotonic_time(:millisecond)

    clock = fn ->
      usec(DateTime.add(now, System.monotonic_time(:millisecond) - started, :millisecond))
    end

    from(r in Reminder,
      join: i in Instance,
      on: i.id == r.instance_id,
      where:
        r.state == "active" and r.next_at <= ^now and
          (is_nil(r.claimed_at) or r.claimed_at < ^cutoff) and
          i.active == true and i.delete_requested == false,
      order_by: r.next_at,
      limit: ^batch,
      select: r
    )
    |> Repo.all()
    |> Task.async_stream(&process_row(&1, clock),
      max_concurrency: 8,
      ordered: false,
      timeout: row_timeout,
      on_timeout: :kill_task
    )
    # Only rows claimed and marked count: a lost claim, a crash or a send cut
    # off never makes the poller run again without its pause.
    |> Enum.count(&match?({:ok, {1, _}}, &1))
    |> then(&if(&1 >= batch, do: :full, else: &1))
  end

  @doc false
  # One row as a pass read it (`r` may be stale: the claim decides). `clock`
  # gives the row's own time; a DateTime is a fixed one (tests).
  def process_row(%Reminder{} = r, %DateTime{} = now), do: process_row(r, fn -> usec(now) end)

  def process_row(%Reminder{} = r, clock) when is_function(clock, 0) do
    now = clock.()

    # An expired claim resolves the occurrence it was sending, nothing newer.
    {due, tries} =
      if r.claimed_at, do: {r.due_at || r.next_at, r.tries}, else: due_for(r, now)

    case claim(r, due, tries, now) do
      {:ok, claimed} -> handle(claimed, r, now, clock)
      :lost -> :lost
    end
  rescue
    e ->
      Logger.error("[reminders] ##{r.id} pass crashed: #{crash_class(e)}")
      :crashed
  end

  # The occurrence this claim sends, and its tries so far: a retry keeps its
  # own, unless a recurring row has a newer occurrence due since, which is
  # taken on its own with a fresh budget; a recurring row late by more than
  # one period catches up with the latest one only.
  defp due_for(%Reminder{kind: "once", due_at: %DateTime{} = due} = r, _now), do: {due, r.tries}
  defp due_for(%Reminder{kind: "once", next_at: next} = r, _now), do: {next, r.tries}

  defp due_for(%Reminder{due_at: %DateTime{} = due} = r, now) do
    case Schedule.latest_by(r.schedule, r.timezone, due, now) do
      ^due -> {due, r.tries}
      latest -> {latest, 0}
    end
  end

  defp due_for(%Reminder{} = r, now),
    do: {Schedule.latest_by(r.schedule, r.timezone, r.next_at, now), r.tries}

  defp claim(r, due, tries, now) do
    bots =
      from(i in Instance, where: i.active == true and i.delete_requested == false, select: i.id)

    cutoff = DateTime.add(now, -@lease_s, :second)

    q =
      from(x in Reminder,
        where:
          x.id == ^r.id and x.state == "active" and x.next_at == ^r.next_at and
            x.next_at <= ^now and x.tries == ^r.tries and x.sent_count == ^r.sent_count and
            x.instance_id in subquery(bots)
      )
      |> same(:due_at, r.due_at)
      |> same(:claim_token, r.claim_token)

    q =
      case r.claimed_at do
        nil -> where(q, [x], is_nil(x.claimed_at))
        at -> where(q, [x], x.claimed_at == ^at and x.claimed_at < ^cutoff)
      end

    token = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    case Repo.update_all(q,
           set: [claimed_at: now, claim_token: token, due_at: due, tries: tries, updated_at: now]
         ) do
      {1, _} -> {:ok, %{r | claimed_at: now, claim_token: token, due_at: due, tries: tries}}
      _ -> :lost
    end
  end

  defp same(q, field, nil), do: where(q, [x], is_nil(field(x, ^field)))
  defp same(q, field, value), do: where(q, [x], field(x, ^field) == ^value)

  # `r` is the claimed row, `read` the row as the pass read it.
  defp handle(r, read, now, clock) do
    late = DateTime.diff(now, r.due_at, :second)
    # The bot as it is now, not as the pass read it.
    inst = Repo.get(Instance, r.instance_id)

    cond do
      # A lease that expired with no mark: a crash or a cut-off send. Maybe
      # delivered, whatever the bot's state now: never released, never resent.
      read.claimed_at != nil ->
        log(inst, r, "lease expired, counted as sent")
        counted(r, now, @unknown, from: r.due_at)

      inst == nil or inst.active != true or inst.delete_requested == true ->
        # Stopped or deleting since the pass read it, nothing tried: the row
        # waits as it was.
        release(r, read)

      r.kind == "once" and late > @once_late_s ->
        log(inst, r, "missed by #{div(late, 3600)} h")
        mark(r, failed(r, now, "пропущено"))

      # Retries too: an occurrence over 1 h old is not sent any more.
      r.kind == "every" and late >= @catch_up_s ->
        log(inst, r, "missed by #{div(late, 60)} min, skipped")
        mark(r, advance(r, now, last_error: "пропущено"))

      r.chat_id != inst.owner_telegram_id ->
        log(inst, r, "owner changed, not sent")
        mark(r, failed(r, now, "владелец бота сменился"))

      true ->
        deliver(r, inst, clock)
    end
  end

  defp release(r, read) do
    from(x in Reminder, where: x.id == ^r.id and x.claim_token == ^r.claim_token)
    |> Repo.update_all(
      set: [claimed_at: nil, claim_token: nil, due_at: read.due_at, tries: read.tries]
    )
  end

  defp deliver(r, inst, clock) do
    opts = if r.thread_id, do: %{message_thread_id: thread(r.thread_id)}, else: %{}

    finch = Application.get_env(:druzhok, :reminders_finch, Druzhok.Reminders.Finch)
    send = Application.get_env(:druzhok, :reminders_send, &API.send_message_status/5)
    # Only the certain pre-request cases (`{:not_sent, _}`, a connection
    # never opened) retry; any other failure, raise or exit is maybe
    # delivered: a rare missed reminder, never a double one.
    outcome =
      try do
        send.(inst.telegram_token, r.chat_id, "⏰ " <> r.text, opts,
          finch: finch,
          pool_timeout: Application.get_env(:druzhok, :reminders_pool_timeout_ms, 5_000)
        )
        |> outcome()
      rescue
        _ -> {:unknown, "crash"}
      catch
        _, _ -> {:unknown, "crash"}
      end

    # After the send: a retry waits from here, the next time is the first after it.
    now = clock.()

    case outcome do
      :ok ->
        log(inst, r, "sent")

        mark(
          r,
          advance(r, now, sent: true, last_error: nil) ++ [last_sent_at: now, fail_streak: 0]
        )

      {:retry, after_s, why} ->
        tries = r.tries + 1

        if tries >= @max_tries do
          log(inst, r, "#{why}, #{tries} tries, skipped")
          error = "Telegram не принял #{tries} раз (#{why})"

          mark(
            r,
            if(r.kind == "once",
              do: failed(r, now, error),
              else: advance(r, now, last_error: error)
            )
          )
        else
          log(inst, r, "#{why}, retry in #{after_s} s")

          mark(r,
            tries: tries,
            next_at: DateTime.add(now, after_s, :second),
            claimed_at: nil,
            claim_token: nil,
            updated_at: now
          )
        end

      {:refused, code} ->
        error = "Telegram отказал (#{code})"
        log(inst, r, "refused #{code}")

        cond do
          r.kind == "once" ->
            mark(r, failed(r, now, error))

          r.fail_streak + 1 >= @max_fail_streak ->
            mark(r, failed(r, now, error) ++ [fail_streak: r.fail_streak + 1])

          true ->
            mark(r, advance(r, now, last_error: error) ++ [fail_streak: r.fail_streak + 1])
        end

      {:unknown, why} ->
        log(inst, r, "#{why}, not resent")
        counted(r, now, @unknown)
    end
  end

  # Maybe delivered: counts as sent (so not a refusal in a row), never sent again.
  # `from:` the occurrence it was: the next one is the first after it, even if
  # already due (an expired claim leaves a newer occurrence to its own claim).
  defp counted(r, now, error, opts \\ []),
    do:
      mark(
        r,
        advance(r, now, [sent: true, last_error: error] ++ opts) ++
          [last_sent_at: now, fail_streak: 0]
      )

  defp thread(t) do
    case Integer.parse(t) do
      {n, ""} -> n
      _ -> t
    end
  end

  @never_opened [:econnrefused, :nxdomain, :ehostunreach, :enetunreach]

  @doc false
  # What a send's result means (spec §5): `:ok`; `{:retry, seconds, why}`,
  # nothing was sent; `{:refused, code}` for good (`Cabinet.undeliverable?/1`);
  # `{:unknown, why}`, which may have been delivered.
  def outcome({:ok, _}), do: :ok
  def outcome({:error, :no_token}), do: {:refused, "нет токена"}
  # Finch failed before it had a connection: certainly not sent.
  def outcome({:error, {:not_sent, why}}), do: {:retry, @default_retry_s, "not sent: #{why}"}

  # The HTTP status decides (`API.send_message_status/4`), whatever the body says.
  def outcome({:error, {:http, 429, body}}), do: {:retry, retry_after(telegram_body(body)), "429"}
  def outcome({:error, {:http, status, _}}) when status in 400..499, do: {:refused, status}
  def outcome({:error, {:http, status, _}}), do: {:unknown, "http #{status}"}

  def outcome({:error, %{__struct__: s, reason: reason}})
      when s in [Mint.TransportError, Finch.TransportError] do
    cond do
      reason in @never_opened -> {:retry, @default_retry_s, "connect #{reason}"}
      # Mint does not say whether a TLS alert came in the handshake or while
      # the reply was read (after the message went out): maybe delivered.
      match?({:tls_alert, _}, reason) -> {:unknown, "tls alert"}
      true -> {:unknown, "transport #{inspect(reason) |> String.slice(0, 60)}"}
    end
  end

  def outcome({:error, reason}) do
    body = telegram_body(reason)
    code = body && body["error_code"]

    cond do
      code == 429 ->
        {:retry, retry_after(body), "429"}

      Druzhok.Cabinet.undeliverable?(reason) ->
        {:refused, code}

      is_integer(code) ->
        {:unknown, "http #{code}"}

      true ->
        {:unknown, "no answer"}
    end
  end

  def outcome(_), do: {:unknown, "odd reply"}

  defp telegram_body(%{"error_code" => _} = body), do: body

  defp telegram_body(reason) when is_binary(reason) do
    case Jason.decode(reason) do
      {:ok, %{"error_code" => _} = body} -> body
      _ -> nil
    end
  end

  defp telegram_body(_), do: nil

  # Telegram's own value, uncapped: the lateness rules decide whether the
  # retry is still worth sending when it comes.
  defp retry_after(%{"parameters" => %{"retry_after" => s}}) when is_integer(s) and s > 0, do: s

  defp retry_after(_), do: @default_retry_s

  # The fields that move a row past its occurrence: the next one, or done.
  # `sent: true` counts the occurrence against `times`.
  defp advance(r, now, opts) do
    sent? = Keyword.get(opts, :sent, false)
    times_left = if sent? and r.times_left, do: r.times_left - 1, else: r.times_left
    sent_count = if sent?, do: r.sent_count + 1, else: r.sent_count

    base = [
      last_error: Keyword.get(opts, :last_error),
      sent_count: sent_count,
      times_left: times_left,
      due_at: nil,
      tries: 0,
      claimed_at: nil,
      claim_token: nil,
      updated_at: now
    ]

    cond do
      r.kind == "once" ->
        base ++ [state: if(sent?, do: "done", else: "failed")]

      times_left != nil and times_left <= 0 ->
        base ++ [state: "done"]

      true ->
        t = Keyword.get(opts, :from, now)
        base ++ [next_at: Schedule.next_after(r.schedule, r.timezone, r.due_at, t)]
    end
  end

  defp failed(_r, now, error),
    do: [
      state: "failed",
      last_error: error,
      due_at: nil,
      tries: 0,
      claimed_at: nil,
      claim_token: nil,
      updated_at: now
    ]

  # Only the claim that is still ours, on a row still active (a cancel wins).
  # A mark that finds no such row changes nothing.
  defp mark(r, fields) do
    fields = Keyword.new(fields)

    from(x in Reminder,
      where: x.id == ^r.id and x.claim_token == ^r.claim_token and x.state == "active"
    )
    |> Repo.update_all(set: fields)
  end

  defp log(nil, r, what), do: Logger.info("[reminders] bot #{r.instance_id} ##{r.id} #{what}")
  defp log(inst, r, what), do: Logger.info("[reminders] #{inst.name} ##{r.id} #{what}")

  defp now, do: DateTime.utc_now()

  defp usec(%DateTime{microsecond: {us, _}} = dt), do: %{dt | microsecond: {us, 6}}

  # --- operator --------------------------------------------------------------

  @doc "Rows for `ops/druzhok reminders list`: `[{bot name, reminder}]`, active first."
  def operator_list(instance_id \\ nil) do
    q =
      from(r in Reminder,
        join: i in Instance,
        on: i.id == r.instance_id,
        where: r.state in ["active", "failed"],
        order_by: [asc: i.name, asc: r.state, asc: r.next_at],
        select: {i.name, r}
      )

    q = if instance_id, do: where(q, [r], r.instance_id == ^instance_id), else: q
    Repo.all(q)
  end

  @doc "How many active reminders a bot has."
  def active(instance_id), do: active_count(instance_id)
end
