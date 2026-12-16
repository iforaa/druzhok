defmodule Druzhok.Music do
  @moduledoc """
  Songs for a bot's owner through ruoc-gateway (spec `docs/superpowers/specs/2026-11-30-voice-music-design.md`, «Music»).

  The bot asks (`cleohub_make_music`): the request is normalized against
  ruoc's music models, priced (`/v1/audio/quote`), stored as an
  `awaiting_owner` row (`Druzhok.Music.Job`, the bot's one-at-a-time lock).
  The tool sends nothing: the owner's private message with a «Оплатить» button
  that opens the bot panel goes after the bot's reply, so it sits below it
  (`turn_complete/2`, from the bot's `POST /hooks/turn-complete`), or from the
  poller's fallback 20 s after the request (`send_due/0`), whichever claims the
  row first (`send_pay_message/1`). Only the owner's tap in the panel (`pay/2`,
  behind the panel's Telegram init-data check) starts it: the bot holds its
  webhook secret, so it could forge a callback, never the owner's signed init data.

  `pay/2` flips the row to `submitting` in one conditional update (a token
  pays once; a refusal for money gives the row back to the owner) and
  submits in the background with `max_kopecks` = the quoted price. `Druzhok.Music.Poller` follows the job to the end and delivers the
  file to the owner with the bot's token. Nothing is ever submitted twice: a
  submit whose outcome is unknown fails the row as «возможно списано».

  Druzhok holds no price: the quote is the gateway's, every price text is
  computed from its catalogue.

  The bot hears what became of the song (`Druzhok.Music.Notes`): paid when the
  gateway takes the job, refused for money, delivered, failed (with what was
  charged), or its pay message never reached the owner.

  Only models whose catalogue entry has `reference: true` (Mureka) are offered
  and accepted. A song «по записи» (`reference` 1–3) takes one of the owner's
  last recordings (`Druzhok.Music.Recordings`, webhook bots only): the row
  keeps its Telegram file id, the «Оплатить» message replies to it, and every
  submit prepares it again (`Druzhok.Music.Reference`: download, sandboxed
  conversion, the gateway's free upload) before the paid JSON submit with
  `reference_id`. The price is the same with or without one.
  """

  require Logger

  import Ecto.Query

  alias Druzhok.{Instance, Panel, Repo, Ruoc, Settings}
  alias Druzhok.Music.{Job, Notes, Recordings, Reference}
  alias Druzhok.Ruoc.Audio
  alias Druzhok.Telegram.API

  # Mureka takes 1024.
  @max_description 1000
  @caption_chars 60
  @awaiting_ttl_s 30 * 60
  # The pay message's fallback when no turn-complete came: this long after the request.
  @pay_fallback_s 20
  # Well past a submit's worst case: a reference's getFile (35 s), download
  # (30 s), slot wait (60 s), conversion (90 s, +30 s stop) and upload (45 s),
  # about 5 min, then 150 s for the submit, plus the pool wait. A row never
  # sent (`sent_at` nil) is failed as not started instead (a restart mid-way).
  @submit_stale_s 8 * 60
  @pending_cap_s 100 * 60
  @per_day 50
  # wav and flac run about 10 MB a minute: past 4 min Telegram's 50 MB is near.
  @lossless_cap_s 240
  @telegram_max_bytes 50 * 1024 * 1024

  @unknown "неизвестно, возможно списано"
  @no_recording "Пришлите голосовое или аудиофайл с мелодией и попросите снова."

  def per_day, do: @per_day

  # --- the bot's tools ---------------------------------------------------------

  @doc "`cleohub_music_models`: the music models, the default first and marked best."
  def models_tool(%Instance{} = inst) do
    case Ruoc.audio_models() do
      {:ok, models} ->
        case ordered(offered(models)) do
          [] ->
            {:ok, "Сейчас нет моделей для музыки.", %{models: []}}

          list ->
            best = default_model_id(list)
            lines = ["Модели для музыки (цену подтверждает владелец):" | Enum.map(list, &model_line(&1, best))]

            structured =
              for m <- list do
                %{
                  id: m["id"],
                  name: m["name"],
                  description: m["description"],
                  weaker: m["weaker"],
                  best: m["id"] == best,
                  seconds: seconds(m),
                  lyrics: lyrics?(m),
                  price: price_text(m)
                }
              end

            {:ok, Enum.join(lines, "\n"), %{models: structured}}
        end

      {:error, reason} ->
        Logger.warning("[music] #{inst.name} models: #{reason}")
        {:error, "Не удалось получить список моделей музыки. Попробуйте чуть позже."}
    end
  end

  defp model_line(m, best) do
    mark = if m["id"] == best, do: " (лучшая, по умолчанию)", else: ""
    desc = if present?(m["description"]), do: " — " <> m["description"], else: ""
    weaker = if present?(m["weaker"]), do: " Слабее: " <> m["weaker"] <> ".", else: ""
    length = case seconds(m) do
      nil -> "целый трек"
      %{min: lo, max: hi} -> "от #{lo} до #{hi} с"
    end

    words = if lyrics?(m), do: "поёт слова", else: "без слов"
    "- #{m["id"]} «#{m["name"] || m["id"]}»#{mark}: #{length}, #{words}, #{price_text(m)}#{desc}#{weaker}"
  end

  @doc """
  `cleohub_make_music`: prices the song and stores it awaiting the owner.
  Answers at once and sends nothing: the «Оплатить» message goes after the
  bot's reply (`turn_complete/2`) or from the 20 s fallback (`send_due/0`).
  """
  def request_tool(%Instance{} = inst, args) do
    with :ok <- can_send?(inst),
         {:ok, old} <- unfinished(inst, args["_origin"]),
         :ok <- under_daily_cap(inst),
         {:ok, recording} <- recording(inst, args["reference"]),
         {:ok, description} <- if(recording, do: {:ok, nil}, else: description(args["description"])),
         {:ok, entry} <- pick_model(args["model"]),
         {:ok, request} <- normalize(entry, description, args),
         :ok <- lyrics_for(recording, request),
         {:ok, flags} <- compare(inst, {request, recording, args["repeat"] == true}),
         {:ok, kopecks} <- price(inst, request),
         {:ok, job} <- insert(inst, entry, request, kopecks, recording, flags, old) do
      by = if recording, do: " по записи владельца", else: ""

      notes = [
        if(recording && args["description"] != nil, do: "Описание не используется: с записью звучание задаёт сама запись. Если нужно другое звучание — закажи без записи и опиши его."),
        flags.note,
        if(old, do: "Прошлый неоплаченный заказ заменён этим.")
      ]

      reply = "Заказ принят: «#{song_title(job)}»#{by}, #{entry["name"] || entry["id"]}, #{Audio.rub(kopecks)}. " <>
        "Кнопка «Оплатить» придёт владельцу сразу после твоего ответа. Ответь коротко."

      {:ok, Enum.join(Enum.reject([reply | notes], &is_nil/1), " "),
       %{pay_message_after_reply: true, price_kopecks: kopecks, model: entry["id"], reference: recording != nil}}
    end
  end

  # The owner's recording a song «по записи» is made from: `{:ok, nil}` without one.
  defp recording(_inst, nil), do: {:ok, nil}

  defp recording(inst, n) when is_float(n) and n == trunc(n), do: recording(inst, trunc(n))

  defp recording(inst, n) when n in 1..3 do
    if Druzhok.Telegram.Webhook.webhook?(inst) do
      recordings = Enum.filter(Recordings.list(inst.id), &(&1.owner == inst.owner_telegram_id))
      case Enum.at(recordings, n - 1) do
        nil ->
          case length(recordings) do
            0 -> {:error, @no_recording}
            have -> {:error, "Записей владельца сейчас #{have}: укажите reference от 1 до #{have}. " <> @no_recording}
          end

        rec ->
          if is_integer(rec.size) and rec.size > Reference.max_bytes(),
            do: {:error, "Эта запись больше 20 МБ: Telegram не отдаёт боту такие файлы. Пришлите запись покороче."},
            else: {:ok, rec}
      end
    else
      {:error, "Песня по записи у этого бота недоступна."}
    end
  end

  defp recording(_inst, _n), do: {:error, "reference — номер записи: 1, 2 или 3."}

  defp lyrics_for(nil, _request), do: :ok
  defp lyrics_for(_rec, %{"lyrics" => l}) when is_binary(l) and l != "", do: :ok
  defp lyrics_for(_rec, _request), do: {:error, "Для песни по записи нужен текст песни (lyrics)."}

  defp can_send?(%Instance{cabinet_off: true}), do: {:error, "Панель бота недоступна."}

  defp can_send?(%Instance{telegram_token: t, ruoc_api_key: k, owner_telegram_id: o} = inst)
       when is_binary(t) and is_binary(k) and is_integer(o) do
    if Panel.url(inst), do: :ok, else: {:error, "Панель бота недоступна, песню сейчас не заказать."}
  end

  defp can_send?(_), do: {:error, "У этого бота нет владельца, песню заказать нельзя."}

  defp description(d) when is_binary(d) do
    d = d |> String.replace(~r/[\p{Cc}]+/u, " ") |> String.trim()

    cond do
      d == "" -> {:error, "Опишите, какую песню сочинить."}
      String.length(d) > @max_description -> {:error, "Описание длиннее #{@max_description} символов, сократите."}
      true -> {:ok, d}
    end
  end

  defp description(_), do: {:error, "Опишите, какую песню сочинить."}

  @busy "Предыдущая песня ещё ждёт подтверждения владельца или делается. Новую можно заказать после неё."

  defp unfinished(inst, origin) do
    expire_stale(inst.id)

    case Repo.one(from(j in Job, where: j.instance_id == ^inst.id and j.status in ^Job.unfinished())) do
      nil -> {:ok, nil}
      %Job{status: "awaiting_owner", id: id} ->
        if owner_origin?(origin, inst.owner_telegram_id), do: {:ok, id}, else: {:error, @busy}
      _ -> {:error, "Предыдущая песня ещё делается. Новую можно заказать после неё."}
    end
  end

  defp owner_origin?(%{"platform" => "telegram", "chat_type" => "dm", "chat_id" => chat}, owner),
    do: chat == Integer.to_string(owner)

  defp owner_origin?(_, _), do: false

  defp latest_run(instance_id) do
    cutoff = DateTime.add(now(), -86_400, :second)
    from(j in Job,
      where: j.instance_id == ^instance_id and j.inserted_at >= ^cutoff and
        (not is_nil(j.gateway_job_id) or (j.status == "failed" and j.error == ^@unknown)),
      order_by: [desc: j.inserted_at, desc: j.id], limit: 1)
  end

  defp compare(inst, {request, recording, repeat}) do
    last = Repo.one(latest_run(inst.id))
    previous = if last, do: last.request, else: %{}
    unique = recording && recording.file_unique_id
    same_recording = last != nil and present?(unique) and unique == last.reference_unique_id
    lyrics = lyrics_key(request["lyrics"])
    same_lyrics = last != nil and lyrics == lyrics_key(previous["lyrics"])
    text = request["text"]
    old_text = if last && !last.reference_file_id, do: previous["text"]
    same_text = present?(text) and text == old_text
    refuse = not repeat and same_lyrics and (same_recording or same_text) and request["model"] == previous["model"]

    Logger.info("[music] #{inst.name} compare: same_recording=#{same_recording} same_lyrics=#{same_lyrics} " <>
      "same_text=#{same_text} repeat=#{repeat} result=#{if refuse, do: "refused", else: "accepted"}")

    if refuse do
      {:error, "Это тот же заказ, что и прошлая песня: модель получит то же самое и звучание повторится. Если владелец хочет другое — убери reference и опиши звучание заново (и новый текст). Если он просит ещё вариант того же — repeat: true."}
    else
      note = cond do
        same_recording and not same_lyrics -> "Запись та же, что в прошлой песне: звучание будет похожим."
        extended?(text, old_text) -> "Описание — это прошлое плюс дописки. Лучше коротко заново, что нужно."
        true -> nil
      end
      {:ok, %{last_id: last && last.id, same_recording: same_recording, same_lyrics: same_lyrics and present?(lyrics), note: note}}
    end
  end

  defp extended?(text, old) when is_binary(text) and is_binary(old) do
    size = String.length(old)
    String.length(text) > size and String.starts_with?(text, String.slice(old, 0, div(size * 4 + 4, 5)))
  end

  defp extended?(_, _), do: false

  @doc false
  # fal_audio.go tagsOnOwnLines splits every leading tag, leaving inline tags alone.
  def lyrics_key(nil), do: nil
  def lyrics_key(lyrics) do
    lyrics
    |> String.trim()
    |> String.split("\n")
    |> Enum.flat_map(&split_tags/1)
    |> Enum.map_join("\n", fn line -> line |> String.replace(~r/\s+/u, " ") |> String.trim() end)
  end

  defp split_tags(line) do
    case Regex.run(~r/^[ \t]*(\[[^\]]*\])(.*)$/u, line) do
      [_, tag, rest] -> if String.trim(rest) == "", do: [tag], else: [tag | split_tags(String.trim(rest))]
      nil -> [line]
    end
  end

  defp under_daily_cap(inst) do
    if submitted_today(inst.id) >= @per_day,
      do: {:error, "Лимит: #{@per_day} песен в день. Попробуйте завтра."},
      else: :ok
  end

  defp submitted_today(instance_id) do
    midnight = DateTime.new!(Date.utc_today(), ~T[00:00:00], "Etc/UTC")

    Repo.one(
      from(j in Job,
        where: j.instance_id == ^instance_id and not is_nil(j.submitted_at) and j.submitted_at >= ^midnight,
        select: count(j.id)
      )
    )
  end

  defp pick_model(asked) do
    case Ruoc.audio_models() do
      {:ok, models} ->
        list = offered(models)

        cond do
          list == [] ->
            {:error, "Сейчас нет моделей для музыки."}

          present?(asked) ->
            case Enum.find(list, &(&1["id"] == asked)) do
              nil -> {:error, "Нет модели «#{asked}». Список — в cleohub_music_models."}
              entry -> {:ok, entry}
            end

          true ->
            id = default_model_id(list)
            {:ok, Enum.find(list, &(&1["id"] == id))}
        end

      {:error, _} ->
        {:error, "Не удалось получить список моделей музыки. Попробуйте чуть позже."}
    end
  end

  @doc false
  # Recording: model and lyrics only. Add reference for the quote, reference_id
  # for the submit. By description: text, lyrics only on a model that
  # sings, duration only on a timed model (its default when none is asked,
  # wav/flac at most 4 min so the file fits Telegram).
  def normalize(entry, description, args) do
    request = %{"model" => entry["id"]}
    request = if args["reference"], do: request, else: Map.put(request, "text", description)

    with {:ok, request} <- put_lyrics(request, entry, args["lyrics"]) do
      if args["reference"], do: {:ok, request}, else: put_duration(request, entry, args["duration"])
    end
  end

  defp put_lyrics(request, _entry, l) when l in [nil, ""], do: {:ok, request}

  defp put_lyrics(request, entry, l) when is_binary(l) do
    l = String.trim(l)
    limit = entry["max_lyrics_chars"]

    cond do
      l == "" -> {:ok, request}
      not (is_integer(limit) and limit > 0) -> {:error, "Эта модель делает музыку без слов: уберите текст или выберите другую модель."}
      Druzhok.Speech.chars(l) > limit -> {:error, "Текст песни длиннее #{limit} символов, сократите."}
      true -> {:ok, Map.put(request, "lyrics", l)}
    end
  end

  defp put_lyrics(_request, _entry, _l), do: {:error, "Текст песни должен быть строкой."}

  defp put_duration(request, entry, asked) do
    case seconds(entry) do
      nil ->
        {:ok, request}

      %{min: lo, max: hi} ->
        hi = if entry["format"] in ["wav", "flac"], do: min(hi, @lossless_cap_s), else: hi

        d =
          case asked do
            n when is_integer(n) -> n
            n when is_float(n) and n == trunc(n) -> trunc(n)
            nil -> entry["default_seconds"] || lo
            _ -> :bad
          end

        cond do
          d == :bad -> {:error, "Длительность — целое число секунд."}
          not is_integer(d) -> {:error, "Длительность — целое число секунд."}
          asked == nil -> {:ok, Map.put(request, "duration", d |> max(lo) |> min(hi))}
          d < lo or d > hi -> {:error, "Эта модель делает музыку от #{lo} до #{hi} секунд."}
          true -> {:ok, Map.put(request, "duration", d)}
        end
    end
  end

  defp price(inst, request) do
    # hermes gives an MCP call 30 s; the catalogue is cached, so this is most of it.
    request = if Map.has_key?(request, "text"), do: request, else: Map.put(request, "reference", true)
    case Audio.quote_price(inst.ruoc_api_key, request, receive_timeout: 15_000) do
      {:ok, kopecks} ->
        {:ok, kopecks}

      {:status, status, _headers, body} ->
        {_type, message} = Audio.error_of(body)
        Logger.warning("[music] #{inst.name} quote: HTTP #{status}")
        {:error, "Не получилось посчитать цену" <> if(message, do: ": #{message}", else: ".")}

      {:error, reason} ->
        Logger.warning("[music] #{inst.name} quote unreachable: #{inspect(reason)}")
        {:error, "Сервис музыки не ответил. Попробуйте чуть позже."}
    end
  end

  defp insert(inst, entry, request, kopecks, recording, flags, old) do
    job = %Job{
      same_recording: flags.same_recording,
      same_lyrics: flags.same_lyrics,
      reference_unique_id: recording && recording.file_unique_id,
      reference_file_id: recording && recording.file_id,
      reference_message_id: recording && recording.message_id,
      instance_id: inst.id,
      status: "awaiting_owner",
      token: :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false),
      request: request,
      quoted_kopecks: kopecks,
      model: entry["id"],
      format: entry["format"],
      caption: caption(request["text"] || lyric_caption(request["lyrics"]))
    }

    result = Repo.transaction(fn ->
      case Repo.get(Instance, inst.id) do
        %Instance{cabinet_off: true} -> Repo.rollback("Панель бота недоступна.")
        %Instance{delete_requested: false, owner_telegram_id: owner} when owner == inst.owner_telegram_id -> :ok
        _ -> Repo.rollback("У этого бота нет владельца, песню заказать нельзя.")
      end

      previous = if old, do: supersede(inst.id, old)
      # A first order can be placed, paid and finished while our quote is out.
      latest_id = latest_run(inst.id) |> select([j], j.id) |> Repo.one()
      if latest_id != flags.last_id, do: Repo.rollback(:changed)
      with {:error, why} <- under_daily_cap(inst), do: Repo.rollback(why)
      job = Repo.insert!(job, log: false)
      if previous, do: Repo.update!(Ecto.Changeset.change(previous, superseded_by_id: job.id))
      {job, previous}
    end, mode: :immediate)

    case result do
      {:ok, {job, previous}} ->
        if previous, do: edit_replaced(inst, previous)
        {:ok, job}

      {:error, :changed} ->
        case old && Repo.get(Job, old) do
          %Job{status: s} when s in ["submitting", "pending"] ->
            {:error, "Владелец уже оплачивает прошлую песню, новую можно заказать после неё."}
          _ -> {:error, "Прошлый заказ только что изменился. Закажи снова."}
        end

      error -> error
    end
  rescue
    _e in Ecto.ConstraintError -> {:error, @busy}
  end

  defp supersede(instance_id, id) do
    query = from j in Job,
      where: j.id == ^id and j.instance_id == ^instance_id and j.status == "awaiting_owner",
      update: [set: [note_acked_seq: j.note_seq]]

    case Repo.update_all(query, set: [status: "superseded", superseded_by_id: nil, finished_at: now(), updated_at: now()]) do
      {1, _} -> Repo.get!(Job, id)
      _ -> Repo.rollback(:changed)
    end
  end

  @doc false
  # Pre-migration recording orders have a description-derived caption.
  def song_title(%Job{reference_file_id: nil} = job), do: job.caption
  def song_title(%Job{} = job), do: caption(lyric_caption(job.request["lyrics"] || ""))

  defp lyric_caption(lyrics) do
    lyrics |> lyrics_key() |> String.split("\n")
    |> Enum.find("по вашей записи", &(&1 != "" and not Regex.match?(~r/^\[[^\]]*\]$/, &1)))
  end

  defp caption(description) do
    if String.length(description) > @caption_chars,
      do: String.slice(description, 0, @caption_chars - 1) <> "…",
      else: description
  end

  # --- the pay message ---------------------------------------------------------

  @doc """
  The bot's turn in chat `chat_id` (a string on the wire) has completed: when
  that is its owner's private chat, every song of this bot still waiting for
  its pay message gets it now, below the bot's reply. Any other chat does nothing.
  """
  def turn_complete(%Instance{owner_telegram_id: owner} = inst, chat_id) when is_integer(owner) do
    if owner_chat?(chat_id, owner) do
      from(j in Job, where: j.instance_id == ^inst.id and j.status == "awaiting_owner" and is_nil(j.pay_sent_at), order_by: j.id)
      |> Repo.all()
      |> Enum.each(&send_pay_message/1)
    end

    :ok
  end

  def turn_complete(_inst, _chat_id), do: :ok

  defp owner_chat?(chat_id, owner) when is_binary(chat_id) do
    case Integer.parse(String.trim(chat_id)) do
      {^owner, ""} -> true
      _ -> false
    end
  end

  defp owner_chat?(_chat_id, _owner), do: false

  @doc """
  The fallback: every song whose pay message no turn-complete sent within
  20 s of the request (an old hermes, a turn still running) gets it now.
  """
  def send_due do
    cutoff = DateTime.add(now(), -@pay_fallback_s, :second)
    # Never a button for a request already past its 30 min (after downtime,
    # before the sweep expired it), nor for a bot being deleted.
    fresh = DateTime.add(now(), -@awaiting_ttl_s, :second)

    from(j in Job,
      join: i in Instance,
      on: i.id == j.instance_id,
      where:
        j.status == "awaiting_owner" and is_nil(j.pay_sent_at) and j.inserted_at <= ^cutoff and
          j.inserted_at > ^fresh and i.delete_requested != true,
      order_by: j.id
    )
    |> Repo.all()
    |> Enum.each(&send_pay_message/1)
  end

  @doc """
  Claims the row's pay message (one conditional update, so the turn-complete
  and the fallback never both send) and sends it. `:sent`, `:taken` (already
  claimed, or no longer awaiting the owner) or `:failed` (the row is
  cancelled and the bot hears `not_sent` only if still awaiting payment). A crash between the claim and the
  send leaves the row unsent; it expires at 30 min.
  """
  def send_pay_message(%Job{id: id}) do
    fresh = DateTime.add(now(), -@awaiting_ttl_s, :second)

    {n, _} =
      Repo.update_all(
        from(j in Job,
          where: j.id == ^id and is_nil(j.pay_sent_at) and j.status == "awaiting_owner" and j.inserted_at > ^fresh
        ),
        set: [pay_sent_at: now()]
      )

    if n == 1, do: send_claimed(id), else: :taken
  end

  defp send_claimed(id) do
    job = Repo.get!(Job, id)

    case Repo.get(Instance, job.instance_id) do
      %Instance{} = inst ->
        case ask_owner(inst, job) do
          :ok -> :sent
          {:error, _} -> :failed
        end

      nil ->
        not_sent(job)
    end
  rescue
    e ->
      Logger.error("[music] job #{id}: pay message crashed: #{Exception.message(e)}")
      not_sent(%Job{id: id, instance_id: Repo.one(from(j in Job, where: j.id == ^id, select: j.instance_id))})
  end

  # The pay message never reached the owner: the row is cancelled (the bot's
  # lock released) and the bot hears `not_sent`.
  defp not_sent(%Job{id: id} = job) do
    {n, _} =
      Repo.update_all(from(j in Job, where: j.id == ^id and j.status == "awaiting_owner"),
        set: [status: "cancelled", error: "владелец не получил сообщение", finished_at: now(), updated_at: now()]
      )

    if n == 1, do: Notes.write(job, "not_sent")
    :failed
  rescue
    e ->
      Logger.error("[music] job #{id}: could not cancel an unsent request: #{Exception.message(e)}")
      :failed
  end

  defp ask_owner(inst, job) do
    entry =
      case Ruoc.audio_models() do
        {:ok, models} -> Enum.find(models, &(&1["id"] == job.model)) || %{}
        {:error, _} -> %{}
      end

    url = Panel.url(inst, [{"music", job.token}])
    mode = if job.reference_file_id, do: "Песня по вашей записи (звучание задаёт запись)", else: "Песня по описанию"
    text = [
      "#{mode}: #{song_title(job)}, #{entry["name"] || job.model}, #{Audio.rub(job.quoted_kopecks)}",
      if(job.same_recording, do: "Та же запись, что в прошлой песне."),
      if(job.same_lyrics, do: "Тот же текст, что в прошлой песне.")
    ] |> Enum.reject(&is_nil/1) |> Enum.join("\n")
    markup = %{inline_keyboard: [[%{text: "Оплатить", web_app: %{url: url}}]]}

    # A reply to the recording, so the owner sees which one; sent anyway if it was deleted.
    reply =
      if job.reference_message_id,
        do: %{reply_parameters: %{message_id: job.reference_message_id, allow_sending_without_reply: true}},
        else: %{}

    result =
      if is_binary(url) and is_binary(inst.telegram_token) and is_integer(inst.owner_telegram_id),
        do: API.send_message(inst.telegram_token, inst.owner_telegram_id, text, Map.put(reply, :reply_markup, markup)),
        else: {:error, :no_owner_or_panel}

    case result do
      {:ok, %{"message_id" => id}} ->
        remember_message(inst, job, id)
        :ok

      {:ok, _} -> :ok

      {:error, why} ->
        Logger.warning("[music] #{inst.name} job #{job.id}: owner not asked: #{inspect(why) |> String.slice(0, 200)}")
        not_sent(job)
        {:error, :not_sent}
    end
  end

  # Telegram already accepted the message. Losing its id must never cancel the order.
  defp remember_message(inst, job, id) do
    ids = [pay_chat_id: inst.owner_telegram_id, pay_message_id: id]
    {n, _} = Repo.update_all(from(j in Job, where: j.id == ^job.id and j.status == "awaiting_owner"), set: ids)

    if n == 0 and match?(%Job{status: "superseded"}, Repo.get(Job, job.id)),
      do: edit_replaced(inst, struct(job, ids))
  catch
    _, _ -> Logger.warning("[music] job #{job.id}: could not save pay message id")
  end

  defp edit_replaced(_, %Job{pay_message_id: nil}), do: :ok

  defp edit_replaced(inst, job) do
    case in_background(fn -> edit_message(inst, job) end) do
      {:error, _} -> edit_failed(job)
      _ -> :ok
    end
  catch
    _, _ -> edit_failed(job)
  end

  defp edit_message(inst, job) do
    case API.edit_message_text(inst.telegram_token, job.pay_chat_id, job.pay_message_id,
           "Заказ заменён новым, денег не списано.", %{reply_markup: %{inline_keyboard: []}}) do
      {:ok, _} -> :ok
      _ -> edit_failed(job)
    end
  catch
    _, _ -> edit_failed(job)
  end

  defp edit_failed(job), do: Logger.warning("[music] job #{job.id}: pay message edit failed")

  # --- the owner's panel -----------------------------------------------------

  @doc "What the panel's «Песня» screen shows for `token` of bot `inst`, or `:not_found`."
  def view(%Instance{} = inst, token) do
    expire_stale(inst.id)

    case fetch(inst, token) do
      nil -> :not_found
      job -> {:ok, describe(job)}
    end
  end

  @doc """
  The owner's «Оплатить»: `{:ok, view}` once the row is `submitting` (the submit
  runs in the background), or `{:error, status, type, message}`.
  """
  def pay(%Instance{} = inst, token) do
    expire_stale(inst.id)

    case fetch(inst, token) do
      nil ->
        {:error, 404, "not_found", "no such song"}

      job ->
        cutoff = DateTime.add(now(), -@awaiting_ttl_s, :second)

        result =
          Repo.transaction(fn ->
            {n, _} =
              Repo.update_all(
                from(j in Job,
                  where:
                    j.id == ^job.id and j.instance_id == ^inst.id and j.status == "awaiting_owner" and
                      j.inserted_at > ^cutoff
                ),
                set: [status: "submitting", submitted_at: now(), sent_at: nil, error: nil, updated_at: now()]
              )

            if n != 1, do: Repo.rollback(:not_awaiting)
            if submitted_today(inst.id) > @per_day, do: Repo.rollback(:daily_cap)
          end, mode: :immediate)

        case result do
          {:ok, _} ->
            start_submit(job.id)
            {:ok, describe(Repo.get!(Job, job.id))}

          {:error, :daily_cap} ->
            {:error, 429, "music_daily_cap", "Лимит: #{@per_day} песен в день. Попробуйте завтра."}

          {:error, :not_awaiting} ->
            conflict(job)
        end
    end
  end

  @doc "The owner's «Отмена»: `{:ok, view}` or `{:error, status, type, message}`."
  def cancel(%Instance{} = inst, token) do
    case fetch(inst, token) do
      nil ->
        {:error, 404, "not_found", "no such song"}

      job ->
        {n, _} =
          Repo.update_all(
            from(j in Job, where: j.id == ^job.id and j.instance_id == ^inst.id and j.status == "awaiting_owner"),
            set: [status: "cancelled", finished_at: now(), updated_at: now()]
          )

        if n == 1,
          do: {:ok, describe(Repo.get!(Job, job.id))},
          else: conflict(job)
    end
  end

  defp conflict(job) do
    case Repo.get(Job, job.id) do
      %Job{status: "superseded"} -> {:error, 409, "music_superseded", "Этот заказ заменён новым."}
      _ -> {:error, 409, "music_not_awaiting", "уже неактуально"}
    end
  end

  defp fetch(inst, token) when is_binary(token) and byte_size(token) in 20..100 do
    Repo.one(from(j in Job, where: j.token == ^token and j.instance_id == ^inst.id))
  end

  defp fetch(_inst, _token), do: nil

  defp describe(%Job{} = job) do
    models = case Ruoc.audio_models() do
      {:ok, list} -> list
      {:error, _} -> []
    end

    entry = Enum.find(models, &(&1["id"] == job.model))

    %{
      id: job.id,
      state: job.status,
      mode: if(job.reference_file_id, do: "recording", else: "description"),
      same_recording: job.same_recording,
      same_lyrics: job.same_lyrics,
      description: if(!job.reference_file_id, do: job.request["text"]),
      lyrics: job.request["lyrics"],
      duration: job.request["duration"],
      model: job.model,
      model_name: (entry && entry["name"]) || job.model,
      reference: job.reference_file_id != nil,
      price_kopecks: job.quoted_kopecks,
      price: Audio.rub(job.quoted_kopecks),
      error: job.error,
      created_at: job.inserted_at,
      expires_at: if(job.status == "awaiting_owner", do: DateTime.add(job.inserted_at, @awaiting_ttl_s, :second))
    }
  end

  # --- the submit --------------------------------------------------------------

  defp start_submit(id), do: in_background(fn -> submit(id) end)

  @doc false
  # Work a request must not wait for (a submit, a pay message after a
  # turn-complete); in the caller with `music_submit: :sync` (tests).
  def in_background(fun) do
    case Application.get_env(:druzhok, :music_submit, :async) do
      :sync -> fun.()
      _ -> Task.Supervisor.start_child(Druzhok.Music.TaskSup, fun)
    end
  end

  @doc false
  # One submit, never repeated. What the gateway's answer means for money:
  # 200 the job runs; any status but a 502 `upstream_error` was answered
  # before the job was kept or after it was released (nothing charged); a
  # 502 `upstream_error`, an unreadable 200 or a transport error once the
  # request may have left: unknown.
  def submit(id) do
    with %Job{status: "submitting", gateway_job_id: nil} = job <- Repo.get(Job, id),
         %Instance{} = inst <- Repo.get(Instance, job.instance_id) do
      outcome =
        cond do
          not is_binary(inst.ruoc_api_key) ->
            {:error, :no_key_not_sent}

          is_binary(job.reference_file_id) ->
            # Prepared again at every submit (a second «Оплатить» after a 402 too):
            # the gateway keeps a reference 1 h, and nothing of it is stored here.
            case Reference.prepare(inst, job.reference_file_id) do
              {:ok, ref} -> send_paid(inst, job, job.request |> Map.take(["model", "lyrics"]) |> Map.put("reference_id", ref))
              {:error, why} -> {:not_prepared, why}
            end

          true ->
            send_paid(inst, job, job.request)
        end

      case outcome do
        {:ok, gateway_id, _headers} ->
          {n, _} =
            Repo.update_all(from(j in Job, where: j.id == ^id and j.status == "submitting"),
              set: [status: "pending", gateway_job_id: gateway_id, updated_at: now()]
            )

          # A row failed as «возможно списано» meanwhile (a submit slower than the
          # stale cutoff) is followed after all: the song is paid for.
          late = if n == 1, do: 0, else: revive(id, gateway_id)

          # Money moves only now that the gateway took the job (never at «Оплатить»).
          if n == 1 or late == 1, do: Notes.write(job, "paid", %{}, status: "pending")

          cond do
            n == 1 -> Logger.info("[music] #{inst.name} job #{id}: submitted as #{gateway_id}")
            late == 1 -> Logger.warning("[music] #{inst.name} job #{id}: late submit #{gateway_id}, followed after all")
            true -> Logger.error("[music] #{inst.name} job #{id}: gateway job #{gateway_id} started, row no longer submitting")
          end

        {:status, 409, _headers, _body} ->
          fail(job, inst, "цена изменилась, попросите бота ещё раз", :not_started)

        {:status, 502, _headers, body} = refused ->
          case Audio.error_of(body) do
            {"upstream_error", _} -> fail(job, inst, @unknown, :unknown)
            _ -> refused_before_start(job, inst, refused)
          end

        {:status, _status, _headers, _body} = refused ->
          refused_before_start(job, inst, refused)

        {:error, :no_key_not_sent} ->
          fail(job, inst, "бот не настроен", :not_started)

        {:not_prepared, why} ->
          fail(job, inst, "не удалось подготовить запись: " <> why, :not_started)

        # The stale sweep ended the row while the recording was prepared: nothing sent.
        :no_longer_submitting ->
          Logger.warning("[music] #{inst.name} job #{id}: row ended before the submit, not sent")

        {:error, reason} ->
          if Audio.sent?(reason) do
            Logger.error("[music] #{inst.name} job #{id}: submit outcome unknown: #{inspect(reason) |> String.slice(0, 200)}")
            fail(job, inst, @unknown, :unknown)
          else
            fail(job, inst, "сервис музыки не ответил", :not_started)
          end
      end
    else
      _ -> :ok
    end
  rescue
    e -> Logger.error("[music] job #{id}: submit crashed: #{Exception.message(e)}")
  end

  # The paid submit, once the row is marked sent (only while it is still
  # submitting and unsent: a row the stale sweep ended is never sent).
  defp send_paid(inst, job, request) do
    {n, _} =
      Repo.update_all(
        from(j in Job, where: j.id == ^job.id and j.status == "submitting" and is_nil(j.gateway_job_id) and is_nil(j.sent_at)),
        set: [sent_at: now(), updated_at: now()]
      )

    if n == 1,
      do: Audio.submit(inst.ruoc_api_key, request, job.quoted_kopecks),
      else: :no_longer_submitting
  end

  # The row was failed as «возможно списано» while its submit was still out.
  # Followed after all when no newer song holds the bot's lock; else the
  # gateway id is kept on the row (still failed) for support.
  defp revive(id, gateway_id) do
    q = from(j in Job, where: j.id == ^id and j.status == "failed" and is_nil(j.gateway_job_id) and j.error == ^@unknown)

    try do
      {n, _} = Repo.update_all(q, set: [status: "pending", gateway_job_id: gateway_id, error: nil, finished_at: nil, updated_at: now()])
      n
    rescue
      e in [Ecto.ConstraintError, Exqlite.Error] ->
        Logger.error("[music] job #{id}: late gateway job #{gateway_id} cannot be followed (#{Exception.message(e)}); kept for support")
        Repo.update_all(q, set: [gateway_job_id: gateway_id, updated_at: now()])
        0
    end
  end

  defp refused_before_start(job, inst, {:status, status, _headers, body}) do
    {type, _message} = Audio.error_of(body)
    Logger.warning("[music] #{inst.name} job #{job.id}: refused HTTP #{status} #{type}")

    if status == 402 or (status == 429 and type == "usage_limit_reached"),
      do: Druzhok.Cabinet.out_of_money(inst.id)

    why =
      cond do
        # Mureka refused the recording after the job was funded: released, nothing charged.
        type == "reference_refused" -> "сервис не принял запись (нужна запись не короче 30 секунд)"
        type in ["reference_format", "reference_too_large"] -> "запись не удалось прочитать"
        # A free plan pays songs from the balance only: its 402 is an empty balance.
        status == 402 -> "на балансе бота не хватает денег, пополнить можно в «Кабинете»"
        type == "usage_limit_reached" -> "лимит тарифа исчерпан, подробности в «Кабинете»"
        status == 429 -> "слишком много заданий сразу, попробуйте через пару минут"
        status == 422 -> "сервис отказался делать песню по этому описанию"
        true -> "сервис музыки не принял задание"
      end

    money? = status == 402 or type == "usage_limit_reached"

    if money? and seconds_left(job) > 0 and back_to_owner(job, why) do
      if Repo.exists?(from j in Job, where: j.id == ^job.id and j.status == "awaiting_owner" and
           j.note_kind == "refused" and j.note_seq == ^(job.note_seq + 1)) do
        tell(inst, "Песня «#{song_title(job)}» не оплачена: #{why}. Денег не списано. " <>
          "Если заказ ещё ждёт оплаты, пополните баланс и нажмите «Оплатить» в том же сообщении в течение #{minutes_left(job)} мин.")
      end
    else
      fail(job, inst, why, :not_started)
    end
  end

  # A refusal for money (empty balance, plan limit) was answered before the job
  # was kept, so nothing ran and nothing is charged: the row goes back to the
  # owner, and the same «Оплатить» works after a top-up until the request
  # expires. `submitted_at` is cleared so it does not count toward the daily cap.
  defp back_to_owner(job, why) do
    {:ok, restored} = Repo.transaction(fn ->
      {n, _} =
        Repo.update_all(
          from(j in Job, where: j.id == ^job.id and j.status == "submitting" and is_nil(j.gateway_job_id)),
          set: [status: "awaiting_owner", submitted_at: nil, sent_at: nil, error: why, updated_at: now()]
        )

      if n == 1, do: Notes.write(job, "refused", %{why: why, charge: :none}, status: "awaiting_owner", wake: false)
      n == 1
    end, mode: :immediate)
    if restored, do: Notes.wake(job.instance_id)
    restored
  end

  defp seconds_left(job), do: DateTime.diff(DateTime.add(job.inserted_at, @awaiting_ttl_s, :second), now(), :second)

  defp minutes_left(job), do: max(div(seconds_left(job) + 59, 60), 1)

  # --- the poller's pass -----------------------------------------------------

  @doc """
  One pass over every unfinished song: expire what waited too long, fail a
  submit that never came back, follow running jobs and deliver finished ones.
  """
  def sweep do
    expire_stale(nil)
    stale_submits()

    from(j in Job, where: j.status == "pending", order_by: j.id)
    |> Repo.all()
    |> Task.async_stream(&follow/1, max_concurrency: 4, timeout: 600_000, on_timeout: :kill_task)
    |> Stream.run()
  end

  # `instance_id` nil: every bot's.
  defp expire_stale(instance_id) do
    cutoff = DateTime.add(now(), -@awaiting_ttl_s, :second)
    q = from(j in Job, where: j.status == "awaiting_owner" and j.inserted_at <= ^cutoff)
    q = if instance_id, do: where(q, [j], j.instance_id == ^instance_id), else: q
    Repo.update_all(q, set: [status: "expired", finished_at: now(), updated_at: now()])
  end

  defp stale_submits do
    cutoff = DateTime.add(now(), -@submit_stale_s, :second)

    from(j in Job, where: j.status == "submitting" and is_nil(j.gateway_job_id) and j.submitted_at <= ^cutoff)
    |> Repo.all()
    |> Enum.each(fn job ->
      case Repo.get(Instance, job.instance_id) do
        nil -> :ok
        # Never sent: druzhok restarted while the recording was prepared.
        inst when is_nil(job.sent_at) -> fail(job, inst, "заказ не ушёл в сервис (сбой у нас), попросите бота ещё раз", :not_started, unsent: true)
        inst -> fail(job, inst, @unknown, :unknown, still_submitting: true)
      end
    end)
  end

  defp follow(%Job{} = job) do
    case Repo.get(Instance, job.instance_id) do
      %Instance{ruoc_api_key: key} = inst when is_binary(key) ->
        case Audio.status(key, job.gateway_job_id) do
          {:ok, %{"status" => "completed"}} ->
            deliver(job, inst)

          {:ok, %{"status" => s} = st} when s in ["failed", "cancelled", "expired"] ->
            why = if st["error"] == "content policy violation", do: "сервис отказался делать песню по этому описанию", else: "сервис не смог её сделать"
            fail(job, inst, why, :ended)

          {:ok, _running} ->
            if overdue?(job), do: fail(job, inst, "не дождалась ответа сервиса", :ended), else: :ok

          # The status could not be read: the job may have completed and been charged.
          _unread ->
            if overdue?(job), do: fail(job, inst, @unknown, :unknown), else: :ok
        end

      _ ->
        if overdue?(job), do: mark(job, "failed", "бот не настроен", charge: :unknown), else: :ok
    end
  rescue
    e -> Logger.error("[music] job #{job.id}: follow crashed: #{Exception.message(e)}")
  end

  defp overdue?(job), do: DateTime.diff(now(), job.submitted_at, :second) > @pending_cap_s

  defp deliver(job, inst) do
    case Audio.content(inst.ruoc_api_key, job.gateway_job_id) do
      {:ok, bytes, type} ->
        send_file(job, inst, bytes, type)

      other ->
        Logger.warning("[music] #{inst.name} job #{job.id}: download failed: #{inspect(other) |> String.slice(0, 200)}")
        if overdue?(job), do: fail(job, inst, "песня готова, но файл не скачался", :charged), else: :ok
    end
  end

  defp send_file(job, inst, bytes, type) do
    if byte_size(bytes) > Application.get_env(:druzhok, :music_max_bytes, @telegram_max_bytes),
      do: too_big(job, inst),
      else: upload(job, inst, bytes, type)
  end

  defp too_big(job, inst) do
    tell(inst, "Песня «#{song_title(job)}» готова, но файл больше 50 МБ: Telegram не принимает такие от ботов. Номер для поддержки: music-#{job.id}.")
    mark(job, "failed", "файл больше 50 МБ", charge: :charged)
  end

  defp upload(job, inst, bytes, type) do
    format = job.format || "mp3"
    file = {:upload, bytes, "song-#{job.id}.#{format}", content_type(format, type)}
    caption = "Песня: #{song_title(job)}"

    result =
      if format in ["mp3", "m4a"],
        do: API.send_audio(inst.telegram_token, inst.owner_telegram_id, file, %{caption: caption, title: song_title(job)}),
        else: API.send_document(inst.telegram_token, inst.owner_telegram_id, file, %{caption: caption})

    case result do
      {:ok, _} ->
        Logger.info("[music] #{inst.name} job #{job.id}: delivered (#{byte_size(bytes)} bytes)")
        if mark(job, "done", nil), do: Notes.write(job, "delivered")

      {:error, why} ->
        Logger.warning("[music] #{inst.name} job #{job.id}: Telegram refused the file: #{inspect(why) |> String.slice(0, 200)}")

        # A timeout, a 429 or a 5xx: the file is still at the gateway, the next pass tries again.
        if transient?(why) and not overdue?(job) do
          :ok
        else
          tell(inst, "Песня «#{song_title(job)}» готова, но Telegram не принял файл. Номер для поддержки: music-#{job.id}.")
          mark(job, "failed", "Telegram не принял файл", charge: :charged)
        end
    end
  end

  defp transient?(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"error_code" => code}} when is_integer(code) -> code == 429 or code >= 500
      _ -> true
    end
  end

  defp transient?(%{"error_code" => code}) when is_integer(code), do: code == 429 or code >= 500
  defp transient?(_transport), do: true

  defp content_type("mp3", _), do: "audio/mpeg"
  defp content_type("m4a", _), do: "audio/mp4"
  defp content_type("wav", _), do: "audio/wav"
  defp content_type("flac", _), do: "audio/flac"
  defp content_type(_, type), do: type

  # The row ends as failed and the owner hears why: `:not_started` (nothing
  # was charged), `:unknown` (the submit may have gone through), `:ended` (the
  # gateway's job failed: it charges nothing for that), `:charged` (it completed:
  # paid, but not delivered).
  defp fail(job, inst, why, kind, opts \\ []) do
    charge =
      case kind do
        :unknown -> :unknown
        :charged -> :charged
        _ -> :none
      end

    if mark(job, "failed", why, Keyword.put(opts, :charge, charge)) do
      text =
        case kind do
          :not_started -> "Песня «#{song_title(job)}» не началась: #{why}. Денег не списано."
          :unknown -> "Песня «#{song_title(job)}»: неизвестно, началась ли она, возможно, деньги списаны. Номер для поддержки: music-#{job.id}."
          :ended -> "Песня «#{song_title(job)}» не получилась: #{why}. Денег не списано."
          :charged -> "Песня «#{song_title(job)}»: #{why}, а оплата прошла. Номер для поддержки: music-#{job.id}."
        end

      tell(inst, text)
    end

    :ok
  end

  # Ends an unfinished row once: false when something else already ended it.
  # `still_submitting: true`: only while no submit has come back (the stale
  # sweep must never end a row its slow submit just moved to pending).
  # Ending it as failed leaves the bot a `failed` note with `charge:` (`:none`,
  # the default; `:unknown`; `:charged`).
  defp mark(job, status, error, opts \\ []) do
    q =
      cond do
        opts[:unsent] ->
          from(j in Job, where: j.id == ^job.id and j.status == "submitting" and is_nil(j.gateway_job_id) and is_nil(j.sent_at))

        opts[:still_submitting] ->
          from(j in Job, where: j.id == ^job.id and j.status == "submitting" and is_nil(j.gateway_job_id))

        true ->
          from(j in Job, where: j.id == ^job.id and j.status in ^Job.unfinished())
      end

    {n, _} = Repo.update_all(q, set: [status: status, error: error, finished_at: now(), updated_at: now()])

    if n == 1 and status == "failed", do: Notes.write(job, "failed", %{why: error, charge: opts[:charge] || :none}, status: "failed")

    n == 1
  end

  defp tell(%Instance{telegram_token: t, owner_telegram_id: o} = inst, text) when is_binary(t) and is_integer(o) do
    with {:error, why} <- API.send_message(t, o, text) do
      Logger.warning("[music] #{inst.name}: owner not told: #{inspect(why) |> String.slice(0, 200)}")
    end
  end

  defp tell(_inst, _text), do: :ok

  # --- catalogue helpers -----------------------------------------------------

  # The default model first: Settings `music_default_model` when listed, else ruoc's first.
  defp ordered(list) do
    best = default_model_id(list)
    {first, rest} = Enum.split_with(list, &(&1["id"] == best))
    first ++ rest
  end

  defp default_model_id([]), do: nil

  defp default_model_id([first | _] = list) do
    wanted = Settings.get("music_default_model")
    if Enum.any?(list, &(&1["id"] == wanted)), do: wanted, else: first["id"]
  end

  defp seconds(%{"kopecks_per_second" => k, "min_seconds" => lo, "max_seconds" => hi})
       when is_integer(k) and k > 0 and is_integer(lo) and is_integer(hi),
       do: %{min: lo, max: hi}

  defp seconds(_), do: nil

  defp lyrics?(m), do: is_integer(m["max_lyrics_chars"]) and m["max_lyrics_chars"] > 0

  @doc false
  # For display only: the price a model's own unit sells at.
  def price_text(%{"kopecks_per_track" => k}) when is_integer(k) and k > 0, do: "#{Audio.rub(k)} за трек"

  def price_text(%{"kopecks_per_second" => k} = m) when is_integer(k) and k > 0 do
    d = m["default_seconds"]
    example = if is_integer(d) and d > 0, do: " (#{d} с — #{Audio.rub(k * d)})", else: ""
    "#{Audio.rub(k)} за секунду#{example}"
  end

  def price_text(_), do: "цена по запросу"

  # The models offered to bots: those that take the owner's recording (Mureka).
  defp offered(models), do: models |> Ruoc.music_models() |> Enum.filter(&(&1["reference"] == true))

  defp present?(v), do: is_binary(v) and v != ""

  defp now, do: DateTime.utc_now()
end
