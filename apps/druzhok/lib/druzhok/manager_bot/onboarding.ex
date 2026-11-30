defmodule Druzhok.ManagerBot.Onboarding do
  @moduledoc """
  Pure-function state machine for the manager bot's onboarding flow.

  Steps: :idle → :name → :language → :character → :confirm → :done
  Each step returns {:ok, session, reply} or {:retry, session, reply}.
  Reply types: {:text, text}, {:keyboard, text, rows}, {:edit, text, rows},
               {:confirm, session}, {:edit_confirm, session}
  """

  def new_session do
    %{
      step: :idle,
      name: nil,
      language: nil,
      # The character picked (`Voice.soul_presets/0`), nil for «Пропустить».
      soul_preset: nil,
      username: nil,
      # The code the person came in with, until ruoc has redeemed it.
      invite: nil,
      message_id: nil,
      started_at: System.system_time(:second)
    }
  end

  # --- Main menu ---

  @create "🤖 Создать бота"
  @my_bots "📋 Мои боты"
  @my_bot "🤖 Мой бот"
  @pictures "🎨 Картинки"
  @invite "🎁 Пригласить"
  @delete "🗑 Удалить"

  # The character buttons, in order: key (`soul:<key>`), label. Every key but
  # "skip" is one of `Voice.soul_presets/0`.
  @characters [
    {"friendly", "😊 Дружелюбный"},
    {"business", "💼 Деловой"},
    {"humor", "😄 С юмором"},
    {"brief", "⚡ Коротко и по делу"},
    {"skip", "Пропустить"}
  ]

  @doc "Every label the reply keyboard can carry; none of them is ever a bot name or a code."
  def menu_texts, do: [@create, @my_bots, @my_bot, @pictures, @invite, @delete]

  @doc """
  The reply keyboard for a person with `bot_count` bots. Two bots is the
  rule (`ManagerBot`'s `@max_bots_per_user`): one bot gets its controls plus
  the create button, two or more get the list and no create button. A bot whose panel
  works (`panel_ready?/1`) is set up there, so its owner gets no 🎨 or 🗑.
  """
  def main_menu_keyboard(bot_count \\ 0, panel_ready? \\ false) do
    rows =
      case {bot_count, panel_ready?} do
        {0, _} ->
          [[%{text: @create}]]

        {1, true} ->
          [[%{text: @my_bot}], [%{text: @invite}], [%{text: @create}]]

        {1, false} ->
          [[%{text: @my_bot}, %{text: @pictures}], [%{text: @invite}, %{text: @delete}], [%{text: @create}]]

        _ ->
          [[%{text: @my_bots}]]
      end

    %{keyboard: rows, resize_keyboard: true, one_time_keyboard: false}
  end

  @doc """
  Whether the owner's «Кабинет» button exists and opens druzhok's panel, so
  settings and delete live there (panel controls spec, «Superbot»): the
  panel is on, a public host is set, and the button was set to the panel's
  address. Any other bot keeps the superbot's own controls.
  """
  def panel_ready?(%Druzhok.Instance{} = inst) do
    url = Druzhok.Panel.url(inst)

    inst.cabinet_off != true and inst.cabinet_menu_set == true and is_binary(url) and
      inst.cabinet_url == url
  end

  def panel_ready?(_), do: false

  def moved_to_panel,
    do: "Теперь это в «Кабинете» бота: откройте бота и нажмите «Кабинет» внизу."

  def moved_to_panel_alert, do: "Теперь это в «Кабинете» бота"

  def welcome_message do
    "Привет! Я помогу создать персонального AI-бота."
  end

  @doc "The /start intro for somebody with no bot yet; everyone else gets `welcome_message/0`."
  def intro_message do
    """
    Привет! Здесь за минуту появится ваш личный AI-помощник в Telegram.
    Он отвечает на вопросы, понимает голосовые и фото, рисует картинки, ищет в интернете и напоминает о делах.
    Начать можно бесплатно, тарифы — в «Кабинете» бота.\
    """
  end

  # --- Step handlers ---

  # Main menu buttons (text from reply keyboard)
  def handle_input(%{step: step} = session, %{text: @create})
      when step in [:idle, :done] do
    {session, text} = begin_create(session, session.invite)
    {:ok, session, {:reply_keyboard, text, name_keyboard()}}
  end

  def handle_input(_session, %{text: @my_bots}) do
    {:ok, new_session(), {:my_bots}}
  end

  # Invite step: the person has no admission; whatever they type is a code
  # for ManagerBot to check with ruoc. Menu buttons keep working.
  def handle_input(%{step: :invite} = session, %{text: text}) do
    code = String.trim(text || "")

    cond do
      code in menu_texts() -> handle_input(new_session(), %{text: code})
      code == "" -> {:retry, session, {:text, invite_prompt()}}
      true -> {:ok, session, {:check_invite, code}}
    end
  end

  def handle_input(%{step: :invite} = session, _input), do: {:retry, session, {:text, invite_prompt()}}

  # Name step
  def handle_input(%{step: :name} = session, %{text: text}) do
    name = String.trim(text || "")
    cond do
      name == "" ->
        {:retry, session, {:text, "Имя не может быть пустым. Как назовём бота?"}}
      name in menu_texts() ->
        # Re-dispatch menu buttons during name entry from a fresh session;
        # re-dispatching with step :name would loop forever.
        handle_input(new_session(), %{text: name})
      true ->
        username = generate_bot_username(name)
        # Every transition restamps the clock, so the TTL measures idleness and
        # not the whole flow: naming a bot in Telegram takes minutes.
        # No language step: CleoHub's people write Russian, and the cabinet's
        # Настройки switches it later. The name is acknowledged on its own line
        # (`name_ack/1`), which also takes the name keyboard away.
        session = %{session | step: :character, name: name, username: username, language: "ru",
                              started_at: System.system_time(:second)}
        {:ok, session, {:named_keyboard, character_prompt(), character_buttons()}}
    end
  end

  # Language step: no longer offered (a name goes straight to the character);
  # kept for a session that reached it before that change.
  def handle_input(%{step: :language} = session, %{callback_data: "lang:" <> lang})
      when lang in ["ru", "en"] do
    session = %{session | step: :character, language: lang, started_at: System.system_time(:second)}
    {:ok, session, {:edit, character_prompt(), character_buttons()}}
  end

  def handle_input(%{step: :language} = session, _input) do
    {:retry, session, {:edit, "Язык:", language_buttons()}}
  end

  # Character step: one tap seeds SOUL.md's style sentence at the first start
  # (`Voice.soul_md/2`); «Пропустить» keeps the default. Typed text asks again
  # with fresh buttons and keeps the session.
  def handle_input(%{step: :character} = session, %{callback_data: "soul:" <> key}) do
    case List.keyfind(@characters, key, 0) do
      {_key, _label} ->
        preset = if key == "skip", do: nil, else: key
        session = Map.merge(session, %{step: :confirm, soul_preset: preset, started_at: System.system_time(:second)})
        {:ok, session, {:edit_confirm, session}}

      nil ->
        {:retry, session, {:edit, character_prompt(), character_buttons()}}
    end
  end

  def handle_input(%{step: :character} = session, %{text: _}) do
    {:retry, session, {:keyboard, "Выберите кнопкой. " <> character_prompt(), character_buttons()}}
  end

  def handle_input(%{step: :character} = session, _input) do
    {:retry, session, {:edit, character_prompt(), character_buttons()}}
  end

  # Confirm step
  def handle_input(%{step: :confirm} = session, _input) do
    {:retry, session, {:edit_confirm, session}}
  end

  # Done / idle
  def handle_input(%{step: :done}, _input) do
    {:ok, new_session(), {:text, "Бот уже создан! Используйте меню внизу."}}
  end

  def handle_input(session, _input) do
    {:retry, session, {:text, "Используйте кнопки меню внизу."}}
  end

  @doc "Put the session at the invite step; ManagerBot sends the prompt."
  def ask_invite(session), do: {%{session | step: :invite, started_at: System.system_time(:second)}, invite_prompt()}

  def invite_prompt, do: "Создание по приглашению. Введите код или откройте ссылку от друга."

  @doc """
  Park the session while ruoc is asked about `code`. Nothing the person sends
  counts until the answer lands, which is what keeps one user from spending
  the poll loop on a round trip per message.
  """
  def begin_check(session, code), do: %{session | step: :checking, invite: code, started_at: System.system_time(:second)}

  def invite_status_message(:spent), do: "Этот код уже использован."
  def invite_status_message(:expired), do: "Срок этого кода истёк."
  def invite_status_message(:invalid), do: "Код не найден. Проверьте ссылку или попросите новый."
  def invite_status_message(_), do: "Не получилось проверить код, попробуйте позже."

  @doc "Start naming the bot, carrying the (checked) code to provisioning."
  def begin_create(session, invite \\ nil) do
    {%{session | step: :name, invite: invite, started_at: System.system_time(:second)}, "Как назовём бота?\nИли напишите своё имя."}
  end

  @doc "The line that takes the chosen name, and the name keyboard with it."
  def name_ack(name), do: "Отлично, #{name}!"

  @doc """
  The name suggestions under the naming prompt: four from the pool
  (`Names.pick/0`), drawn again every time the prompt is sent.
  """
  def name_keyboard(names \\ Druzhok.ManagerBot.Names.pick()) do
    rows = names |> Enum.map(&%{text: &1}) |> Enum.chunk_every(2)
    %{keyboard: rows, resize_keyboard: true, one_time_keyboard: true}
  end

  def create_race_message, do: "Код успели использовать. Попросите новый и создайте бота заново."
  def name_taken_message, do: "Бот с похожим именем уже есть. Создайте бота с другим username."
  def ruoc_quota_message, do: "Сейчас создаётся слишком много ботов, попробуйте позже"
  def unavailable_message, do: "Создание ботов временно недоступно, попробуйте позже."
  def after_create_message(panel? \\ false)

  def after_create_message(true),
    do: "Настройки — в «Кабинете» бота: кнопка внизу в чате с ботом."

  def after_create_message(false), do: "Управление ботом — в меню внизу."
  def after_delete_message, do: "Можно создать нового бота."

  # --- Message builders ---

  def confirm_message(session, manager_username) do
    username = session.username || generate_bot_username(session.name)
    encoded_name = URI.encode(session.name)
    link = "https://t.me/newbot/#{manager_username}/#{username}?name=#{encoded_name}"

    character =
      case character_label(session[:soul_preset]) do
        nil -> ""
        label -> "\nХарактер: #{label}"
      end

    text = "📋 #{escape_markdown(session.name)}#{character}\n\nTelegram откроет окно — нажмите там «Создать», имя можно не менять.\nНажмите кнопку, чтобы создать:"
    keyboard = [[%{text: "🤖 Создать «#{session.name}»", url: link}]]

    {text, keyboard, link}
  end

  defp escape_markdown(text), do: String.replace(text, ~r/([\\_*`\[])/u, "\\\\\\1")

  @provision_steps [
    "Выращиваю нейроны",
    "Загружаю сознание",
    "Прикручиваю инструменты",
    "Прививаю чувство юмора",
    "Объясняю, кто тут главный",
    "Наливаю кофе",
    "Учу здороваться"
  ]

  @doc "The checklist a creator watches while their bot is provisioned, in order."
  def provision_steps, do: @provision_steps

  @doc """
  Progress message with the first `step` items ticked and the next one
  pending. Past the last step it keeps showing the last one, so a slow
  provision never claims to be done early.
  """
  def progress_message(bot_username, step) do
    step = min(step, length(@provision_steps) - 1)
    {done, [current | _]} = Enum.split(@provision_steps, step)
    lines = Enum.map(done, &"✅ #{&1}") ++ ["⏳ #{current}…"]
    "🥚 Создаю @#{bot_username}\n\n" <> Enum.join(lines, "\n")
  end

  def completion_message(bot_username) do
    "✅ Бот @#{bot_username} создан и запущен!\n→ Написать боту: https://t.me/#{bot_username}"
  end

  def closed_message, do: "Создание новых ботов сейчас закрыто. Уже созданные боты работают как обычно."

  def full_message, do: "Сейчас все места заняты. Попробуйте позже — мы расширяемся."

  def limit_message, do: "У вас уже 2 бота. Удалите одного, чтобы создать нового."

  @doc """
  The one-bot card: the bot line and a button into its chat. A web_app
  button here would carry init data signed for the superbot, which the
  panel refuses, so the card points at the bot's own «Кабинет» instead.
  """
  def my_bot_message(bot) do
    text =
      if bot[:panel_ready],
        do:
          bot_line(bot) <>
            "\n\nНастройки, тариф и удаление — в «Кабинете»: откройте бота и нажмите «Кабинет» внизу.",
        else: bot_line(bot)

    {text, [[%{text: "💬 Написать", url: "https://t.me/#{bot_handle(bot)}"}]]}
  end

  @doc """
  The owner's available referral codes as invites: the superbot deep link,
  and a `t.me/share` link carrying it with a caption. The one place both
  «🎁 Пригласить» and the bot panel (`Druzhok.Panel.invites/1`) take them from.
  """
  def invites(codes, manager_username) do
    for %{status: "available", code: code} = c <- codes, is_binary(code) do
      link = "https://t.me/#{manager_username}?start=ref_#{code}"

      caption =
        if c.you_rub != "0.00",
          do: "Создай своего AI-бота по моей ссылке — мне за это начислят #{c.you_rub} ₽",
          else: "Создай своего AI-бота по моей ссылке"

      # Percent-encoding, not form encoding: Telegram shows a "+" in the
      # shared text as is, so a space must travel as %20.
      share = "https://t.me/share/url?url=#{share_param(link)}&text=#{share_param(caption)}"
      %{link: link, share_url: share, you_rub: c.you_rub, friend_rub: c.friend_rub}
    end
  end

  defp share_param(text), do: URI.encode(text, &URI.char_unreserved?/1)

  @doc """
  What «🎁 Пригласить» sends, in order: an intro, one message per available
  code with its deep link and a share button, then one message listing the
  redeemed codes. `codes` is `Druzhok.Ruoc.referrals/1`'s list.
  """
  def referrals_messages(codes, manager_username) do
    redeemed = Enum.filter(codes, &(&1.status == "redeemed"))

    shares =
      Enum.map(invites(codes, manager_username), fn i ->
        {i.link, [[%{text: "Поделиться", url: i.share_url}]]}
      end)

    intro = if shares == [], do: [], else: [{"Пригласите друга — по этой ссылке он сможет создать своего бота:", []}]

    used =
      case redeemed do
        [] ->
          []

        list ->
          line =
            Enum.map_join(list, "\n", &String.trim("Использован " <> if(&1.redeemed_at, do: short_date(&1.redeemed_at), else: "")))

          [{line, []}]
      end

    case intro ++ shares ++ used do
      [] -> [{"У вас пока нет приглашений.", []}]
      messages -> messages
    end
  end

  def my_bots_message(bots) do
    if bots == [] do
      {"У вас пока нет ботов. Нажмите «🤖 Создать бота», чтобы начать!", []}
    else
      lines = Enum.map(bots, &bot_line/1)
      text = "Ваши боты:\n\n" <> Enum.join(lines, "\n")

      buttons = Enum.map(bots, fn bot ->
        handle = bot_handle(bot)
        chat = %{text: "💬 @#{handle}", url: "https://t.me/#{handle}"}

        if bot[:panel_ready],
          do: [chat],
          else: [chat, %{text: "🎨", callback_data: "img:#{bot[:id]}"}, %{text: "🗑", callback_data: "del:#{bot[:id]}"}]
      end)

      {text, buttons}
    end
  end

  # --- Image generation menu ---

  @doc """
  The picture menu for one bot: what is on now, then «Выкл» and one button
  per ruoc image model with its price, ✅ on the current choice. `models` is
  `Druzhok.Ruoc.image_models/0`'s result; a failed list leaves only «Назад».
  """
  def image_menu(bot, {:error, _}) do
    text = "🎨 Картинки для @#{bot_handle(bot)}\n\nСписок моделей сейчас недоступен, попробуйте позже"
    {text, [back_row()]}
  end

  def image_menu(bot, {:ok, models}) do
    enabled? = bot[:image_gen_enabled] == true
    current = current_image_model(bot, models)

    status =
      cond do
        not enabled? -> "выключено"
        is_map(current) -> "#{model_label(current)} за картинку"
        true -> bot[:image_gen_model]
      end

    text = "🎨 Картинки для @#{bot_handle(bot)}\n\nСейчас: #{status}"

    off = [%{text: tick(not enabled?) <> "🚫 Выкл", callback_data: "imgoff:#{bot[:id]}"}]

    choices =
      Enum.map(models, fn m ->
        chosen? = enabled? and is_map(current) and current.id == m.id
        [%{text: tick(chosen?) <> model_label(m), callback_data: "imgset:#{bot[:id]}:#{m.id}"}]
      end)

    {text, [off | choices] ++ [back_row()]}
  end

  @doc "The model a bot with pictures on is using: its own, or ruoc's default when it names none."
  def current_image_model(bot, models) do
    case bot[:image_gen_model] do
      nil -> Enum.find(models, & &1.default) || List.first(models)
      id -> Enum.find(models, &(&1.id == id))
    end
  end

  def image_restarting(:enabled, handle), do: "⏳ Включаю картинки для @#{handle}…"
  def image_restarting(:disabled, handle), do: "⏳ Выключаю картинки для @#{handle}…"

  def image_result(:enabled, _handle, model), do: "✅ Картинки включены: #{model_label(model)} за картинку"
  def image_result(:disabled, handle, _model), do: "✅ Картинки выключены для @#{handle}"
  def image_failed(handle), do: "Не получилось перезапустить @#{handle}, попробуйте ещё раз."

  defp model_label(%{name: name, rub_per_image: rub}), do: "#{name} · #{rub} ₽"
  defp tick(true), do: "✅ "
  defp tick(false), do: ""
  defp back_row, do: [%{text: "« Назад", callback_data: "imgback"}]

  @doc "Confirm prompt + Yes/No keyboard for deleting a bot."
  def delete_confirm(id, handle) do
    text = "⚠️ Точно удалить @#{handle}? Это навсегда — память и история пропадут."
    rows = [[
      %{text: "✅ Да, удалить", callback_data: "delyes:#{id}"},
      %{text: "❌ Отмена", callback_data: "delno"}
    ]]
    {text, rows}
  end

  @doc """
  The superbot's confirmation for a delete started in the panel. The token
  is the row's `delete_confirm_token`; the tap is checked against the owner.
  """
  def panel_delete_confirm(handle, token) do
    text =
      "Удалить бота @#{handle} навсегда? Память, файлы, напоминания и сайт будут удалены. Это нельзя отменить."

    rows = [
      [
        %{text: "✅ Удалить", callback_data: "pdel:#{token}"},
        %{text: "❌ Отмена", callback_data: "pdelno:#{token}"}
      ]
    ]

    {text, rows}
  end

  def panel_delete_started(handle), do: "✅ Бот @#{handle} удаляется."

  def panel_delete_stale,
    do: "Этот запрос на удаление больше не действует. Начните заново в «Кабинете»."

  def delete_done(handle), do: "✅ Бот @#{handle} удалён."
  def delete_cancelled, do: "Отменено."

  @doc "A delete that failed: the reason the controller recorded, or the generic text."
  def delete_failed_message(reason) when is_binary(reason) and reason != "",
    do: "Ошибка удаления: #{reason}\nПопробуйте ещё раз."

  def delete_failed_message(_reason), do: "Ошибка удаления, попробуйте ещё раз."

  defp bot_line(bot) do
    status =
      cond do
        bot[:active] && bot[:sleeping] -> "💤"
        bot[:active] -> "🟢"
        true -> "🔴"
      end

    "#{status} *#{bot.name}* — #{format_balance(bot[:ruoc_balance_rub])}#{format_plan(bot[:ruoc_subscription])}"
  end

  defp format_balance(nil), do: "баланс —"
  defp format_balance(rub), do: "баланс #{rub} ₽"

  defp format_plan(%{plan_name: name, status: "active", period_end: %DateTime{} = at}),
    do: " · план «#{name}», продление #{short_date(at)}"

  defp format_plan(%{plan_name: name, status: "cancelled", period_end: %DateTime{} = at}),
    do: " · план «#{name}» отменён, до #{short_date(at)}"

  defp format_plan(%{plan_name: name}), do: " · план «#{name}»"
  defp format_plan(_), do: ""

  @months ~w(янв фев мар апр мая июн июл авг сен окт ноя дек)

  @doc "Day and short month in Moscow time: `5 окт`."
  def short_date(%DateTime{} = at) do
    local = DateTime.shift_zone!(at, "Europe/Moscow")
    "#{local.day} #{Enum.at(@months, local.month - 1)}"
  end

  defp bot_handle(bot) do
    case bot[:trigger_name] do
      handle when is_binary(handle) and handle != "" -> handle
      _ ->
        name = bot.name
        if String.ends_with?(name, "_bot"), do: name, else: name <> "_bot"
    end
  end

  # --- Username generation ---

  def generate_bot_username(display_name) do
    slug =
      display_name
      |> transliterate()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]/, "_")
      |> String.replace(~r/_+/, "_")
      |> String.trim("_")
      |> String.slice(0, 20)

    slug = if slug == "", do: "bot", else: slug
    # Telegram usernames must start with a letter — prefix if the slug
    # begins with a digit (e.g. a name like "3000" → "b3000_…_bot").
    slug = if String.match?(slug, ~r/^[a-z]/), do: slug, else: "b#{slug}"
    suffix = :crypto.strong_rand_bytes(2) |> Base.encode16(case: :lower)
    "#{slug}_#{suffix}_bot"
  end

  # --- Private ---

  defp character_prompt, do: "Какой характер?"

  defp character_buttons do
    [a, b, c, d, skip] = Enum.map(@characters, fn {key, label} -> %{text: label, callback_data: "soul:#{key}"} end)
    [[a, b], [c, d], [skip]]
  end

  # The label without its emoji, for the confirm card.
  defp character_label(nil), do: nil

  defp character_label(key) do
    case List.keyfind(@characters, key, 0) do
      {_, label} -> label |> String.split(" ", parts: 2) |> List.last()
      nil -> nil
    end
  end

  defp language_buttons do
    [[%{text: "🇷🇺 Русский", callback_data: "lang:ru"}, %{text: "🇬🇧 English", callback_data: "lang:en"}]]
  end

  @transliteration %{
    "а" => "a", "б" => "b", "в" => "v", "г" => "g", "д" => "d",
    "е" => "e", "ё" => "yo", "ж" => "zh", "з" => "z", "и" => "i",
    "й" => "y", "к" => "k", "л" => "l", "м" => "m", "н" => "n",
    "о" => "o", "п" => "p", "р" => "r", "с" => "s", "т" => "t",
    "у" => "u", "ф" => "f", "х" => "kh", "ц" => "ts", "ч" => "ch",
    "ш" => "sh", "щ" => "shch", "ъ" => "", "ы" => "y", "ь" => "",
    "э" => "e", "ю" => "yu", "я" => "ya",
  }

  defp transliterate(text) do
    text
    |> String.graphemes()
    |> Enum.map(fn char ->
      lower = String.downcase(char)
      Map.get(@transliteration, lower, char)
    end)
    |> Enum.join()
  end
end
