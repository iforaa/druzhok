defmodule Druzhok.Cleohub do
  @moduledoc """
  CleoHub's own tools for a tenant bot, served to hermes as the MCP server
  `cleohub` (`DruzhokWebWeb.CleohubMcpController`, spec «CleoHub skill — phase 1»).
  The bot asks about its plan, the plans on offer, what it can do, its file space, operator
  notices, an invite link, redraws its avatar, and orders a song for its owner
  (`Druzhok.Music`, confirmed by the owner in the panel). Every tool takes the bot's
  row and the call's arguments and returns `{:ok, text, structured}` or
  `{:error, text}`; texts are short and Russian, for the model to retell.

  Never a balance or a credit figure: the plan, its windows and the prices on
  offer only. Payment and plan changes stay in «Кабинет».
  """

  require Logger

  alias Druzhok.{Avatar, Instance, Panel, Ruoc, Settings}
  alias Druzhok.Cleohub.AvatarLimit
  alias Druzhok.Telegram.API

  @ruoc_timeout_ms 10_000
  @max_description 300

  @tools [
    %{
      name: "cleohub_account",
      description:
        "Тариф этого бота в CleoHub: название, статус, до какого числа оплачен, сколько израсходовано " <>
          "лимита на 5 часов и на неделю и когда они обновятся. Вызывай, когда спрашивают про тариф, " <>
          "лимиты или «сколько осталось». Даты и время в ответе уже в часовом поясе владельца: называй их как есть.",
      inputSchema: %{type: "object", properties: %{}, required: []}
    },
    %{
      name: "cleohub_plans",
      description:
        "Тарифы CleoHub, которые сейчас можно купить: название, описание, цена за период; отмечен " <>
          "текущий тариф бота. Вызывай, когда спрашивают о других тарифах или ценах.",
      inputSchema: %{type: "object", properties: %{}, required: []}
    },
    %{
      name: "cleohub_help",
      description:
        "Что умеет бот CleoHub и чего не умеет, плюс ответы на частые вопросы владельца. Вызывай, " <>
          "когда спрашивают «что ты умеешь», «как это работает» или о сервисе Cleo.",
      inputSchema: %{type: "object", properties: %{}, required: []}
    },
    %{
      name: "cleohub_notices",
      description:
        "Текущие уведомления CleoHub: сбои, работы, новости. Вызывай, когда спрашивают, не сломалось ли " <>
          "что-то, или что нового.",
      inputSchema: %{type: "object", properties: %{}, required: []}
    },
    %{
      name: "cleohub_invite",
      description:
        "Ссылка-приглашение для друга, чтобы он создал своего бота, и что за неё начислят. Вызывай, " <>
          "когда просят ссылку для друга или спрашивают о приглашениях.",
      inputSchema: %{type: "object", properties: %{}, required: []}
    },
    %{
      name: "cleohub_storage",
      description:
        "Сколько места для файлов занято и свободно у этого бота сейчас (МБ) и в каком оно состоянии: " <>
          "ok, warn (почти занято) или full (закончилось). Вызывай перед большой работой с файлами " <>
          "(архивы, много файлов, видео) и когда спрашивают про место или память для файлов.",
      inputSchema: %{type: "object", properties: %{}, required: []}
    },
    %{
      name: "cleohub_set_avatar",
      description:
        "Нарисовать боту новую аватарку по описанию и поставить её. Работает в фоне: результат придёт " <>
          "владельцу отдельным сообщением примерно через минуту. Не больше 3 раз в день.",
      inputSchema: %{
        type: "object",
        properties: %{
          description: %{
            type: "string",
            description: "Как должна выглядеть аватарка, своими словами, до 300 символов.",
            maxLength: @max_description
          }
        },
        required: ["description"]
      }
    }
  ]

  @music_tools [
    %{
      name: "cleohub_music_models",
      description:
        "Модели, которые сочиняют музыку и песни (в том числе по записи владельца): название, чем хороша, поёт ли слова, цена. " <>
          "Первая — лучшая и используется по умолчанию. Вызывай, когда просят песню или музыку и нужно выбрать модель.",
      inputSchema: %{type: "object", properties: %{}, required: []}
    },
    %{
      name: "cleohub_make_music",
      description: """
      Сочинить песню или музыку для владельца. Два способа:
      1. **По описанию** (по умолчанию): description — жанр, темп, инструменты, голос, настроение; lyrics — текст, если
         нужна песня со словами (без текста получится музыка без слов).
      2. **По записи владельца** — только если владелец прямо попросил в этом запросе сделать по его записи. Звучание,
         голос и стиль задаёт сама запись; модель получает только запись и lyrics, description не нужен. Голосовое,
         в котором владелец просит или жалуется, — не запись для песни.

      Если владельцу не понравилась песня: не повторяй прошлый заказ. Убери reference, напиши новое короткое описание
      того, что он хочет услышать (100–300 символов), и новый текст, если он не просил оставить слова. Не называй
      исполнителей и стили, которые не понравились, даже с «без» или «не» — модель от этого делает их сильнее.

      Это платно: цену видит и оплату подтверждает владелец кнопкой «Оплатить». Кнопка придёт сразу после твоего
      ответа. Ответь коротко. Что стало с песней, ты узнаешь отдельным событием. Одна песня за раз; новый заказ
      заменяет прошлый неоплаченный.
      """,
      inputSchema: %{
        type: "object",
        properties: %{
          description: %{type: "string", maxLength: 1000, description: "Только для песни по описанию: жанр, темп, инструменты, голос, настроение. Пиши, что нужно, а не чего не нужно. До 1000 символов."},
          lyrics: %{type: "string", description: "Текст песни. Без него — музыка без слов. Для песни по записи обязателен."},
          reference: %{type: "integer", minimum: 1, maximum: 3, description: "Только если владелец прямо просит песню по своей записи. 1 — последняя голосовая или аудио, 2 — перед ней, 3 — ещё раньше. Голосовое с просьбой или жалобой — не запись."},
          repeat: %{type: "boolean", description: "true — владелец просит ещё вариант того же самого (та же запись или описание и тот же текст)."},
          model: %{type: "string", description: "id модели из cleohub_music_models. Без него — лучшая."},
          duration: %{type: "integer", description: "Длина в секундах, только для моделей с выбором длины."}
        },
        required: []
      }
    }
  ]

  @doc """
  The tools bot `inst` is offered, as MCP's `tools/list` gives them: the same
  for every bot, plus the plain reminder tools where `Druzhok.Reminders.tools/1`
  says (its switch, or reminders left after a switch-off).
  """
  def tools(%Instance{} = inst), do: @tools ++ @music_tools ++ Druzhok.Reminders.tools(inst)

  @doc """
  Whether `name` is one of the tools of any bot. Global, so a call to a
  reminder tool a bot loaded before a switch-off reaches `call/4` (and its
  refusal), never the unknown-tool error.
  """
  def tool?(name),
    do: Enum.any?(@tools ++ @music_tools ++ Druzhok.Reminders.all_tools(), &(&1.name == name))

  # Added by the fork's cleohub plugin to every call; music needs only the origin for replacements.
  @origin_keys ["_origin", "_turn_text"]

  @doc """
  Run tool `name` for bot `inst`: `{:ok, text, structured}` or `{:error, text}`.
  `opts[:started_ms]`: when the request came in (monotonic ms), for the
  reminder add's deadline.
  """
  def call(inst, name, args, opts \\ [])

  def call(%Instance{} = inst, name, args, opts) when is_map(args) do
    cond do
      Druzhok.Reminders.tool?(name) -> Druzhok.Reminders.call(inst, name, args, opts)
      name == "cleohub_make_music" -> call_tool(inst, name, Map.delete(args, "_turn_text"))
      true -> call_tool(inst, name, Map.drop(args, @origin_keys))
    end
  rescue
    e ->
      reason = if name == "cleohub_make_music", do: inspect(e.__struct__), else: String.slice(Exception.message(e), 0, 200)
      Logger.error("[cleohub] #{inst.name} #{name} crashed: #{reason}")
      {:error, "Не получилось, попробуйте позже."}
  end

  defp call_tool(inst, name, args) do
    case name do
      "cleohub_account" -> account(inst)
      "cleohub_plans" -> plans(inst)
      "cleohub_help" -> help(inst)
      "cleohub_notices" -> notices()
      "cleohub_invite" -> invite(inst)
      "cleohub_storage" -> storage(inst)
      "cleohub_set_avatar" -> set_avatar(inst, args["description"])
      "cleohub_music_models" -> Druzhok.Music.models_tool(inst)
      "cleohub_make_music" -> Druzhok.Music.request_tool(inst, args)
    end
  end

  # --- cleohub_storage -------------------------------------------------------

  @where_to_free "попроси меня удалить ненужное или удали сам в «Кабинет → Файлы»"

  # A live reading (written to the row); the row's last one when that fails.
  defp storage(inst) do
    raw =
      case Druzhok.DiskCheck.live(inst) do
        {:ok, r} -> r
        # Quotas off here: nothing is limited, use unknown.
        other when other in [:off, :unknown] -> :none
        {:error, _} -> if inst.disk_checked_at, do: Druzhok.DiskLimit.reading(inst)
      end

    case raw do
      :none ->
        {:ok, "Место для файлов: лимита нет.",
         %{used_mb: nil, limit_mb: nil, free_mb: nil, state: "ok", where_to_free: @where_to_free}}

      %{used_kb: used} when is_integer(used) ->
        r = Druzhok.DiskLimit.shown(raw, inst)
        storage_result(r, used, r.limit_kb)

      _ ->
        {:error, "Не удалось узнать, сколько места занято. Попробуй позже."}
    end
  end

  defp storage_result(r, used, limit) when is_integer(limit) and limit > 0 do
    used_mb = div(used + 512, 1024)
    limit_mb = div(limit, 1024)
    free_mb = max(div(limit - used, 1024), 0)

    state =
      case Druzhok.DiskLimit.pct(r) do
        pct when pct >= 98 -> "full"
        pct when pct >= 80 -> "warn"
        _ -> "ok"
      end

    text =
      "Место для файлов: занято #{used_mb} МБ из #{limit_mb} МБ, свободно #{free_mb} МБ." <>
        case state do
          "full" -> " Место закончилось: новых файлов не создавай, скажи владельцу, что можно удалить."
          "warn" -> " Места почти нет: предложи владельцу удалить ненужное."
          _ -> ""
        end

    {:ok, text,
     %{used_mb: used_mb, limit_mb: limit_mb, free_mb: free_mb, state: state, where_to_free: @where_to_free}}
  end

  defp storage_result(_r, used, _no_limit) do
    used_mb = div(used + 512, 1024)

    {:ok, "Место для файлов: занято #{used_mb} МБ, лимита нет.",
     %{used_mb: used_mb, limit_mb: nil, free_mb: nil, state: "ok", where_to_free: @where_to_free}}
  end

  # --- cleohub_account -------------------------------------------------------

  defp account(inst) do
    case Ruoc.balance(inst.ruoc_api_key, receive_timeout: @ruoc_timeout_ms) do
      {:ok, bal} ->
        sub = bal.subscription
        limits = bal.limits
        trial = bal.trial
        tz = inst.timezone

        lines =
          [
            plan_line(sub, limits, tz),
            limits && window_line("Лимит на 5 часов", limits.session, tz),
            limits && window_line("Лимит на неделю", limits.weekly, tz),
            limits && limits.pool && window_line("Общий бесплатный лимит на сегодня", limits.pool, tz),
            limits && spent_line(limits.spent),
            trial && trial_line(trial, tz),
            "Оплатить или сменить тариф — в «Кабинете» (кнопка меню бота)."
          ]
          |> Enum.reject(&(&1 in [nil, false]))

        structured = %{
          plan: plan_name(sub, limits),
          status: sub && sub.status,
          period_end: sub && local(sub.period_end, tz),
          session: limits && window_map(limits.session, tz),
          weekly: limits && window_map(limits.weekly, tz),
          pool: limits && limits.pool && window_map(limits.pool, tz),
          spent: limits && limits.spent,
          trial: trial && %{state: trial.state, ends_at: local(trial.ends_at, tz)}
        }

        {:ok, Enum.join(lines, "\n"), structured}

      {:error, reason} ->
        Logger.warning("[cleohub] #{inst.name} account: #{reason}")
        {:error, "Не удалось узнать тариф: сервис не ответил. Попробуйте чуть позже."}
    end
  end

  defp plan_name(sub, limits), do: (sub && sub.plan_name) || (limits && limits.plan_name)

  defp plan_line(nil, nil, _tz), do: "Тарифа сейчас нет."

  defp plan_line(sub, limits, tz) do
    name = plan_name(sub, limits)

    case sub do
      %{status: status, period_end: period_end} ->
        until = if period_end, do: ", оплачен до #{local(period_end, tz)}", else: ""
        "Тариф: «#{name}» (#{status_word(status)})#{until}."

      nil ->
        "Тариф: «#{name}»."
    end
  end

  defp status_word("active"), do: "действует"
  defp status_word("past_due"), do: "ждёт оплаты"
  defp status_word("canceled"), do: "отменён"
  defp status_word("cancelled"), do: "отменён"
  defp status_word("expired"), do: "закончился"
  defp status_word(other), do: to_string(other)

  defp window_line(label, %{used_percent: pct, resets_at: at}, tz) do
    reset = if at, do: ", обновится #{local(at, tz)}", else: ""
    "#{label}: израсходовано #{pct} %#{reset}."
  end

  defp spent_line("session"), do: "Сейчас лимит на 5 часов исчерпан."
  defp spent_line("weekly"), do: "Сейчас лимит на неделю исчерпан."
  defp spent_line("pool"), do: "Сейчас общий бесплатный лимит на сегодня исчерпан."
  defp spent_line(_), do: nil

  defp trial_line(%{state: "open", ends_at: at}, tz),
    do: "Пробный период идёт" <> if(at, do: " до #{local(at, tz)}.", else: ".")

  defp trial_line(%{state: "ended"}, _tz), do: "Пробный период закончился."
  defp trial_line(%{state: "paused"}, _tz), do: "Пробный период приостановлен."
  defp trial_line(_, _tz), do: nil

  defp window_map(%{used_percent: pct, resets_at: at}, tz),
    do: %{used_percent: pct, resets_at: local(at, tz)}

  # --- cleohub_plans ---------------------------------------------------------

  defp plans(inst) do
    current =
      case Ruoc.balance(inst.ruoc_api_key, receive_timeout: @ruoc_timeout_ms) do
        {:ok, bal} -> plan_name(bal.subscription, bal.limits)
        {:error, _} -> nil
      end

    case Ruoc.plans(Panel.billing_url()) do
      {:ok, list} ->
        marked = Enum.map(list, &Map.put(&1, :current, current != nil and &1.name == current))

        plan_lines =
          case marked do
            [] -> ["Сейчас тарифов для покупки нет."]
            _ -> ["Тарифы CleoHub:" | Enum.map(marked, &plan_entry/1)]
          end

        current_line =
          cond do
            current == nil -> nil
            Enum.any?(marked, & &1.current) -> nil
            true -> "Ваш тариф: «#{current}»."
          end

        text =
          (plan_lines ++ [current_line, "Сменить тариф — «Кабинет» → Тариф."])
          |> Enum.reject(&is_nil/1)
          |> Enum.join("\n")

        structured = %{
          current: current,
          plans:
            Enum.map(marked, fn p ->
              %{
                name: p.name,
                description: p.description,
                price_rub: rub(p.price_nanorub),
                period_days: p.period_days,
                current: p.current
              }
            end)
        }

        {:ok, text, structured}

      {:error, reason} ->
        Logger.warning("[cleohub] #{inst.name} plans: #{reason}")
        {:error, "Не удалось получить список тарифов. Попробуйте чуть позже или загляните в «Кабинет»."}
    end
  end

  defp plan_entry(p) do
    period = if p.period_days, do: " / #{p.period_days} дн.", else: ""
    desc = if p.description != "", do: " — " <> p.description, else: ""
    mark = if p.current, do: " (ваш тариф)", else: ""
    "- «#{p.name}»: #{rub(p.price_nanorub)} ₽#{period}#{mark}#{desc}"
  end

  # Whole rubles as an integer, otherwise two decimals with a comma.
  defp rub(nano) do
    kopecks = div(nano + 5_000_000, 10_000_000)

    case rem(kopecks, 100) do
      0 -> Integer.to_string(div(kopecks, 100))
      k -> "#{div(kopecks, 100)},#{k |> Integer.to_string() |> String.pad_leading(2, "0")}"
    end
  end

  # --- cleohub_help ----------------------------------------------------------

  @doc """
  The help text for `inst`: `priv/cleohub/faq.<lang>.md` (Russian unless the bot
  speaks English), keeping the section between `<!-- pictures -->` markers when
  pictures are on and the one between `<!-- no-pictures -->` markers otherwise;
  `group-pictures` / `no-group-pictures` the same for «Картинки в группах»
  (`Voice.group_images?/1`), and `group-reading` / `no-group-reading` for group
  reading (`Druzhok.GroupReading.on?/1`), done first: the off variant holds the
  group-pictures ones.
  """
  def help_text(inst) do
    lang = if inst.language == "en", do: "en", else: "ru"
    path = Path.join([:code.priv_dir(:druzhok), "cleohub", "faq.#{lang}.md"])

    [
      {"group-reading", Druzhok.GroupReading.on?(inst)},
      {"pictures", inst.image_gen_enabled == true},
      {"group-pictures", Druzhok.Runtime.Hermes.Voice.group_images?(inst)}
    ]
    |> Enum.reduce(File.read!(path), fn {name, on?}, text ->
      {keep, drop} = if on?, do: {name, "no-" <> name}, else: {"no-" <> name, name}

      text
      |> String.replace(~r/<!-- #{drop} -->.*?<!-- \/#{drop} -->\n?/s, "")
      |> String.replace(~r/<!-- \/?#{keep} -->\n?/, "")
    end)
    |> String.trim()
  end

  defp help(inst), do: {:ok, help_text(inst), %{}}

  # --- cleohub_notices -------------------------------------------------------

  defp notices do
    case Settings.get("cleohub_notice") do
      nil -> {:ok, "Сейчас уведомлений нет: всё работает как обычно.", %{notice: nil}}
      notice -> {:ok, String.trim(notice), %{notice: String.trim(notice)}}
    end
  end

  # --- cleohub_invite --------------------------------------------------------

  defp invite(inst) do
    case Panel.invites(inst, receive_timeout: @ruoc_timeout_ms) do
      {:ok, %{links: [first | _]}} ->
        reward = reward_line(first)

        text =
          ["Ссылка для друга: #{first.link}", "Поделиться: #{first.share_url}", reward]
          |> Enum.reject(&is_nil/1)
          |> Enum.join("\n")

        {:ok, text, %{link: first.link, share_url: first.share_url}}

      {:ok, %{links: []}} ->
        {:ok, "Свободных приглашений сейчас нет.", %{link: nil}}

      _ ->
        {:error, "Не удалось получить приглашение. Попробуйте чуть позже или загляните в «Кабинет»."}
    end
  end

  # The cabinet's own wording (Пригласить), zero amounts left out.
  defp reward_line(%{friend_rub: friend, you_rub: you}) do
    parts =
      [
        friend != "0.00" && "другу — #{String.replace(friend, ".", ",")} ₽ на счёт",
        you != "0.00" && "вам — #{String.replace(you, ".", ",")} ₽"
      ]
      |> Enum.filter(& &1)

    case parts do
      [] -> nil
      _ -> parts |> Enum.join(", ") |> capitalize()
    end
  end

  defp capitalize(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  # --- cleohub_set_avatar ----------------------------------------------------

  defp set_avatar(inst, description) do
    with {:ok, description} <- description(description),
         :ok <- can_send?(inst),
         :ok <- AvatarLimit.take(inst.id) do
      Task.start(fn -> redraw_and_tell(inst, description) end)
      {:ok, "Рисую новую аватарку, пришлю владельцу через минуту.", %{started: true}}
    else
      {:error, text} -> {:error, text}
      :limit -> {:error, "Лимит: #{AvatarLimit.per_day()} смены аватарки в день. Попробуйте завтра."}
    end
  end

  defp description(d) when is_binary(d) do
    d = d |> String.replace(~r/\s+/u, " ") |> String.replace("\"", "'") |> String.trim()

    cond do
      d == "" -> {:error, "Опишите, как должна выглядеть аватарка."}
      String.length(d) > @max_description -> {:error, "Описание длиннее #{@max_description} символов, сократите."}
      true -> {:ok, d}
    end
  end

  defp description(_), do: {:error, "Опишите, как должна выглядеть аватарка."}

  defp can_send?(%Instance{telegram_token: t, ruoc_api_key: k, owner_telegram_id: o})
       when is_binary(t) and is_binary(k) and is_integer(o),
       do: :ok

  defp can_send?(_), do: {:error, "У этого бота нет владельца, аватарку сменить нельзя."}

  @doc false
  # The owner hears the outcome from druzhok, with the bot's token: they see every change.
  def redraw_and_tell(inst, description) do
    lang = inst.language

    result =
      case Avatar.redraw(inst, description) do
        {:ok, jpeg} ->
          API.send_photo(inst.telegram_token, inst.owner_telegram_id, {:upload, jpeg}, %{caption: done(lang)})

        {:error, reason} ->
          API.send_message(inst.telegram_token, inst.owner_telegram_id, failed(lang) <> Avatar.reason(reason, lang))
      end

    with {:error, why} <- result do
      Logger.warning("[cleohub] #{inst.name}: avatar outcome not delivered: #{inspect(why) |> String.slice(0, 200)}")
    end

    :ok
  end

  defp done("en"), do: "Done — a new avatar"
  defp done(_), do: "Готово — новая аватарка"

  defp failed("en"), do: "Could not change the avatar: "
  defp failed(_), do: "Не получилось сменить аватарку: "

  # --- shared ----------------------------------------------------------------

  # Times the model copies as they are, never ISO: given 2026-11-22T14:56:00Z it
  # once told an owner «22 февраля». The bot's own zone, Moscow when it has none;
  # the year only when it is not the current one there.
  @months ~w(января февраля марта апреля мая июня июля августа сентября октября ноября декабря)
  @default_tz "Europe/Moscow"

  @doc false
  def local(at, tz, now \\ DateTime.utc_now())
  def local(nil, _tz, _now), do: nil

  def local(%DateTime{} = at, tz, now) do
    zone = if is_binary(tz) and tz != "", do: tz, else: @default_tz

    {shown, zone} =
      case DateTime.shift_zone(at, zone) do
        {:ok, dt} -> {dt, zone}
        _ -> {DateTime.shift_zone!(at, @default_tz), @default_tz}
      end

    year = if shown.year != DateTime.shift_zone!(now, zone).year, do: " #{shown.year}", else: ""
    month = Enum.at(@months, shown.month - 1)

    "#{shown.day} #{month}#{year}, #{Calendar.strftime(shown, "%H:%M")} (#{zone_label(shown, zone)})"
  end

  defp zone_label(_dt, "Europe/Moscow"), do: "МСК"

  defp zone_label(dt, _zone) do
    case dt.utc_offset + dt.std_offset do
      0 ->
        "UTC"

      off ->
        sign = if off < 0, do: "−", else: "+"
        h = div(abs(off), 3600)
        m = div(rem(abs(off), 3600), 60)
        "UTC#{sign}#{h}" <> if(m == 0, do: "", else: ":" <> String.pad_leading("#{m}", 2, "0"))
    end
  end
end
