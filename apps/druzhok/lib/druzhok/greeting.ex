defmodule Druzhok.Greeting do
  @moduledoc """
  A new bot's first message (spec
  `docs/superpowers/specs/2026-12-14-bot-first-message-design.md`).

  Telegram opens a new bot's chat with START the moment its owner taps
  «Создать», seconds before druzhok has the bot running, and a /start tapped
  then can be lost. So druzhok itself sends the welcome with the bot's token,
  either on the owner's first /start (`on_owner_update/2`, called by the
  webhook controller, which then stores nothing for that /start) or, when no
  /start came, once the owner is proven to have pressed Start
  (`Druzhok.Greeting.Poller`). Hermes never sees the welcome; the owner's next
  message carries a note about it instead (`greeting_reply_pending`).

  State on the row: `greeting_state` "new" (a bot `BotManager.insert/3`
  created, nothing decided), "sending", "sent" or "skipped" (every other
  row: the column default). Each change is one conditional update on the
  current state; only `"new" → "sending"` sends, and only while the owner has
  not written (`greeting_owner_spoke_at`). A send that may have reached
  Telegram is never repeated: a rare missed welcome, never a double one.
  """

  import Ecto.Query
  require Logger

  alias Druzhok.{Instance, Repo}
  alias Druzhok.Telegram.API

  @welcome %{
    "ru" => "Привет! Я %{name}, ваш новый помощник 😊 Я много что умею — рассказать подробнее?",
    "en" => "Hi! I'm %{name}, your new assistant 😊 I can do a lot — want me to tell you more?"
  }

  @note %{
    "ru" =>
      "[Сервис, не владелец: ты уже поприветствовал владельца сообщением «%{welcome}». " <>
        "Это сообщение владельца — ответ на него. Если он согласен узнать больше, коротко расскажи, " <>
        "что умеешь, и предложи попробовать одну конкретную задачу; если он сразу пишет о деле — " <>
        "помоги с ним. Запомни, что он о себе рассказал.]",
    "en" =>
      "[Service, not the owner: you already greeted the owner with «%{welcome}». " <>
        "This message from the owner answers it. If they want to know more, briefly say what you can do " <>
        "and suggest one concrete task to try; if they go straight to a task, help with it. " <>
        "Remember what they tell you about themselves.]"
  }

  @media ~w(voice audio photo document video video_note animation)

  # ── the webhook ─────────────────────────────────────────────────────────────

  @doc """
  What the webhook controller does with an update that passed the group gate:
  `:drop` (the owner's first /start, answered by the welcome: store nothing),
  `{:store, update}` (store it as it is) or `{:store, update, :reply_noted}`
  (the owner's reply with the note in front: call `reply_stored/1` once it is
  stored).
  """
  def on_owner_update(%Instance{} = inst, update) do
    case owner_message(inst, update) do
      nil -> {:store, update}
      msg -> decide(inst, update, msg)
    end
  end

  defp decide(%Instance{greeting_state: state} = inst, update, msg)
       when state in ["new", "sending"] do
    if state == "new" and is_nil(inst.greeting_owner_spoke_at) and start?(msg) do
      first_start(inst, update)
    else
      owner_spoke(inst)
      {:store, update}
    end
  end

  defp decide(%Instance{greeting_state: "sent", greeting_reply_pending: true} = inst, update, msg) do
    if command?(msg) do
      clear_reply(inst.id)
      {:store, update}
    else
      case with_note(update, msg, note(inst)) do
        ^update -> {:store, update}
        noted -> {:store, noted, :reply_noted}
      end
    end
  end

  defp decide(_inst, update, _msg), do: {:store, update}

  # The owner's first /start. Not stored either way: the welcome answers it,
  # now (a started bot) or from the poller once the row is active.
  defp first_start(inst, update) do
    now = DateTime.utc_now()

    from(i in Instance, where: i.id == ^inst.id and is_nil(i.greeting_start_at))
    |> Repo.update_all(set: [greeting_start_at: now])

    cond do
      not inst.active ->
        :drop

      claim(inst.id) ->
        in_background(fn -> deliver(inst.id) end)
        :drop

      true ->
        # Lost to the poller or a concurrent update: an ordinary /start.
        {:store, update}
    end
  end

  defp owner_spoke(inst) do
    now = DateTime.utc_now()

    from(i in Instance, where: i.id == ^inst.id and is_nil(i.greeting_owner_spoke_at))
    |> Repo.update_all(set: [greeting_owner_spoke_at: now])

    from(i in Instance, where: i.id == ^inst.id and i.greeting_state == "new")
    |> Repo.update_all(set: [greeting_state: "skipped"])
  end

  @doc "The owner's noted reply is stored: the next one goes as it is."
  def reply_stored(%Instance{id: id}), do: clear_reply(id)

  defp clear_reply(id) do
    from(i in Instance, where: i.id == ^id and i.greeting_reply_pending)
    |> Repo.update_all(set: [greeting_reply_pending: false])
  end

  defp owner_message(%Instance{owner_telegram_id: owner}, %{
         "message" => %{"from" => %{"id" => owner}, "chat" => %{"type" => "private"}} = msg
       })
       when is_integer(owner),
       do: msg

  defp owner_message(_inst, _update), do: nil

  defp start?(%{"text" => text}) when is_binary(text) do
    case String.split(text, ~r/\s/u, parts: 2) do
      [command | _] -> command in ["/start"] or String.starts_with?(command, "/start@")
      _ -> false
    end
  end

  defp start?(_msg), do: false

  # Hermes's command test, as Telegram.Addressed mirrors it: the first
  # slash token, without @target, not a file path.
  defp command?(msg) do
    text = (msg["text"] || msg["caption"] || "") |> String.trim_leading()

    case text do
      "/" <> rest ->
        command =
          rest |> String.split(~r/\s/u, parts: 2) |> hd() |> String.split("@", parts: 2) |> hd()

        command != "" and not String.contains?(command, "/")

      _ ->
        false
    end
  end

  @doc false
  # The update with `note` in front of the text, or of the caption of a
  # media message (created when absent); entity offsets moved by the note's
  # UTF-16 length. Anything else comes back unchanged.
  def with_note(update, msg, note) do
    prefix = note <> "\n\n"
    shift = utf16_length(prefix)

    cond do
      is_binary(msg["text"]) ->
        put_in(update, ["message"], shifted(msg, "text", "entities", prefix, shift))

      Enum.any?(@media, &Map.has_key?(msg, &1)) ->
        msg = Map.put_new(msg, "caption", "")
        put_in(update, ["message"], shifted(msg, "caption", "caption_entities", prefix, shift))

      true ->
        update
    end
  end

  defp shifted(msg, text_key, entities_key, prefix, shift) do
    msg = Map.put(msg, text_key, prefix <> msg[text_key])

    case msg[entities_key] do
      entities when is_list(entities) ->
        Map.put(msg, entities_key, Enum.map(entities, &shift_entity(&1, shift)))

      _ ->
        msg
    end
  end

  defp shift_entity(%{"offset" => offset} = entity, shift) when is_integer(offset),
    do: %{entity | "offset" => offset + shift}

  defp shift_entity(entity, _shift), do: entity

  defp utf16_length(text),
    do: div(byte_size(:unicode.characters_to_binary(text, :utf8, {:utf16, :little})), 2)

  # ── sending ─────────────────────────────────────────────────────────────────

  @doc "`\"new\" → \"sending\"` while the owner has not written; true when this call took it."
  def claim(id) do
    {n, _} =
      from(i in Instance,
        where: i.id == ^id and i.greeting_state == "new" and is_nil(i.greeting_owner_spoke_at)
      )
      |> Repo.update_all(
        set: [greeting_state: "sending", greeting_claimed_at: DateTime.utc_now()]
      )

    n == 1
  end

  @doc """
  Sends the welcome of a row this process claimed ("sending") and records
  the outcome. A row no longer active, or without owner or token, goes back
  to "new" unsent.
  """
  def deliver(id) do
    case Repo.get(Instance, id) do
      %Instance{greeting_state: "sending"} = inst -> send_claimed(inst)
      _ -> :ok
    end
  end

  defp send_claimed(inst) do
    if inst.active and not inst.delete_requested and is_integer(inst.owner_telegram_id) and
         is_binary(inst.telegram_token) do
      # The text first: a failed name lookup must not count as a send that may have gone out.
      text = welcome(inst)

      result =
        try do
          API.send_message_status(inst.telegram_token, inst.owner_telegram_id, text)
        rescue
          e -> {:error, {:raised, Exception.message(e)}}
        catch
          kind, reason -> {:error, {kind, reason}}
        end

      record(inst, Druzhok.Reminders.outcome(result))
    else
      move(inst.id, "sending", greeting_state: "new", greeting_claimed_at: nil)
    end
  end

  defp record(inst, :ok) do
    move(inst.id, "sending", greeting_state: "sent", greeted_at: DateTime.utc_now())

    # The owner's next message is noted, unless they already wrote meanwhile
    # (or druzhok never sees their messages).
    from(i in Instance,
      where:
        i.id == ^inst.id and i.greeting_state == "sent" and is_nil(i.greeting_owner_spoke_at) and
          i.telegram_mode == "webhook"
    )
    |> Repo.update_all(set: [greeting_reply_pending: true])

    Logger.info("[greeting] #{inst.name}: welcome sent")
  end

  defp record(inst, {:retry, _after_s, why}) do
    move(inst.id, "sending", greeting_state: "new", greeting_claimed_at: nil)
    Logger.info("[greeting] #{inst.name}: welcome not sent (#{why}); the poller tries again")
  end

  defp record(inst, {:refused, code}) do
    move(inst.id, "sending", greeting_state: "skipped")
    Logger.info("[greeting] #{inst.name}: welcome refused (#{code})")
  end

  defp record(inst, {:unknown, why}) do
    move(inst.id, "sending", greeting_state: "sent")

    Logger.warning(
      "[greeting] #{inst.name}: welcome may have been delivered (#{why}); not sent again"
    )
  end

  defp move(id, from_state, set) do
    from(i in Instance, where: i.id == ^id and i.greeting_state == ^from_state)
    |> Repo.update_all(set: set)

    :ok
  end

  @doc false
  def in_background(fun) do
    case Application.get_env(:druzhok, :greeting_send, :async) do
      :sync -> fun.()
      _ -> Task.Supervisor.start_child(Druzhok.Greeting.TaskSup, fun)
    end
  end

  # ── text ────────────────────────────────────────────────────────────────────

  @doc "The welcome, in the bot's language, with its name (may ask Telegram: background only)."
  def welcome(%Instance{} = inst), do: welcome(inst, name(inst))

  defp welcome(inst, name), do: pick(@welcome, inst) |> String.replace("%{name}", name)

  @doc """
  The note in front of the owner's reply. Built in the webhook request, so it
  never asks Telegram for the name: without a display name the welcome is
  quoted with the generic one.
  """
  def note(%Instance{} = inst),
    do: pick(@note, inst) |> String.replace("%{welcome}", welcome(inst, stored_name(inst)))

  defp pick(map, %Instance{language: lang}), do: Map.get(map, lang, map["ru"])

  defp name(%Instance{display_name: name}) when is_binary(name) and name != "", do: name

  # getMe can raise or exit (a body that is not JSON, a pool failure): any
  # failure is the generic name.
  defp name(%Instance{} = inst) do
    with token when is_binary(token) <- inst.telegram_token,
         {:ok, %{"first_name" => first}} when is_binary(first) and first != "" <-
           API.get_me(token) do
      first
    else
      _ -> generic_name(inst)
    end
  rescue
    _ -> generic_name(inst)
  catch
    _, _ -> generic_name(inst)
  end

  defp stored_name(%Instance{display_name: name}) when is_binary(name) and name != "", do: name
  defp stored_name(inst), do: generic_name(inst)

  defp generic_name(%Instance{language: "en"}), do: "your new assistant"
  defp generic_name(_inst), do: "ваш новый помощник"
end
