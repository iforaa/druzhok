defmodule Druzhok.GreetingTest do
  # async: false — app env (Telegram stub) and shared instance rows.
  use ExUnit.Case, async: false

  import Druzhok.BotFixtures
  alias Druzhok.{Greeting, Instance, Repo}
  alias Druzhok.Greeting.Poller

  @owner 456

  setup do
    tg = Bypass.open()
    Application.put_env(:druzhok, :telegram_api_base, "http://localhost:#{tg.port}")
    on_exit(fn -> Application.delete_env(:druzhok, :telegram_api_base) end)
    {:ok, sent} = Agent.start(fn -> [] end)
    on_exit(fn -> if Process.alive?(sent), do: Agent.stop(sent) end)
    {:ok, reply} = Agent.start(fn -> {200, ~s({"ok":true,"result":{"message_id":1}})} end)
    {:ok, buttons} = Agent.start(fn -> [] end)
    {:ok, button_reply} = Agent.start(fn -> {200, ~s({"ok":true,"result":true})} end)
    on_exit(fn -> if Process.alive?(button_reply), do: Agent.stop(button_reply) end)
    on_exit(fn -> if Process.alive?(buttons), do: Agent.stop(buttons) end)
    on_exit(fn -> if Process.alive?(reply), do: Agent.stop(reply) end)

    Bypass.stub(tg, "POST", "/:bot/:method", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      case List.last(conn.path_info) do
        "sendMessage" ->
          Agent.update(sent, &[Jason.decode!(body) | &1])
          {status, resp} = Agent.get(reply, & &1)
          Plug.Conn.resp(conn, status, resp)

        "setChatMenuButton" ->
          Agent.update(buttons, &(&1 ++ [Jason.decode!(body)]))
          {status, resp} = Agent.get(button_reply, & &1)
          Plug.Conn.resp(conn, status, resp)

        "getMe" ->
          Plug.Conn.resp(conn, 200, ~s({"ok":true,"result":{"first_name":"Тестер"}}))

        _ ->
          Plug.Conn.resp(conn, 200, ~s({"ok":true,"result":true}))
      end
    end)

    inst =
      relay_instance(%{
        telegram_token: "123:secret",
        owner_telegram_id: @owner,
        telegram_mode: "webhook",
        language: "ru",
        display_name: "Кузя",
        active: true,
        greeting_state: "new"
      })

    %{inst: inst, sent: sent, reply: reply, buttons: buttons, button_reply: button_reply}
  end

  defp reload(inst), do: Repo.get(Instance, inst.id)
  defp set(inst, attrs), do: inst |> reload() |> Ecto.Changeset.change(attrs) |> Repo.update!()
  defp sent(agent), do: agent |> Agent.get(& &1) |> Enum.reverse()

  defp msg(text, from \\ @owner, chat_type \\ "private"),
    do: %{
      "update_id" => System.unique_integer([:positive]),
      "message" => %{
        "message_id" => 1,
        "from" => %{"id" => from},
        "chat" => %{"id" => from, "type" => chat_type},
        "text" => text
      }
    }

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  defp created_ago(inst, seconds),
    do:
      set(inst, %{
        inserted_at: ago(seconds) |> DateTime.to_naive() |> NaiveDateTime.truncate(:second)
      })

  describe "the owner's first /start" do
    test "is answered by the welcome and stored nowhere", %{inst: inst, sent: sent} do
      assert Greeting.on_owner_update(inst, msg("/start")) == :drop

      assert [%{"chat_id" => @owner, "text" => text}] = sent(sent)
      assert text =~ "Привет! Я Кузя,"
      assert text =~ "Я много что умею — рассказать подробнее?"
      inst = reload(inst)
      assert inst.greeting_state == "sent"
      assert inst.greeted_at
      assert inst.greeting_start_at
      assert inst.greeting_reply_pending
    end

    test "with a deep-link parameter counts too", %{inst: inst, sent: sent} do
      assert Greeting.on_owner_update(inst, msg("/start welcome")) == :drop
      assert length(sent(sent)) == 1
    end

    test "a second /start goes to hermes as usual", %{inst: inst, sent: sent} do
      assert Greeting.on_owner_update(inst, msg("/start")) == :drop
      update = msg("/start")
      assert Greeting.on_owner_update(reload(inst), update) == {:store, update}
      assert length(sent(sent)) == 1
    end

    test "on a row not yet active: recorded as proof, stored nowhere, not sent", %{
      inst: inst,
      sent: sent
    } do
      inst = set(inst, %{active: false})
      assert Greeting.on_owner_update(inst, msg("/start")) == :drop
      inst = reload(inst)
      assert inst.greeting_state == "new"
      assert inst.greeting_start_at
      assert sent(sent) == []

      # Once active, the poller sends at once (no 45 s wait).
      set(inst, %{active: true})
      Poller.run(%{synced: %{}})
      assert length(sent(sent)) == 1
      assert reload(inst).greeting_state == "sent"
    end

    test "works on a bot created days ago", %{inst: inst, sent: sent} do
      created_ago(inst, 3 * 24 * 3600)
      assert Greeting.on_owner_update(reload(inst), msg("/start")) == :drop
      assert length(sent(sent)) == 1
    end
  end

  describe "updates that are not the owner's first /start" do
    test "the owner's first ordinary message: no welcome, ever", %{inst: inst, sent: sent} do
      update = msg("привет")
      assert Greeting.on_owner_update(inst, update) == {:store, update}
      inst = reload(inst)
      assert inst.greeting_state == "skipped"
      assert inst.greeting_owner_spoke_at

      assert {:store, _} = Greeting.on_owner_update(inst, msg("/start"))
      assert sent(sent) == []
    end

    test "someone else's /start and a group /start change nothing", %{inst: inst, sent: sent} do
      for update <- [msg("/start", 999), msg("/start", @owner, "group")] do
        assert Greeting.on_owner_update(inst, update) == {:store, update}
      end

      assert reload(inst).greeting_state == "new"
      assert sent(sent) == []
    end

    test "a row that is not a new bot is never greeted", %{inst: inst, sent: sent} do
      inst = set(inst, %{greeting_state: "skipped"})
      update = msg("/start")
      assert Greeting.on_owner_update(inst, update) == {:store, update}
      assert sent(sent) == []
    end

    test "the owner writing while the welcome is in flight forbids any later send", %{inst: inst} do
      assert Greeting.claim(inst.id)
      update = msg("алло?")
      assert Greeting.on_owner_update(reload(inst), update) == {:store, update}
      inst = reload(inst)
      assert inst.greeting_owner_spoke_at
      assert inst.greeting_state == "sending"

      # The send fails before reaching Telegram: back to "new", but no claim again.
      Repo.update!(Ecto.Changeset.change(inst, %{greeting_state: "new"}))
      refute Greeting.claim(inst.id)
    end
  end

  describe "sending" do
    test "a refusal (4xx) is final", %{inst: inst, reply: reply, sent: sent} do
      Agent.update(reply, fn _ ->
        {400, ~s({"ok":false,"error_code":400,"description":"Bad Request: chat not found"})}
      end)

      # With proof of Start, so a resend by the poller would show.
      set(inst, %{cabinet_menu_set: true})
      assert Greeting.claim(inst.id)
      Greeting.deliver(inst.id)
      assert reload(inst).greeting_state == "skipped"
      created_ago(inst, 60)
      Poller.run(%{synced: %{}})
      assert length(sent(sent)) == 1
    end

    test "a 429 goes back for the poller", %{inst: inst, reply: reply} do
      Agent.update(reply, fn _ ->
        {429, ~s({"ok":false,"error_code":429,"parameters":{"retry_after":1}})}
      end)

      assert Greeting.claim(inst.id)
      Greeting.deliver(inst.id)
      assert reload(inst).greeting_state == "new"
    end

    test "a 5xx may have been delivered: sent, no note, never again", %{
      inst: inst,
      reply: reply,
      sent: sent
    } do
      Agent.update(reply, fn _ -> {502, "bad gateway"} end)
      set(inst, %{cabinet_menu_set: true})
      created_ago(inst, 60)
      assert Greeting.claim(inst.id)
      Greeting.deliver(inst.id)
      inst = reload(inst)
      assert inst.greeting_state == "sent"
      refute inst.greeted_at
      refute inst.greeting_reply_pending
      Poller.run(%{synced: %{}})
      assert length(sent(sent)) == 1
    end

    test "a row no longer active goes back unsent", %{inst: inst, sent: sent} do
      assert Greeting.claim(inst.id)
      set(inst, %{active: false})
      Greeting.deliver(inst.id)
      assert reload(inst).greeting_state == "new"
      assert sent(sent) == []
    end

    test "two claimers: one wins", %{inst: inst} do
      results =
        1..5
        |> Task.async_stream(fn _ -> Greeting.claim(inst.id) end)
        |> Enum.map(fn {:ok, r} -> r end)

      assert Enum.count(results, & &1) == 1
    end

    test "the name falls back to the bot's Telegram name; English", %{inst: inst} do
      inst = set(inst, %{display_name: nil, language: "en"})
      assert Greeting.welcome(inst) =~ "Hi! I'm Тестер,"
    end
  end

  describe "the reply note" do
    setup %{inst: inst} do
      assert Greeting.on_owner_update(inst, msg("/start")) == :drop
      %{inst: reload(inst)}
    end

    test "goes in front of the owner's text and shifts entities by UTF-16 units", %{inst: inst} do
      update =
        put_in(msg("Почта 📬 и отчёт"), ["message", "entities"], [
          %{"type" => "bold", "offset" => 6, "length" => 2}
        ])

      assert {:store, noted, :reply_noted} = Greeting.on_owner_update(inst, update)
      text = noted["message"]["text"]

      assert String.starts_with?(
               text,
               "[Сервис, не владелец: ты уже поприветствовал владельца сообщением «Привет! Я Кузя,"
             )

      assert String.ends_with?(text, "\n\nПочта 📬 и отчёт")
      [entity] = noted["message"]["entities"]
      bin = :unicode.characters_to_binary(text, :utf8, {:utf16, :little})
      span = binary_part(bin, entity["offset"] * 2, entity["length"] * 2)
      assert :unicode.characters_to_binary(span, {:utf16, :little}, :utf8) == "📬"

      Greeting.reply_stored(inst)
      update = msg("ещё")
      assert Greeting.on_owner_update(reload(inst), update) == {:store, update}
    end

    test "a voice message gets it as a caption", %{inst: inst} do
      update = %{
        "update_id" => 9,
        "message" => %{
          "from" => %{"id" => @owner},
          "chat" => %{"id" => @owner, "type" => "private"},
          "voice" => %{"file_id" => "v"}
        }
      }

      assert {:store, noted, :reply_noted} = Greeting.on_owner_update(inst, update)
      assert noted["message"]["caption"] =~ "[Сервис, не владелец:"
    end

    test "a sticker is left alone; a command clears the note", %{inst: inst} do
      sticker = %{
        "update_id" => 9,
        "message" => %{
          "from" => %{"id" => @owner},
          "chat" => %{"id" => @owner, "type" => "private"},
          "sticker" => %{"file_id" => "s"}
        }
      }

      assert Greeting.on_owner_update(inst, sticker) == {:store, sticker}
      assert reload(inst).greeting_reply_pending

      update = msg("/new")
      assert Greeting.on_owner_update(inst, update) == {:store, update}
      refute reload(inst).greeting_reply_pending
    end

    test "is dropped by the poller 24 h after the welcome", %{inst: inst} do
      set(inst, %{greeted_at: ago(25 * 3600)})
      Poller.run(%{synced: %{}})
      refute reload(inst).greeting_reply_pending
    end
  end

  describe "the poller" do
    test "sends once the menu button proves Start, after 45 s, within 24 h", %{
      inst: inst,
      sent: sent
    } do
      set(inst, %{cabinet_menu_set: true})
      Poller.run(%{synced: %{}})
      assert sent(sent) == []

      created_ago(inst, 60)
      Poller.run(%{synced: %{}})
      assert length(sent(sent)) == 1
      Poller.run(%{synced: %{}})
      assert length(sent(sent)) == 1
    end

    test "never after 24 h, never once the owner spoke, never a polling bot", %{
      inst: inst,
      sent: sent
    } do
      set(inst, %{cabinet_menu_set: true})
      created_ago(inst, 25 * 3600)
      Poller.run(%{synced: %{}})

      created_ago(inst, 60)
      set(inst, %{telegram_mode: "polling"})
      Poller.run(%{synced: %{}})

      set(inst, %{telegram_mode: "webhook", greeting_owner_spoke_at: DateTime.utc_now()})
      Poller.run(%{synced: %{}})
      assert sent(sent) == []
    end

    test "a failed first send after a seen /start is retried within 24 h of it", %{
      inst: inst,
      sent: sent
    } do
      created_ago(inst, 3 * 24 * 3600)
      set(inst, %{greeting_start_at: ago(60)})
      Poller.run(%{synced: %{}})
      assert length(sent(sent)) == 1
    end

    test "a row stuck in sending counts as sent", %{inst: inst, sent: sent} do
      set(inst, %{
        greeting_state: "sending",
        greeting_claimed_at: ago(300),
        cabinet_menu_set: true
      })

      created_ago(inst, 600)
      Poller.run(%{synced: %{}})
      assert reload(inst).greeting_state == "sent"
      Poller.run(%{synced: %{}})
      assert sent(sent) == []
    end

    test "retries the menu button of a waiting bot at most once a minute", %{
      inst: inst,
      buttons: buttons,
      button_reply: button_reply
    } do
      stub = Druzhok.RuocStub.start()

      Bypass.stub(stub.bypass, "PUT", "/partner/accounts/:id/telegram", fn conn ->
        Druzhok.RuocStub.reply(conn, 200, %{
          "bot_id" => 123,
          "mini_app_url" => "https://oldey.dev/tg/?bot=123"
        })
      end)

      # Telegram's answer before the owner pressed Start: the bot stays waiting.
      Agent.update(button_reply, fn _ ->
        {400, ~s({"ok":false,"error_code":400,"description":"Bad Request: user not found"})}
      end)

      set(inst, %{ruoc_account_id: "acct-1"})
      start_supervised!(Druzhok.Cabinet)
      calls = fn -> :sys.get_state(Druzhok.Cabinet) && length(Agent.get(buttons, & &1)) end

      state = Poller.run(%{synced: %{}})
      assert calls.() == 1
      assert [%{"chat_id" => @owner}] = Agent.get(buttons, & &1)
      refute reload(inst).cabinet_menu_set

      state = Poller.run(state)
      assert calls.() == 1

      # A minute later it is tried again, and once accepted the poller stops.
      Agent.update(button_reply, fn _ -> {200, ~s({"ok":true,"result":true})} end)
      state = Poller.run(%{state | synced: Map.update!(state.synced, inst.id, &(&1 - 61_000))})
      assert calls.() == 2
      assert reload(inst).cabinet_menu_set

      Poller.run(%{state | synced: %{}})
      assert calls.() == 2
    end
  end

  test "the column default keeps every row the new code did not create out" do
    # As an older release inserts: without the greeting fields, so the column defaults decide.
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
    name = "g#{System.unique_integer([:positive])}"

    {1, _} =
      Repo.insert_all("instances", [
        %{name: name, model: "m", workspace: "/tmp/g", inserted_at: now, updated_at: now}
      ])

    row = Repo.get_by!(Instance, name: name)
    assert row.greeting_reply_pending == false

    on_exit(fn -> Repo.delete(row) end)
    assert Repo.get(Instance, row.id).greeting_state == "skipped"
  end
end
