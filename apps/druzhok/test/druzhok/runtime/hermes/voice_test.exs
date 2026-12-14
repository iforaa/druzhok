defmodule Druzhok.Runtime.Hermes.VoiceTest do
  # async: false — the rollback test walks every instance row.
  use ExUnit.Case, async: false

  alias Druzhok.Runtime.Hermes
  alias Druzhok.Runtime.Hermes.{Rollback, Voice}

  @hermes_default "You are Hermes Agent, built by Nous Research. Be direct: match the length of your reply to the weight of the ask — a one-line question gets a one-line answer, and finished work gets a short report of what changed, what's verified, and what's left, never a replay of the process. No filler (\"Great question,\" \"I'd be happy to\"), no restating the request back, no re-summarizing what you already said, no narrating tool calls the user can see. Plain claims over adjectives; when unsure, say so plainly. Agree because it's right, not because the user said it. Depth is earned — give it when the user asks for detail, teaches, or the stakes demand it, not by default."

  defp old_template(name) do
    String.trim("""
    Тебя зовут #{name}. Ты персональный AI-ассистент. Ты помогаешь пользователю
    с любыми задачами: отвечаешь на вопросы, пишешь и редактируешь код, анализируешь
    информацию, выполняешь действия через инструменты. Общаешься понятно и по делу.
    """)
  end

  # The seed as prod bots have it: druzhok's sections spliced in, the footer
  # eaten by the old section sync.
  @spliced_seed """
  # AGENTS.md — Персональный ассистент

  ## Каждая сессия

  _Эта секция перезаписывается druzhok при каждом старте бота. Не правь руками._

  Не спрашивай разрешения. Просто делай.

  ## Память

  - **Ежедневные заметки:** `memory/YYYY-MM-DD.md`

  ### Записывай — никаких мысленных заметок!

  - Выучил урок → обнови AGENTS.md или TOOLS.md

  ## Безопасность

  - Приватные данные не утекают. Никогда.
  - Деструктивные команды — только с разрешения.
  - Сомневаешься — спроси.

  ## Групповые чаты

  Участвуй, но не доминируй. Отвечай когда упомянут или когда реально полезен.

  ## Стиль

  - Простой вопрос → простой ответ.

  ## Публикация сайтов

  1. Проверь переменную окружения `BOT_SITE_BASE_URL`.
  """

  setup do
    root = Path.join(System.tmp_dir!(), "voice-#{System.unique_integer([:positive])}")
    home = Path.join(root, "bot")
    File.mkdir_p!(Path.join(home, "workspace"))
    on_exit(fn -> File.rm_rf!(root) end)
    %{home: home}
  end

  test "app identities and cron keep the app rules without changing an edited SOUL", %{home: home} do
    b = %{ruoc_partner: "app", display_name: "Клео", app_voice_replies: true}
    Voice.sync_soul(b, home)
    assert soul(home) =~ "КлеоХаб"
    refute soul(home) =~ ~r/Telegram|Кабинет|оплата/
    assert Voice.product_rules(b) == Voice.app_rules(b)
    assert Voice.app_rules(b) =~ "ответь голосом"
    assert Voice.app_rules(%{b | app_voice_replies: false}) =~ "Отвечай текстом"
    put_soul(home, "мои правила")
    Voice.sync_soul(b, home)
    assert soul(home) == "мои правила"
  end

  test "polls are a Telegram capability: app rules do not name the tool" do
    line = "- опросы в Telegram: создать, посмотреть голоса, закрыть (инструмент telegram_poll);"
    assert Voice.product_rules(%{name: "b"}) =~ line
    refute Voice.app_rules(%{name: "b"}) =~ "telegram_poll"
    refute Voice.product_rules(%{name: "b", ruoc_partner: "app"}) =~ "telegram_poll"
  end

  defp soul(home), do: File.read!(Path.join(home, "SOUL.md"))
  defp put_soul(home, text), do: File.write!(Path.join(home, "SOUL.md"), text)
  defp agents(home), do: Path.join([home, "workspace", "AGENTS.md"])

  defp baks(dir, name),
    do: dir |> File.ls!() |> Enum.filter(&String.starts_with?(&1, name <> ".bak-"))

  describe "sync_soul/2" do
    test "a missing SOUL.md is written with the name and its hash returned", %{home: home} do
      attrs = Voice.sync_soul(%{display_name: "Вася"}, home)
      assert soul(home) =~ "Тебя зовут Вася."
      assert attrs == %{soul_sha256: Voice.sha256(soul(home)), soul_version: Voice.soul_version()}
    end

    test "with no name, a missing SOUL.md is «CleoHub»; the slug is never the name", %{home: home} do
      Voice.sync_soul(%{name: "vasya_8b05", display_name: nil}, home)
      assert soul(home) =~ "Тебя зовут CleoHub."
      assert soul(home) =~ "часть сервиса CleoHub."
      refute soul(home) =~ "vasya"
      refute soul(home) =~ "Дружок"
    end

    # What druzhok wrote before the rename, byte for byte: the upgrade must
    # recognise it by its recorded hash.
    defp old_soul(name) do
      name
      |> Voice.soul_md()
      |> String.replace("часть сервиса CleoHub.", "часть сервиса Дружок.")
    end

    test "a nameless bot's unedited SOUL.md moves to the new text", %{home: home} do
      old = old_soul("Дружок")
      put_soul(home, old)

      attrs = Voice.sync_soul(%{display_name: nil, soul_sha256: Voice.sha256(old)}, home)

      assert soul(home) == Voice.soul_md("CleoHub")
      assert attrs == %{soul_sha256: Voice.sha256(soul(home)), soul_version: Voice.soul_version()}
      assert baks(home, "SOUL.md") == []

      # Settled: the next start changes nothing, and a later name still lands.
      assert Voice.sync_soul(%{display_name: "  ", soul_sha256: attrs.soul_sha256}, home) == %{}
      Voice.sync_soul(%{display_name: "Вася", soul_sha256: attrs.soul_sha256}, home)
      assert soul(home) == Voice.soul_md("Вася")
    end

    test "a named bot's unedited SOUL.md moves to the new text and keeps its name", %{home: home} do
      old = old_soul("Вася")
      put_soul(home, old)

      Voice.sync_soul(%{display_name: "Вася", soul_sha256: Voice.sha256(old)}, home)

      assert soul(home) == Voice.soul_md("Вася")
      refute soul(home) =~ "Дружок"
    end

    test "a nameless bot's edited SOUL.md is left alone, the old service name included", %{
      home: home
    } do
      old = old_soul("Дружок")
      edited = old <> "\nЛюбишь котов.\n"
      put_soul(home, edited)

      assert Voice.sync_soul(%{display_name: nil, soul_sha256: Voice.sha256(old)}, home) == %{}
      assert soul(home) == edited

      # So is a file with no hash on record: nothing says druzhok wrote it.
      put_soul(home, old)
      assert Voice.sync_soul(%{display_name: nil}, home) == %{}
      assert soul(home) == old
    end

    test "druzhok's own text is rewritten when the name changes, and left when it does not", %{
      home: home
    } do
      %{soul_sha256: sha} = Voice.sync_soul(%{display_name: "Вася"}, home)
      assert Voice.sync_soul(%{display_name: "Вася", soul_sha256: sha}, home) == %{}

      %{soul_sha256: sha2} = Voice.sync_soul(%{display_name: "Василий", soul_sha256: sha}, home)
      assert soul(home) =~ "Тебя зовут Василий."
      assert sha2 == Voice.sha256(soul(home))
      assert baks(home, "SOUL.md") == []
    end

    for {label, text} <- [
          {"hermes's default", @hermes_default},
          {"the old template, one name", "OLD:Джарвис"},
          {"the old template, another name", "OLD:Medical Assistant"}
        ] do
      test "a legacy text is backed up once and replaced: #{label}", %{home: home} do
        legacy =
          case unquote(text) do
            "OLD:" <> name -> old_template(name)
            t -> t
          end

        put_soul(home, legacy)
        assert %{soul_sha256: sha} = Voice.sync_soul(%{display_name: "Вася"}, home)
        assert soul(home) =~ "Тебя зовут Вася."
        assert [bak] = baks(home, "SOUL.md")
        assert File.read!(Path.join(home, bak)) == legacy

        # Idempotent: a second run changes nothing and makes no second copy.
        assert Voice.sync_soul(%{display_name: "Вася", soul_sha256: sha}, home) == %{}
        assert length(baks(home, "SOUL.md")) == 1
      end
    end

    test "a legacy text is not replaced when its backup cannot be written", %{home: home} do
      put_soul(home, @hermes_default)
      # Nothing can be made in the dir: every TenantFiles write fails.
      File.chmod!(home, 0o500)
      on_exit(fn -> File.chmod(home, 0o700) end)
      assert Voice.sync_soul(%{display_name: "Вася"}, home) == %{}
      assert soul(home) == @hermes_default
    end

    test "a legacy text is kept while the name is unknown", %{home: home} do
      put_soul(home, @hermes_default)
      assert Voice.sync_soul(%{display_name: nil}, home) == %{}
      assert soul(home) == @hermes_default
    end

    test "an edited SOUL.md is left alone", %{home: home} do
      put_soul(home, "Ты — кот Вася. Мурлычешь.")

      assert Voice.sync_soul(%{name: "edited", display_name: "Вася", soul_sha256: "other"}, home) ==
               %{}

      assert soul(home) == "Ты — кот Вася. Мурлычешь."
    end

    test "a soul edited in the panel is left alone, even when the Telegram name changes", %{
      home: home
    } do
      written = Voice.sync_soul(%{display_name: "Вася"}, home)
      edited = "# Характер от владельца\n"
      File.write!(Path.join(home, "SOUL.md"), edited)

      assert Voice.sync_soul(Map.put(written, :display_name, "Петя"), home) == %{}
      assert File.read!(Path.join(home, "SOUL.md")) == edited
    end

    test "a symlink and a dangling symlink are refused, never followed", %{home: home} do
      target = Path.join(Path.dirname(home), "outside.md")
      File.write!(target, "host file")
      File.ln_s!(target, Path.join(home, "SOUL.md"))
      assert Voice.sync_soul(%{display_name: "Вася"}, home) == %{}
      assert File.read!(target) == "host file"

      File.rm!(Path.join(home, "SOUL.md"))
      dangling = Path.join(Path.dirname(home), "nowhere.md")
      File.ln_s!(dangling, Path.join(home, "SOUL.md"))
      assert Voice.sync_soul(%{display_name: "Вася"}, home) == %{}
      refute File.exists?(dangling)
    end

    # Version 2, before the cleohub tools: what Вася and every untouched bot hold.
    @v2 """
    Тебя зовут Вася. Ты личный помощник в Telegram, часть сервиса CleoHub.

    Говоришь дружелюбно и простыми словами, без жаргона. По умолчанию коротко; подробно — когда просят или когда это важно.

    Ты не рассуждаешь о том, что ты «языковая модель», и не рассказываешь, как устроен внутри. Ты не программист-агент: код пишешь, только когда об этом просят.

    Всегда:
    - не говори о «балансе», «кредитах» и провайдерах;
    - упёрся в лимит — скажи об этом прямо и предложи открыть «Кабинет» (кнопка меню бота);
    - личные данные пользователя никому не раскрывай.
    """

    @tag :tmp_dir
    test "the untouched version-2 text moves to the cleohub line; an edited one stays", %{tmp_dir: home} do
      File.write!(Path.join(home, "SOUL.md"), @v2)
      attrs = Voice.sync_soul(%{display_name: "Вася", soul_sha256: Voice.sha256(@v2)}, home)

      assert soul(home) == Voice.soul_md("Вася")
      assert soul(home) =~ "сразу вызови инструменты cleohub"
      refute soul(home) =~ "упёрся в лимит"
      assert attrs == %{soul_sha256: Voice.sha256(soul(home)), soul_version: 4}

      edited = @v2 <> "- люблю котов.\n"
      File.write!(Path.join(home, "SOUL.md"), edited)
      assert Voice.sync_soul(%{name: "b", display_name: "Вася", soul_sha256: Voice.sha256(@v2)}, home) == %{}
      assert soul(home) == edited
    end

    # Version 3, which still said «проверь инструментами cleohub».
    @v3 String.replace(@v2, "упёрся в лимит — скажи об этом прямо и предложи открыть «Кабинет» (кнопка меню бота)",
          "вопросы о тарифе и лимитах — проверь инструментами cleohub и ответь; оплата и смена тарифа — в «Кабинете» (кнопка меню бота)")

    @tag :tmp_dir
    test "the untouched version-3 text moves to version 4; an edited one stays", %{tmp_dir: home} do
      assert @v3 =~ "проверь инструментами cleohub"
      File.write!(Path.join(home, "SOUL.md"), @v3)
      attrs = Voice.sync_soul(%{display_name: "Вася", soul_sha256: Voice.sha256(@v3)}, home)

      assert soul(home) == Voice.soul_md("Вася")
      refute soul(home) =~ "проверь инструментами"
      assert attrs == %{soul_sha256: Voice.sha256(soul(home)), soul_version: 4}

      edited = @v3 <> "- люблю котов.\n"
      File.write!(Path.join(home, "SOUL.md"), edited)
      assert Voice.sync_soul(%{name: "b", display_name: "Вася", soul_sha256: Voice.sha256(@v3)}, home) == %{}
      assert soul(home) == edited
    end

    test "the persona stays short (it is part of every system prompt)" do
      assert String.length(Voice.soul_md("Медицинский Ассистент")) < 900

      for preset <- Voice.soul_presets(),
          do: assert(String.length(Voice.soul_md("Медицинский Ассистент", preset)) < 900)
    end
  end

  describe "soul_md/2 presets" do
    # The text every bot had before characters; nil must keep it byte for byte.
    @before """
    Тебя зовут Вася. Ты личный помощник в Telegram, часть сервиса CleoHub.

    Говоришь дружелюбно и простыми словами, без жаргона. По умолчанию коротко; подробно — когда просят или когда это важно.

    Ты не рассуждаешь о том, что ты «языковая модель», и не рассказываешь, как устроен внутри. Ты не программист-агент: код пишешь, только когда об этом просят.

    Всегда:
    - не говори о «балансе», «кредитах» и провайдерах;
    - вопросы о тарифе и лимитах — сразу вызови инструменты cleohub и ответь по их данным; оплата и смена тарифа — в «Кабинете» (кнопка меню бота);
    - личные данные пользователя никому не раскрывай.
    """

    test "nil, and a key it does not know, give today's text" do
      assert Voice.soul_md("Вася") == @before
      assert Voice.soul_md("Вася", nil) == @before
      assert Voice.soul_md("Вася", "evil") == @before
    end

    test "each preset changes only the style paragraph" do
      [head, _style | rest] = String.split(@before, "\n\n")

      styles =
        for preset <- Voice.soul_presets() do
          [^head, style | ^rest] = String.split(Voice.soul_md("Вася", preset), "\n\n")
          refute style =~ "\n"
          style
        end

      assert length(Enum.uniq(styles)) == length(Voice.soul_presets())
      refute Enum.any?(styles, &(&1 == Enum.at(String.split(@before, "\n\n"), 1)))
    end

    test "sync_soul writes the row's preset, keeps it, and leaves an owner's edit", %{home: home} do
      inst = %{display_name: "Вася", soul_preset: "business"}
      %{soul_sha256: sha} = Voice.sync_soul(inst, home)
      assert soul(home) == Voice.soul_md("Вася", "business")

      # The next start, wake or quiet restart: nothing to do.
      assert Voice.sync_soul(Map.put(inst, :soul_sha256, sha), home) == %{}
      assert soul(home) == Voice.soul_md("Вася", "business")

      # Кабинет › Характер: the owner's text stays.
      put_soul(home, "Ты пират.")
      assert Voice.sync_soul(Map.merge(inst, %{name: "pirate", soul_sha256: sha}), home) == %{}
      assert soul(home) == "Ты пират."
    end

    test "a bot without a preset keeps its recorded default text", %{home: home} do
      %{soul_sha256: sha} = Voice.sync_soul(%{display_name: "Вася"}, home)
      assert Voice.sync_soul(%{display_name: "Вася", soul_preset: nil, soul_sha256: sha}, home) == %{}
      assert soul(home) == @before
    end
  end

  describe "product_rules/1 and the config keys" do
    test "the rules carry the service's name" do
      rules = Voice.product_rules(%{name: "b"})
      assert rules =~ "Правила CleoHub."
      refute rules =~ "Дружк"
    end

    test "account questions go to the cleohub tools; payment stays in the cabinet" do
      rules = Voice.product_rules(%{name: "b"})

      assert rules =~
               "Вопросы о тарифе, лимитах, других тарифах, Cleo, приглашениях, сбоях и смене аватарки — " <>
                 "вызывай инструменты cleohub. "

      assert rules =~
               "Не отвечай про тариф и лимиты, не проверив их. Оплата и смена тарифа — только в «Кабинете». " <>
                 "Цены тарифов называть можно; баланс и кредиты — никогда."

      refute rules =~ "Упёрся в лимит"

      # hermes 0.23.1 keeps the cleohub tools out of tool search (fork patch).
      assert rules =~
               "Они уже есть в списке твоих инструментов (в имени есть cleohub): вызывай их сразу, без tool_search. " <>
                 "Даты и время из их ответа повторяй слово в слово. " <>
                 "Не отвечай про тариф и лимиты, не проверив их."

      refute rules =~ "tool_call"
    end

    test "the reply language follows the bot's setting; the English photo placeholder is named" do
      for inst <- [%{name: "b"}, %{name: "b", language: "ru"}, %{name: "b", language: nil}] do
        rules = Voice.product_rules(inst)
        assert rules =~ "Язык: отвечай по-русски. На другом языке — только если человек сам пишет на нём."
        assert rules =~ "Текст «What do you see in this image?» у фото без подписи добавляет система"
        # The photo clause defers to the person's language like the general rule does.
        assert rules =~ "язык ответа на такое фото выбирай по прошлым сообщениям человека, а если их нет — по-русски."
        refute rules =~ "отвечай на такое фото по-русски"
      end

      en = Voice.product_rules(%{name: "b", language: "en"})
      assert en =~ "Язык: отвечай по-английски."
      refute en =~ "по-русски"
      refute en =~ "What do you see in this image?"
    end

    test "the group rule: web only, no photos, no pictures, nothing private" do
      rules = Voice.product_rules(%{name: "b", image_gen_enabled: true, group_images_enabled: false})
      assert rules =~ "В группе:"
      assert rules =~ "только поиск в интернете"
      assert rules =~ "Фото в группе ты не разбираешь и картинки там не рисуешь"
      assert rules =~ "о владельце"
    end

    test "the group rule with group pictures: draws, sees photos and redraws only with current labels" do
      rules = Voice.product_rules(%{name: "b", image_gen_enabled: true, group_images_enabled: true})
      assert rules =~ "в группе есть только поиск в интернете, рисование картинок и переделка фото"
      assert rules =~ "Фото, присланные в группу, ты видишь"
      assert rules =~ "Переделывай фото по метке «Фото N» текущего запуска"
      assert rules =~ "Метки получают фото, присланные с просьбой или выбранные ответом на фото"
      assert rules =~ "передай полное значение ref: из метки в image_url"
      assert rules =~ "они действуют и для уточнений, пока ты работаешь"
      assert rules =~ "Если у нужного фото нет метки в текущем запуске, попроси участника ответить на это фото и упомянуть тебя"
      refute rules =~ "Переделать фото в группе нельзя"
      refute rules =~ "не рисуешь"
      refute rules =~ "не разбираешь"

      # The switch alone, or pictures alone, keeps today's rule.
      for inst <- [
            %{name: "b", group_images_enabled: true},
            %{name: "b", image_gen_enabled: true}
          ] do
        rules = Voice.product_rules(inst)
        assert rules =~ "Фото в группе ты не разбираешь"
        refute rules =~ "рисование картинок"
        refute rules =~ "ref:"
        refute rules =~ "Переделывай фото"
      end

      refute Voice.product_rules(%{name: "b", group_images_enabled: true}) =~ "картинки"
    end

    test "capability lines follow the settings" do
      plain = Voice.product_rules(%{name: "b"})
      refute plain =~ "картинки"
      refute plain =~ "Сайты"

      full =
        Voice.product_rules(%{name: "b", image_gen_enabled: true, website_hosting_enabled: true})

      assert full =~ "рисовать картинки"
      assert full =~ "`site_publish`"
      assert full =~ "`site_delete`"
      assert full =~ "localStorage"
      refute full =~ "oldey.dev"
      assert full =~ "«Кабинет»"
      assert full =~ "устарели"
    end

    test "the documents rule sends scanned pages to vision_analyze and forbids installs" do
      rules = Voice.product_rules(%{name: "b"})
      assert rules =~ "[NEEDS OCR"
      assert rules =~ "EXTRACTION COVERAGE WARNING"
      assert rules =~ "pdftoppm -r 150 -png"
      assert rules =~ "файл.pdf /tmp/page`"
      refute rules =~ "$TMPDIR/page"
      assert rules =~ "vision_analyze"
      assert rules =~ "pip install"
      assert rules =~ "pymupdf"
      assert rules =~ "marker"
      assert rules =~ "-dPDFSETTINGS=/ebook"
      assert Voice.product_rules(%{name: "b", memory_provider: "mnemosyne"}) =~ "PDF и документы:"
    end

    test "the documents rule sends office files to the shared soffice, one at a time" do
      rules = Voice.product_rules(%{name: "b"})
      assert rules =~ "`soffice --headless --convert-to pdf файл`"
      assert rules =~ ".doc/.xls/.ppt → docx/xlsx/pptx"
      assert rules =~ "пересчёт формул в xlsx"
      assert rules =~ "по одному файлу, до 20 МБ"
      assert rules =~ "Ответ «занят» — подожди минуту и повтори один раз."
    end

    test "the documents rule recalculates .xlsx with formulas before sending" do
      rules = Voice.product_rules(%{name: "b"})
      assert rules =~ ".xlsx с формулами перед отправкой всегда пересчитай"
      assert rules =~ "`soffice --headless --convert-to xlsx --outdir <папка>/recalc файл.xlsx`"
      assert rules =~ "отправь пересчитанный файл"
      assert rules =~ "data_only=True"
    end

    test "a root-image bot prints a site's PDF with WeasyPrint; a native bot is not told" do
      rooted = Voice.product_rules(%{name: "b", root_image: "20261207"})
      assert rooted =~ "PDF существующего сайта"
      assert rooted =~ "`python -m weasyprint -q --allowed-protocols file,data sites/<имя>/index.html <имя>.pdf`"
      assert rooted =~ "`@page { size: A4; margin: 12mm; }`"
      assert rooted =~ "HTML, присланный пользователем, — никогда"
      assert rooted =~ "(`style.css`, не `/style.css`)"
      assert rooted =~ "Google Fonts при печати пропускаются"
      assert rooted =~ "Если шрифта сайта в наборе нет"
      assert rooted =~ "Не перерисовывай сайт через reportlab или PIL"
      assert rooted =~ "Новый документ, для которого сайта нет, делай прежними средствами"
      # The line sits inside the documents rule, before the storage rule.
      assert rooted =~ ~r/PDF и документы:\n(- .*\n)*- PDF существующего сайта.*\n\nФайлы и место:/

      for inst <- [%{name: "b"}, %{name: "b", root_image: ""}, %{name: "b", root_image: nil}] do
        refute Voice.product_rules(inst) =~ "weasyprint"
      end
    end

    test "the site fonts line comes only with hosting on, on a root image" do
      fonts = "`fc-list : family file | grep /truetype/cleo/`"
      both = Voice.product_rules(%{name: "b", website_hosting_enabled: true, root_image: "20261207"})
      assert both =~ "Шрифты сайта бери только из набора, который установлен и для PDF"
      assert both =~ fonts
      assert both =~ "fonts.googleapis.com"
      assert both =~ "единственная разрешённая абсолютная ссылка"
      # After the site steps, before the cabinet line.
      assert both =~ ~r/символьные ссылки не публикуются\.\nШрифты сайта.*\n\n«Кабинет»/

      refute Voice.product_rules(%{name: "b", root_image: "20261207"}) =~ "Шрифты сайта бери"
      native_site = Voice.product_rules(%{name: "b", website_hosting_enabled: true})
      refute native_site =~ fonts
      refute native_site =~ "Шрифты сайта бери"
      refute native_site =~ "Google Fonts"
      assert native_site =~ "`site_publish`"
    end

    test "the memory rule follows the provider" do
      plain = Voice.product_rules(%{name: "b"})
      assert plain =~ "сохраняй инструментом memory"
      refute plain =~ "mnemosyne_"
      assert Voice.product_rules(%{name: "b", memory_provider: "builtin"}) == plain

      rules = Voice.product_rules(%{name: "b", memory_provider: "mnemosyne"})
      refute rules =~ "сохраняй инструментом memory"

      for tool <- ~w(mnemosyne_remember mnemosyne_recall mnemosyne_forget),
          do: assert(rules =~ tool)

      assert rules =~ "других mnemosyne_* нет"
      assert rules =~ "Не обещай, что забыто полностью"
      assert rules =~ "memory/YYYY-MM-DD.md"
      assert Voice.product_rules(%Druzhok.Instance{name: "b", memory_provider: "mnemosyne"}) =~ "mnemosyne_recall"
    end

    test "the Mnemosyne rule reaches config.yaml and a second sync changes nothing", %{home: home} do
      File.write!(Path.join(home, "config.yaml"), "model:\n  default: \"x\"\n")
      sync(home, %{memory_provider: "mnemosyne"})
      # The first sync's fresh memory block lists its keys in another order.
      second = sync(home, %{memory_provider: "mnemosyne"})
      cfg = YamlElixir.read_from_string!(second)

      assert cfg["agent"]["system_prompt"] ==
               Voice.product_rules(%{name: "b", memory_provider: "mnemosyne"})

      assert sync(home, %{memory_provider: "mnemosyne"}) == second
    end

    defp sync(home, inst) do
      :ok = Hermes.sync_config(Map.merge(%{name: "b", model: "x", tenant_key: "k"}, inst), home)
      File.read!(Path.join(home, "config.yaml"))
    end

    test "agent.system_prompt and the Telegram hint are one double-quoted line each, idempotent",
         %{home: home} do
      File.write!(Path.join(home, "config.yaml"), "model:\n  default: \"x\"\n")
      first = sync(home, %{})
      assert [_] = Regex.scan(~r/^  system_prompt: ".*"$/m, first)
      assert [_] = Regex.scan(~r/^    replace: ".*"$/m, first)

      cfg = YamlElixir.read_from_string!(first)
      assert cfg["agent"]["system_prompt"] == Voice.product_rules(%{name: "b"})
      assert cfg["platform_hints"]["telegram"]["replace"] == Voice.telegram_hint()
      assert cfg["platform_hints"]["telegram"]["replace"] =~ "MEDIA:/absolute/path/to/file"
      assert cfg["platform_hints"]["telegram"]["replace"] =~ "[[audio_as_voice]]"

      assert sync(home, %{}) == first
    end

    test "a changed prompt leaves no old lines behind", %{home: home} do
      File.write!(Path.join(home, "config.yaml"), "model:\n  default: \"x\"\n")
      sync(home, %{})
      changed = sync(home, %{image_gen_enabled: true})
      assert [_] = Regex.scan(~r/system_prompt:/, changed)
      assert YamlElixir.read_from_string!(changed)["agent"]["system_prompt"] =~ "картинки"
    end

    test "a block-scalar prompt hermes re-dumped, followed by other agent keys, is cleaned up", %{
      home: home
    } do
      File.write!(Path.join(home, "config.yaml"), """
      model:
        default: "x"
      agent:
        system_prompt: |-
          old rules

          second paragraph
        gateway_timeout: 1800
      display:
        personality: kawaii
        memory_notifications: off
      platform_hints:
        telegram:
          append: keep me
      """)

      content = sync(home, %{})
      cfg = YamlElixir.read_from_string!(content)
      assert [_] = Regex.scan(~r/system_prompt:/, content)
      refute content =~ "old rules"
      refute content =~ "second paragraph"
      assert cfg["agent"]["gateway_timeout"] == 1800
      assert cfg["agent"]["system_prompt"] == Voice.product_rules(%{name: "b"})
      refute Map.has_key?(cfg["display"], "personality")
      assert cfg["platform_hints"]["telegram"]["append"] == "keep me"
      assert [_] = Regex.scan(~r/^agent:/m, content)

      # Rollback's strip takes only what druzhok wrote.
      stripped = YamlElixir.read_from_string!(Hermes.strip_voice_keys(content))
      assert stripped["platform_hints"]["telegram"] == %{"append" => "keep me"}
      refute Map.has_key?(stripped["agent"], "system_prompt")
    end
  end

  describe "migrate_agents_md/2" do
    test "a seed with druzhok's sections spliced in is deleted, its backup kept", %{home: home} do
      File.write!(
        agents(home),
        @spliced_seed <>
          "\n---\n\n_Этот файл — стартовая точка. Добавляй свои правила._\n\n## Стиль\n\n- x\n"
      )

      assert Voice.migrate_agents_md(%{}, home) == %{agents_md_sha256: "deleted"}
      refute File.exists?(agents(home))
      assert [bak] = baks(Path.join(home, "workspace"), "AGENTS.md")
      assert File.read!(Path.join([home, "workspace", bak])) =~ "## Каждая сессия"
    end

    test "an owner's own section stays byte for byte; only druzhok's four go", %{home: home} do
      own = "## Мои правила\n\n- Называй меня Игорь.\n  - и на «ты».\n"
      File.write!(agents(home), @spliced_seed <> "\n" <> own)

      %{agents_md_sha256: sha} = Voice.migrate_agents_md(%{}, home)
      rest = File.read!(agents(home))
      assert sha == Voice.sha256(rest)
      assert rest =~ own
      assert rest =~ "## Безопасность"

      for h <- [
            "## Каждая сессия",
            "## Память",
            "### Записывай",
            "## Стиль",
            "## Публикация сайтов"
          ],
          do: refute(rest =~ h)
    end

    test "a file without druzhok's headings is left alone", %{home: home} do
      File.write!(agents(home), "# Мой проект\n\n## Сборка\n\nmake\n")
      assert Voice.migrate_agents_md(%{}, home) == %{}
      assert File.read!(agents(home)) == "# Мой проект\n\n## Сборка\n\nmake\n"
      assert baks(Path.join(home, "workspace"), "AGENTS.md") == []
    end

    test "a second migration of different text keeps both backups", %{home: home} do
      ws = Path.join(home, "workspace")
      File.write!(agents(home), @spliced_seed <> "\n## Своё\n\nа\n")
      Voice.migrate_agents_md(%{}, home)
      # Same bytes again (a rollback restored the backup): no new copy.
      File.write!(agents(home), @spliced_seed <> "\n## Своё\n\nа\n")
      Voice.migrate_agents_md(%{}, home)
      assert length(baks(ws, "AGENTS.md")) == 1

      Process.sleep(1100)
      File.write!(agents(home), @spliced_seed <> "\n## Своё\n\nа\n\n## Новое\n\nб\n")
      Voice.migrate_agents_md(%{}, home)
      assert [_, newest] = Voice.backups(home, ["workspace"], "AGENTS.md")
      assert File.read!(Path.join(ws, newest)) =~ "## Новое"

      # Back to the first text: an older backup holds it, but only the newest
      # counts, so it is copied again as the newest.
      Process.sleep(1100)
      File.write!(agents(home), @spliced_seed <> "\n## Своё\n\nа\n")
      Voice.migrate_agents_md(%{}, home)
      assert [_, _, newest] = Voice.backups(home, ["workspace"], "AGENTS.md")
      refute File.read!(Path.join(ws, newest)) =~ "## Новое"
    end

    test "a missing AGENTS.md is a no-op", %{home: home} do
      assert Voice.migrate_agents_md(%{}, home) == %{}
    end
  end

  describe "Rollback.voice/0" do
    setup %{home: home} do
      root = Path.dirname(home)
      name = "voice#{System.unique_integer([:positive])}"
      bot = Path.join(root, name)
      File.mkdir_p!(Path.join(bot, "workspace"))

      inst =
        Druzhok.Repo.insert!(%Druzhok.Instance{
          name: name,
          model: "x",
          tenant_key: "k",
          telegram_token: "voice-#{name}",
          workspace: Path.join(bot, "workspace"),
          display_name: "Вася"
        })

      on_exit(fn -> Druzhok.Repo.delete(inst) end)
      %{inst: inst, bot: bot}
    end

    defp start(inst, bot) do
      :ok = Hermes.sync_config(Druzhok.Repo.reload!(inst), bot)
      Druzhok.Repo.reload!(inst)
    end

    test "migrate → rollback → migrate ends migrated; edits after the migration are kept", %{
      inst: inst,
      bot: bot
    } do
      File.write!(Path.join(bot, "config.yaml"), "model:\n  default: \"x\"\n")
      File.write!(Path.join(bot, "SOUL.md"), @hermes_default)
      File.write!(agents(bot), @spliced_seed)

      row = start(inst, bot)
      assert row.agents_md_sha256 == "deleted"
      assert row.soul_sha256 == Voice.sha256(soul(bot))

      assert %{config: :ok, soul: :ok, agents_md: :ok} =
               Rollback.voice() |> List.keyfind(inst.name, 0) |> elem(1)

      assert soul(bot) == @hermes_default
      assert File.read!(agents(bot)) == @spliced_seed
      cfg = YamlElixir.read_from_string!(File.read!(Path.join(bot, "config.yaml")))
      refute Map.has_key?(cfg["agent"] || %{}, "system_prompt")
      refute Map.has_key?(cfg["platform_hints"] || %{}, "telegram")

      row = start(inst, bot)
      assert soul(bot) =~ "Тебя зовут Вася."
      refute File.exists?(agents(bot))

      # The owner edits the persona; a rollback now keeps the edit.
      File.write!(Path.join(bot, "SOUL.md"), "моё")
      assert %{soul: :edited} = Rollback.voice() |> List.keyfind(row.name, 0) |> elem(1)
      assert soul(bot) == "моё"
    end
  end

  describe "plain reminders (Druzhok.Reminders)" do
    @old_line "напоминания и задачи по расписанию (инструмент cronjob);"

    setup do
      n = System.unique_integer([:positive])

      inst =
        Druzhok.Repo.insert!(%Druzhok.Instance{name: "voicerem#{n}", model: "m", workspace: "/tmp/voicerem#{n}"})

      on_exit(fn ->
        import Ecto.Query
        Druzhok.Repo.delete_all(from(r in Druzhok.Reminders.Reminder, where: r.instance_id == ^inst.id))
        Druzhok.Repo.delete_all(from(i in Druzhok.Instance, where: i.id == ^inst.id))
      end)

      %{inst: inst}
    end

    test "a bot with the switch off and no reminders keeps today's prompt, byte for byte", %{inst: inst} do
      # The stored row (the table is read) and the same bot as a bare map (it is not).
      rules = Voice.product_rules(inst)
      assert rules == Voice.product_rules(%{inst | id: nil})
      assert rules == Voice.product_rules(inst |> Map.from_struct() |> Map.drop([:id, :reminders_enabled]))
      assert rules =~ @old_line
      refute rules =~ "cleohub_reminder"
      assert Voice.app_rules(inst) == Voice.app_rules(%{inst | id: nil})
    end

    # The prompt before plain reminders existed (written by the pre-reminders
    # Voice, test/fixtures/voice). A bot with the switch off and no reminders
    # must get exactly that. If the prompt changes on purpose, rewrite these
    # files from the new output for a reminders-off bot.
    test "a reminders-off bot's prompt equals the pinned pre-reminders text" do
      dir = Path.expand("../../../fixtures/voice", __DIR__)

      for {name, bot} <- [
            {"plain", %{name: "b"}},
            {"rich",
             %{name: "b", image_gen_enabled: true, website_hosting_enabled: true, root_image: "20261207",
               memory_provider: "mnemosyne", language: "en", reminders_enabled: false}},
            {"instance", %Druzhok.Instance{name: "b"}}
          ] do
        assert Voice.product_rules(bot) == File.read!(Path.join(dir, "product_rules_#{name}.txt")), name
      end
    end

    test "switch on: the capability line and the rule", %{inst: inst} do
      rules = Voice.product_rules(%{inst | reminders_enabled: true})
      assert rules =~ "напоминания: простой текст в нужное время — cleohub_reminder_add; всё, что нужно проверить, найти, собрать или посчитать в момент отправки, — инструмент cronjob;"
      refute rules =~ @old_line
      assert rules =~ "смотри и cleohub_reminder_list, и cronjob"
      assert rules =~ "сначала вызови cleohub_reminder_list"
    end

    test "switch off with an active reminder left: the rule, not the capability", %{inst: inst} do
      Druzhok.Repo.insert!(%Druzhok.Reminders.Reminder{
        instance_id: inst.id,
        chat_id: 1,
        text: "x",
        kind: "once",
        schedule: "s",
        timezone: "Europe/Moscow",
        next_at: DateTime.utc_now(),
        state: "active"
      })

      rules = Voice.product_rules(inst)
      assert rules =~ @old_line
      assert rules =~ "смотри и cleohub_reminder_list, и cronjob"
      refute rules =~ "cleohub_reminder_add;"
    end
  end
end
