defmodule Druzhok.RemindersTest do
  @moduledoc "Plain reminders: the add tool and its refusals, list/cancel, exposure, and the sender (scale-bots step 3)."
  # async: false: app env (Telegram base), a :global lock and shared instance rows.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  require Logger
  import Ecto.Query
  alias Druzhok.{Cleohub, Instance, Reminders, Repo}
  alias Druzhok.Reminders.Reminder
  alias Druzhok.RemindersTest.SlowArgs

  @token "123:abc"
  @owner 456
  @fallback "используй инструмент cronjob для этого напоминания."
  @fixed {:ok, 200, %{"verdict" => "fixed", "p_fixed" => 0.97}}

  setup do
    tg = telegram_stub()
    n = System.unique_integer([:positive])

    inst =
      Repo.insert!(%Instance{
        name: "rem#{n}",
        model: "m",
        workspace: "/tmp/rem#{n}/workspace",
        telegram_token: @token,
        owner_telegram_id: @owner,
        ruoc_api_key: "ruoc_key_rem#{n}",
        timezone: "Europe/Moscow",
        reminders_enabled: true,
        active: true
      })

    on_exit(fn ->
      for k <- [:reminder_deadline_ms], do: Application.delete_env(:druzhok, k)
      Repo.delete_all(from(r in Reminder, where: r.instance_id == ^inst.id))
      Repo.delete_all(from(i in Instance, where: i.id == ^inst.id))
    end)

    %{inst: inst, tg: tg}
  end

  # Telegram on Bypass: sendMessage answers from a queue (default ok), every
  # call recorded with its decoded params.
  defp telegram_stub do
    bypass = Bypass.open()
    {:ok, agent} = Agent.start(fn -> %{calls: [], replies: []} end)
    prev = Application.get_env(:druzhok, :telegram_api_base)
    Application.put_env(:druzhok, :telegram_api_base, "http://localhost:#{bypass.port}")

    on_exit(fn ->
      Agent.stop(agent)

      if prev,
        do: Application.put_env(:druzhok, :telegram_api_base, prev),
        else: Application.delete_env(:druzhok, :telegram_api_base)
    end)

    Bypass.stub(bypass, "POST", "/:bot/sendMessage", fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)

      reply =
        Agent.get_and_update(agent, fn s ->
          {r, rest} = List.pop_at(s.replies, 0)
          {r, %{s | calls: s.calls ++ [Jason.decode!(raw)], replies: rest}}
        end)

      case reply do
        nil -> Plug.Conn.resp(conn, 200, ~s({"ok":true,"result":{"message_id":1}}))
        {status, body} -> Plug.Conn.resp(conn, status, body)
      end
    end)

    %{bypass: bypass, agent: agent}
  end

  defp sends(%{agent: a}), do: Agent.get(a, & &1.calls)

  defp reply_next(%{agent: a}, status, body),
    do: Agent.update(a, &%{&1 | replies: &1.replies ++ [{status, body}]})

  defp origin(over \\ %{}) do
    Map.merge(
      %{
        "platform" => "telegram",
        "chat_id" => "#{@owner}",
        "chat_type" => "dm",
        "thread_id" => "",
        "user_id" => "#{@owner}"
      },
      over
    )
  end

  defp args(over \\ %{}) do
    Map.merge(
      %{
        "text" => "Позвонить маме",
        "user_request" => "напомни завтра в 9 позвонить маме",
        "at" => at_ahead(86_400),
        "_origin" => origin(),
        "_turn_text" => "напомни завтра в 9 позвонить маме"
      },
      over
    )
  end

  defp at_ahead(s),
    do:
      DateTime.utc_now()
      |> DateTime.add(s, :second)
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

  defp add(inst, a \\ args(), opts \\ []) do
    Reminders.add(inst, a, Keyword.put_new(opts, :classify, fn _, _ -> @fixed end))
  end

  defp count(inst),
    do: Repo.aggregate(from(r in Reminder, where: r.instance_id == ^inst.id), :count)

  defp row(attrs) do
    now = DateTime.utc_now()

    Repo.insert!(
      struct(
        Reminder,
        Map.merge(
          %{
            chat_id: @owner,
            text: "Выпить таблетку",
            kind: "once",
            schedule: "2026-12-15T09:00:00+03:00",
            timezone: "Europe/Moscow",
            next_at: DateTime.add(now, -30, :second),
            state: "active"
          },
          attrs
        )
      )
    )
  end

  defp reload(r), do: Repo.get!(Reminder, r.id)

  defp flush_queries do
    receive do
      {:query, _} -> flush_queries()
    after
      0 -> :ok
    end
  end

  # --- add -------------------------------------------------------------------

  describe "add" do
    test "stores the row and answers with the id, the next time in the bot's zone and the text",
         %{inst: inst} do
      assert {:ok, text, structured} = add(inst, args(%{"at" => "2027-03-01T09:00"}))
      [r] = Repo.all(from(r in Reminder, where: r.instance_id == ^inst.id))
      assert text =~ "Напоминание ##{r.id} поставлено"
      assert text =~ "1 марта 2027, 09:00 (МСК)"
      assert text =~ "«⏰ Позвонить маме»"
      assert structured.id == r.id

      assert {r.kind, r.chat_id, r.thread_id, r.timezone, r.state} ==
               {"once", @owner, nil, "Europe/Moscow", "active"}

      assert r.next_at == ~U[2027-03-01 06:00:00.000000Z]
    end

    test "recurring, with times and a topic", %{inst: inst} do
      a =
        args(%{
          "every" => "Daily 9:00",
          "times" => 3,
          "_origin" => origin(%{"thread_id" => "77"})
        })
        |> Map.delete("at")

      assert {:ok, text, _} = add(inst, a)
      assert text =~ "каждый день в 09:00, всего 3 раз"
      [r] = Repo.all(from(r in Reminder, where: r.instance_id == ^inst.id))
      assert {r.kind, r.schedule, r.times_left, r.thread_id} == {"every", "daily 09:00", 3, "77"}
    end

    test "every refusal says why and sends the bot to cronjob, and stores nothing", %{inst: inst} do
      off = %{inst | reminders_enabled: false}
      no_owner = %{inst | owner_telegram_id: nil}

      cases = [
        {off, args(), "выключены"},
        {no_owner, args(), "нет владельца"},
        {inst, Map.delete(args(), "_origin"), "из какого чата"},
        {inst, args(%{"_origin" => "telegram"}), "из какого чата"},
        {inst, args(%{"_origin" => origin(%{"platform" => "app"})}), "не Telegram"},
        {inst, args(%{"_origin" => origin(%{"chat_type" => "group"})}), "не личный чат"},
        {inst, args(%{"_origin" => origin(%{"chat_type" => "private"})}), "не личный чат"},
        {inst, args(%{"_origin" => origin(%{"chat_id" => "999"})}), "не личный чат"},
        {inst, args(%{"_origin" => origin(%{"chat_id" => ""})}), "не личный чат"},
        {inst, args(%{"_origin" => origin(%{"thread_id" => "x1"})}), "тема"},
        {inst, args(%{"user_request" => "  "}), "user_request"},
        {inst, Map.delete(args(), "user_request"), "user_request"},
        {inst, args(%{"text" => ""}), "нет текста"},
        {inst, args(%{"text" => String.duplicate("я", 1001)}), "1000"},
        {inst, args(%{"user_request" => String.duplicate("я", 4001)}), "4000"},
        {inst, args(%{"_turn_text" => String.duplicate("я", 8001)}), "8000"},
        {inst, args(%{"text" => "Тут https://example.com"}), "ссылка"},
        {inst, args(%{"user_request" => "каждое утро узнавай погоду"}), "в момент отправки"},
        {inst, args(%{"_turn_text" => "и проверь почту"}), "в момент отправки"},
        {inst, args(%{"at" => "завтра"}), "ISO 8601"},
        {inst, args(%{"at" => at_ahead(-60)}), "прошло"},
        {inst, args(%{"at" => at_ahead(30)}), "меньше чем через минуту"},
        {inst, args(%{"times" => 2}), "только для повторяющихся"},
        {inst, args(%{"every" => "daily 9:00"}), "только один"},
        {inst, Map.delete(args(), "at"), "нет времени"},
        {inst, args(%{"every" => "every 30 minutes"}) |> Map.delete("at"), "every не по формату"}
      ]

      for {i, a, why} <- cases do
        capture_log(fn ->
          assert {:error, text} = add(i, a)
          assert text =~ why, "#{why}: #{text}"
          assert String.ends_with?(text, " — " <> @fallback), text
        end)
      end

      assert count(inst) == 0
    end

    test "the gate: task, errors and timeouts refuse; nothing is stored", %{inst: inst} do
      for {fun, why} <- [
            {fn _, _ -> {:ok, 200, %{"verdict" => "task", "p_fixed" => 0.2}} end, "задача"},
            {fn _, _ -> {:ok, 502, %{}} end, "проверка не ответила"},
            {fn _, _ -> {:ok, 429, %{}} end, "проверка не ответила"},
            {fn _, _ -> {:ok, 200, "fixed"} end, "проверка не ответила"},
            {fn _, _ -> {:error, {:transport, %Mint.TransportError{reason: :econnrefused}}} end,
             "проверка не ответила"}
          ] do
        capture_log(fn ->
          assert {:error, text} = add(inst, args(), classify: fun)
          assert text =~ why
          assert String.ends_with?(text, @fallback)
        end)
      end

      assert count(inst) == 0
    end

    test "the gateway is called with the three fields, the turn text included", %{inst: inst} do
      me = self()
      fun = fn body, timeout -> send(me, {:body, body, timeout}) && @fixed end
      a = args(%{"_turn_text" => "в 9"})
      assert {:ok, _, _} = add(inst, a, classify: fun)

      assert_received {:body,
                       %{
                         text: "Позвонить маме",
                         user_request: "напомни завтра в 9 позвонить маме",
                         turn_text: "в 9"
                       }, timeout}

      assert timeout <= 5_000
    end

    test "a missing _turn_text is fine", %{inst: inst} do
      assert {:ok, _, _} = add(inst, Map.delete(args(), "_turn_text"))
    end

    test "the switch read again after the gate: turned off meanwhile, nothing stored", %{
      inst: inst
    } do
      fun = fn _, _ ->
        Repo.update_all(from(i in Instance, where: i.id == ^inst.id),
          set: [reminders_enabled: false]
        )

        @fixed
      end

      assert {:error, text} = capture_log_result(fn -> add(inst, args(), classify: fun) end)
      assert text =~ "выключены"
      assert count(inst) == 0
    end

    test "the owner changed while the gate ran: refused, nothing stored", %{inst: inst} do
      fun = fn _, _ ->
        Repo.update_all(from(i in Instance, where: i.id == ^inst.id),
          set: [owner_telegram_id: 999]
        )

        @fixed
      end

      assert {:error, text} = capture_log_result(fn -> add(inst, args(), classify: fun) end)
      assert text =~ "владелец бота сменился"
      assert text =~ @fallback
      assert count(inst) == 0
    end

    test "a crash inside add is a refusal with the fallback", %{inst: inst} do
      log =
        capture_log(fn ->
          assert {:error, text} = add(inst, args(), started_ms: "not a number")
          send(self(), {:t, text})
        end)

      assert_received {:t, text}
      assert text =~ "внутренняя ошибка"
      assert String.ends_with?(text, @fallback)
      assert log =~ "add crashed"
      refute log =~ "Позвонить"
      assert count(inst) == 0
    end

    test "at most 50 active", %{inst: inst} do
      for _ <- 1..50,
          do:
            row(%{instance_id: inst.id, next_at: DateTime.add(DateTime.utc_now(), 3600, :second)})

      assert {:error, text} = capture_log_result(fn -> add(inst) end)
      assert text =~ "50 активных"
      assert count(inst) == 50
    end

    test "a retry within 10 minutes returns the same row; anything different makes a new one", %{
      inst: inst
    } do
      a = args()
      assert {:ok, _, %{id: id}} = add(inst, a)
      assert {:ok, text, %{id: ^id}} = add(inst, a)
      assert text =~ "##{id}"
      assert count(inst) == 1

      assert {:ok, _, %{id: id2}} = add(inst, args(%{"text" => "Позвонить папе"}))
      assert id2 != id
      assert {:ok, _, %{id: id3}} = add(inst, args(%{"_origin" => origin(%{"thread_id" => "5"})}))
      assert id3 not in [id, id2]

      # Older than 10 minutes: a new row.
      old = DateTime.add(DateTime.utc_now(), -601, :second)
      Repo.update_all(from(r in Reminder, where: r.id == ^id), set: [created_at: old])
      assert {:ok, _, %{id: id4}} = add(inst, a)
      assert id4 not in [id, id2, id3]

      # Recurring: times is part of it.
      e = args(%{"every" => "daily 10:00"}) |> Map.delete("at")
      assert {:ok, _, %{id: e1}} = add(inst, e)
      assert {:ok, _, %{id: ^e1}} = add(inst, e)
      assert {:ok, _, %{id: e2}} = add(inst, Map.put(e, "times", 2))
      assert e2 != e1
    end

    test "a retry of a one-shot now under a minute ahead returns the row it made", %{inst: inst} do
      at = DateTime.utc_now() |> DateTime.add(30, :second) |> DateTime.truncate(:second)
      local = at |> DateTime.shift_zone!("Europe/Moscow") |> DateTime.to_iso8601()

      r =
        row(%{
          instance_id: inst.id,
          text: "Позвонить маме",
          schedule: local,
          next_at: %{at | microsecond: {0, 6}}
        })

      assert {:ok, _, %{id: id}} = add(inst, args(%{"at" => DateTime.to_iso8601(at)}))
      assert id == r.id
      assert count(inst) == 1

      # Without such a row the same time is still refused.
      assert {:error, text} =
               capture_log_result(fn ->
                 add(inst, args(%{"text" => "Другое", "at" => DateTime.to_iso8601(at)}))
               end)

      assert text =~ "меньше чем через минуту"
    end

    test "nothing is stored once 20 s passed since the request came in", %{inst: inst} do
      late = System.monotonic_time(:millisecond) - 20_001
      assert {:error, text} = capture_log_result(fn -> add(inst, args(), started_ms: late) end)
      assert text =~ "не успел"
      assert count(inst) == 0

      # A gate still running at the deadline: refused, nothing stored after it.
      Application.put_env(:druzhok, :reminder_deadline_ms, 200)
      slow = fn _, _ -> Process.sleep(400) && @fixed end
      assert {:error, _} = capture_log_result(fn -> add(inst, args(), classify: slow) end)
      Process.sleep(300)
      assert count(inst) == 0
    end

    test "add waits for the bot's lock, and gives up at the deadline", %{inst: inst} do
      Application.put_env(:druzhok, :reminder_deadline_ms, 300)
      me = self()

      holder =
        spawn(fn ->
          :global.set_lock({{Druzhok.Reminders, inst.id}, self()}, [node()], 0)
          send(me, :held)
          Process.sleep(:infinity)
        end)

      assert_receive :held
      assert {:error, text} = capture_log_result(fn -> add(inst) end)
      assert text =~ "не успел"
      Process.exit(holder, :kill)
      Process.sleep(50)
      assert {:ok, _, _} = add(inst)
    end

    test "list waits for an add of the same bot that is still running", %{inst: inst} do
      me = self()

      slow = fn _, _ ->
        send(me, :in_gate)
        Process.sleep(300)
        @fixed
      end

      adding = Task.async(fn -> add(inst, args(), classify: slow) end)
      assert_receive :in_gate
      assert {:ok, text, %{active: [item]}} = Reminders.list_tool(inst, origin())
      assert text =~ "Позвонить маме"
      assert {:ok, _, %{id: id}} = Task.await(adding)
      assert item.id == id
    end
  end

  defp capture_log_result(fun) do
    me = self()
    capture_log(fn -> send(me, {:result, fun.()}) end)
    assert_received {:result, result}
    result
  end

  # --- full path through the gateway stub -------------------------------------

  test "the real gateway call: fixed stores, a 502 refuses", %{inst: inst} do
    stub = Druzhok.RuocStub.start(routes: false)

    Bypass.expect_once(stub.bypass, "POST", "/partner/classify/reminder", fn conn ->
      Plug.Conn.resp(
        conn,
        200,
        ~s({"verdict":"fixed","p_fixed":0.93,"model":"typesafe/jev-1.14"})
      )
    end)

    assert {:ok, _, _} = Reminders.add(inst, args())

    Bypass.expect_once(stub.bypass, "POST", "/partner/classify/reminder", fn conn ->
      Plug.Conn.resp(
        conn,
        502,
        ~s({"error":{"type":"classifier_unavailable","message":"timeout"}})
      )
    end)

    assert {:error, text} =
             capture_log_result(fn -> Reminders.add(inst, args(%{"text" => "Другое"})) end)

    assert text =~ @fallback
    assert count(inst) == 1
  end

  # --- list / cancel -----------------------------------------------------------

  describe "list and cancel" do
    test "list shows active, failed with the reason, and the last sent", %{inst: inst} do
      a = row(%{instance_id: inst.id, next_at: ~U[2027-01-10 06:00:00.000000Z], text: "Активное"})

      f =
        row(%{
          instance_id: inst.id,
          state: "failed",
          last_error: "Telegram отказал (403)",
          text: "Упавшее"
        })

      s =
        row(%{
          instance_id: inst.id,
          state: "done",
          last_sent_at: ~U[2026-12-14 06:00:00.000000Z],
          sent_count: 1,
          text: "Отправленное"
        })

      _c = row(%{instance_id: inst.id, state: "canceled", text: "Отменённое"})

      assert {:ok, text, structured} = Reminders.list_tool(inst, origin())
      assert text =~ "##{a.id}"
      assert text =~ "10 января 2027, 09:00 (МСК)"
      assert text =~ "Telegram отказал (403)"
      assert text =~ "«Отправленное»"
      refute text =~ "Отменённое"
      assert text =~ "cronjob"
      assert [%{id: aid}] = structured.active
      assert aid == a.id
      assert [%{id: fid}] = structured.failed
      assert fid == f.id
      assert [%{id: sid}] = structured.sent
      assert sid == s.id
    end

    test "empty list", %{inst: inst} do
      assert {:ok, "Активных простых напоминаний нет." <> _, %{active: []}} =
               Reminders.list_tool(inst, origin())
    end

    test "cancel by id, as an integer or «#N»; not another bot's", %{inst: inst} do
      r = row(%{instance_id: inst.id})
      r2 = row(%{instance_id: inst.id})
      assert {:ok, _, %{canceled: true}} = Reminders.cancel_tool(inst, r.id, origin())
      assert reload(r).state == "canceled"
      assert {:error, _} = Reminders.cancel_tool(inst, r.id, origin())
      assert {:ok, _, _} = Reminders.cancel_tool(inst, "##{r2.id}", origin())
      assert {:error, "Нужен номер" <> _} = Reminders.cancel_tool(inst, nil, origin())

      other =
        Repo.insert!(%Instance{
          name: "remother#{System.unique_integer([:positive])}",
          model: "m",
          workspace: "/tmp/x"
        })

      on_exit(fn -> Repo.delete_all(from(i in Instance, where: i.id == ^other.id)) end)
      theirs = row(%{instance_id: other.id})
      assert {:error, _} = Reminders.cancel_tool(inst, theirs.id, origin())
      assert reload(theirs).state == "active"
    end

    test "cancel_all for a bot or all", %{inst: inst} do
      row(%{instance_id: inst.id})
      row(%{instance_id: inst.id, state: "done"})
      assert Reminders.cancel_all(inst.id) == 1
      assert Reminders.active(inst.id) == 0
    end
  end

  # --- exposure ---------------------------------------------------------------

  describe "exposure" do
    test "switch on: add, list and cancel; off with none active: nothing; off with one: list and cancel",
         %{inst: inst} do
      names = fn i -> Enum.map(Reminders.tools(i), & &1.name) end

      assert names.(inst) ==
               ~w(cleohub_reminder_add cleohub_reminder_list cleohub_reminder_cancel)

      off = %{inst | reminders_enabled: false}
      assert names.(off) == []
      refute Reminders.exposed?(off)

      row(%{instance_id: inst.id})
      assert names.(off) == ~w(cleohub_reminder_list cleohub_reminder_cancel)
      assert Reminders.exposed?(off)
    end

    test "Cleohub.tools/1 per bot; tool?/1 global", %{inst: inst} do
      base =
        ~w(cleohub_account cleohub_plans cleohub_help cleohub_notices cleohub_invite cleohub_storage
                cleohub_set_avatar cleohub_music_models cleohub_make_music)

      off = %{inst | reminders_enabled: false}
      assert Enum.map(Cleohub.tools(off), & &1.name) == base

      assert Enum.map(Cleohub.tools(inst), & &1.name) ==
               base ++ ~w(cleohub_reminder_add cleohub_reminder_list cleohub_reminder_cancel)

      for name <- ~w(cleohub_reminder_add cleohub_reminder_list cleohub_reminder_cancel),
          do: assert(Cleohub.tool?(name))

      for t <- Reminders.all_tools() do
        assert %{type: "object", properties: %{}, required: required} = t.inputSchema
        assert is_list(required)
        assert t.description =~ "cronjob"
      end
    end

    test "a call to add while the switch is off is the fallback refusal", %{inst: inst} do
      off = %{inst | reminders_enabled: false}

      assert {:error, text} =
               capture_log_result(fn -> Cleohub.call(off, "cleohub_reminder_add", args()) end)

      assert text =~ "выключены"
      assert text =~ @fallback
    end

    test "other tools never see _origin or _turn_text", %{inst: inst} do
      Druzhok.Settings.set("cleohub_notice", "")

      assert {:ok, _, _} =
               Cleohub.call(inst, "cleohub_notices", %{"_origin" => origin(), "_turn_text" => "x"})

      # A tool that reads its arguments still gets them, minus the two keys.
      assert {:error, "Опишите" <> _} =
               Cleohub.call(%{inst | owner_telegram_id: @owner}, "cleohub_set_avatar", %{
                 "_origin" => origin()
               })
    end
  end

  # --- sending ----------------------------------------------------------------

  describe "send_due" do
    test "a due one-shot is sent once with the bot's token, then done", %{inst: inst, tg: tg} do
      r = row(%{instance_id: inst.id})
      Reminders.send_due()
      assert [%{"chat_id" => @owner, "text" => "⏰ Выпить таблетку"} = params] = sends(tg)
      refute Map.has_key?(params, "message_thread_id")
      r = reload(r)
      assert {r.state, r.sent_count, r.claimed_at, r.due_at} == {"done", 1, nil, nil}
      assert r.last_sent_at
      Reminders.send_due()
      assert length(sends(tg)) == 1
    end

    test "the topic is kept", %{inst: inst, tg: tg} do
      row(%{instance_id: inst.id, thread_id: "77"})
      Reminders.send_due()
      assert [%{"message_thread_id" => 77}] = sends(tg)
    end

    test "not yet due, a stopped bot and a bot being deleted: nothing sent, the row waits", %{
      inst: inst,
      tg: tg
    } do
      future =
        row(%{instance_id: inst.id, next_at: DateTime.add(DateTime.utc_now(), 600, :second)})

      due = row(%{instance_id: inst.id})

      Repo.update_all(from(i in Instance, where: i.id == ^inst.id), set: [active: false])
      Reminders.send_due()

      Repo.update_all(from(i in Instance, where: i.id == ^inst.id),
        set: [active: true, delete_requested: true]
      )

      Reminders.send_due()
      assert sends(tg) == []
      assert reload(due).state == "active"
      assert reload(due).claimed_at == nil

      # Asleep is still active: sent without a wake.
      Repo.update_all(from(i in Instance, where: i.id == ^inst.id),
        set: [delete_requested: false, sleeping: true]
      )

      Reminders.send_due()
      assert length(sends(tg)) == 1
      assert reload(future).state == "active"
      assert Repo.get!(Instance, inst.id).sleeping
    end

    test "recurring: next occurrence after a send, done after its times", %{inst: inst, tg: tg} do
      now = ~U[2026-12-14 06:00:30.000000Z]

      r =
        row(%{
          instance_id: inst.id,
          kind: "every",
          schedule: "daily 09:00",
          next_at: ~U[2026-12-14 06:00:00.000000Z],
          times_left: 2
        })

      Reminders.send_due(now)
      r = reload(r)

      assert {r.state, r.sent_count, r.times_left, r.next_at} ==
               {"active", 1, 1, ~U[2026-12-15 06:00:00.000000Z]}

      Reminders.send_due(~U[2026-12-15 06:00:10.000000Z])
      r = reload(r)
      assert {r.state, r.sent_count, r.times_left} == {"done", 2, 0}
      assert length(sends(tg)) == 2
    end

    test "429: nothing was sent, retried after retry_after; after 5 tries a one-shot fails", %{
      inst: inst,
      tg: tg
    } do
      r = row(%{instance_id: inst.id})

      body =
        ~s({"ok":false,"error_code":429,"description":"Too Many Requests","parameters":{"retry_after":7}})

      for _ <- 1..5, do: reply_next(tg, 429, body)

      now = DateTime.utc_now()
      capture_log(fn -> Reminders.send_due(now) end)
      r1 = reload(r)
      assert {r1.state, r1.tries, r1.claimed_at} == {"active", 1, nil}
      assert DateTime.diff(r1.next_at, now) == 7
      assert r1.due_at == r.next_at

      capture_log(fn ->
        for k <- 1..4, do: Reminders.send_due(DateTime.add(now, k * 10, :second))
      end)

      r5 = reload(r)
      assert {r5.state, r5.tries} == {"failed", 0}
      assert r5.last_error =~ "5 раз"
      assert length(sends(tg)) == 5
    end

    test "a retry delay counts from that row's own send, not the pass's start", %{
      inst: inst,
      tg: tg
    } do
      r = row(%{instance_id: inst.id})

      Bypass.stub(tg.bypass, "POST", "/:bot/sendMessage", fn conn ->
        Process.sleep(400)

        Plug.Conn.resp(
          conn,
          429,
          ~s({"ok":false,"error_code":429,"parameters":{"retry_after":7}})
        )
      end)

      now = DateTime.utc_now()
      capture_log(fn -> Reminders.send_due(now) end)
      assert DateTime.diff(reload(r).next_at, now, :millisecond) >= 7_400
    end

    test "rows whose claims fail never make a full pass", %{inst: inst, tg: tg} do
      now = DateTime.utc_now() |> DateTime.add(-30, :second) |> Map.put(:microsecond, {0, 6})

      rows =
        for _ <- 1..201,
            do: %{
              instance_id: inst.id,
              chat_id: @owner,
              text: "x",
              kind: "once",
              schedule: "s",
              timezone: "Europe/Moscow",
              next_at: now,
              state: "active",
              tries: 0,
              fail_streak: 0,
              sent_count: 0,
              created_at: now,
              updated_at: now
            }

      Repo.insert_all(Reminder, rows)

      # Every claim loses: SQLite skips the update, as a lost race would.
      Repo.query!("""
      CREATE TRIGGER reminders_test_lose_claim BEFORE UPDATE OF claimed_at ON reminders
      WHEN NEW.claimed_at IS NOT NULL BEGIN SELECT RAISE(IGNORE); END
      """)

      on_exit(fn -> Repo.query!("DROP TRIGGER IF EXISTS reminders_test_lose_claim") end)

      assert Reminders.send_due() == 0
      assert sends(tg) == []
    end

    test "a pass that takes a whole batch says :full", %{inst: inst} do
      Application.put_env(:druzhok, :reminders_batch, 2)
      on_exit(fn -> Application.delete_env(:druzhok, :reminders_batch) end)
      for _ <- 1..3, do: row(%{instance_id: inst.id})
      assert Reminders.send_due() == :full
      assert Reminders.send_due() == 1
      assert Reminders.send_due() == 0
    end

    test "429 without retry_after waits 60 s; a recurring row moves on after 5 tries", %{
      inst: inst,
      tg: tg
    } do
      r =
        row(%{
          instance_id: inst.id,
          kind: "every",
          schedule: "every 1 hours",
          next_at: ~U[2026-12-14 06:00:00.000000Z]
        })

      for _ <- 1..5, do: reply_next(tg, 429, ~s({"ok":false,"error_code":429}))
      now = ~U[2026-12-14 06:00:05.000000Z]
      capture_log(fn -> Reminders.send_due(now) end)
      assert DateTime.diff(reload(r).next_at, now) == 60

      capture_log(fn ->
        for k <- 1..4, do: Reminders.send_due(DateTime.add(now, k * 61, :second))
      end)

      r = reload(r)

      assert {r.state, r.tries, r.sent_count, r.next_at} ==
               {"active", 0, 0, ~U[2026-12-14 07:00:00.000000Z]}

      assert r.last_error =~ "429"
    end

    test "another 4xx: a one-shot fails at once", %{inst: inst, tg: tg} do
      r = row(%{instance_id: inst.id})

      reply_next(
        tg,
        403,
        ~s({"ok":false,"error_code":403,"description":"Forbidden: bot was blocked by the user"})
      )

      capture_log(fn -> Reminders.send_due() end)
      r = reload(r)
      assert {r.state, r.last_error} == {"failed", "Telegram отказал (403)"}
    end

    test "another 4xx: recurring moves on, fails at the third in a row; a send in between resets it",
         %{inst: inst, tg: tg} do
      r =
        row(%{
          instance_id: inst.id,
          kind: "every",
          schedule: "daily 09:00",
          next_at: ~U[2026-12-14 06:00:00.000000Z]
        })

      refuse = ~s({"ok":false,"error_code":400,"description":"Bad Request: chat not found"})
      reply_next(tg, 400, refuse)
      capture_log(fn -> Reminders.send_due(~U[2026-12-14 06:00:01.000000Z]) end)
      r1 = reload(r)

      assert {r1.state, r1.fail_streak, r1.next_at} ==
               {"active", 1, ~U[2026-12-15 06:00:00.000000Z]}

      # An ok send resets the streak.
      Reminders.send_due(~U[2026-12-15 06:00:01.000000Z])
      assert reload(r).fail_streak == 0

      for _ <- 1..3, do: reply_next(tg, 400, refuse)

      capture_log(fn ->
        for d <- 16..18,
            do:
              Reminders.send_due(
                DateTime.new!(Date.new!(2026, 12, d), ~T[06:00:01.000000], "Etc/UTC")
              )
      end)

      r = reload(r)
      assert {r.state, r.fail_streak} == {"failed", 3}
    end

    test "a connection that never opened is retried like a 429", %{inst: inst, tg: tg} do
      r = row(%{instance_id: inst.id})
      Bypass.down(tg.bypass)
      now = DateTime.utc_now()
      capture_log(fn -> Reminders.send_due(now) end)
      r = reload(r)
      assert {r.state, r.tries} == {"active", 1}
      assert DateTime.diff(r.next_at, now) == 60
    end

    test "a 5xx may have been delivered: counted as sent, never again", %{inst: inst, tg: tg} do
      r =
        row(%{
          instance_id: inst.id,
          kind: "every",
          schedule: "daily 09:00",
          next_at: ~U[2026-12-14 06:00:00.000000Z]
        })

      reply_next(tg, 502, ~s({"ok":false,"error_code":502,"description":"Bad Gateway"}))
      capture_log(fn -> Reminders.send_due(~U[2026-12-14 06:00:01.000000Z]) end)
      r1 = reload(r)

      assert {r1.state, r1.sent_count, r1.last_error, r1.next_at} ==
               {"active", 1, "не знаем, дошло ли", ~U[2026-12-15 06:00:00.000000Z]}

      Reminders.send_due(~U[2026-12-14 06:01:00.000000Z])
      assert length(sends(tg)) == 1

      one = row(%{instance_id: inst.id})
      reply_next(tg, 500, "<html>oops</html>")
      capture_log(fn -> Reminders.send_due() end)
      assert {reload(one).state, reload(one).last_error} == {"done", "не знаем, дошло ли"}
    end

    test "outcome/1 classes" do
      assert Reminders.outcome({:ok, %{}}) == :ok

      assert {:retry, 60, _} =
               Reminders.outcome({:error, %Mint.TransportError{reason: :econnrefused}})

      assert {:retry, 60, _} =
               Reminders.outcome({:error, %Mint.TransportError{reason: :nxdomain}})

      assert {:retry, 60, _} =
               Reminders.outcome({:error, %Finch.TransportError{reason: :ehostunreach}})

      # A TLS alert may come after the message went out: never resent.
      assert {:unknown, "tls alert"} =
               Reminders.outcome(
                 {:error, %Mint.TransportError{reason: {:tls_alert, {:handshake_failure, ~c"x"}}}}
               )

      assert {:unknown, "tls alert"} =
               Reminders.outcome(
                 {:error, %Finch.TransportError{reason: {:tls_alert, {:bad_record_mac, ~c"x"}}}}
               )

      assert {:unknown, _} = Reminders.outcome({:error, %Mint.TransportError{reason: :timeout}})
      assert {:unknown, _} = Reminders.outcome({:error, %Mint.TransportError{reason: :closed}})
      assert {:unknown, _} = Reminders.outcome({:error, %Finch.TransportError{reason: :timeout}})

      assert {:retry, 9, "429"} =
               Reminders.outcome(
                 {:error, %{"error_code" => 429, "parameters" => %{"retry_after" => 9}}}
               )

      assert {:refused, 403} = Reminders.outcome({:error, ~s({"ok":false,"error_code":403})})
      assert {:refused, 400} = Reminders.outcome({:error, %{"ok" => false, "error_code" => 400}})

      assert {:unknown, "http 502"} =
               Reminders.outcome({:error, ~s({"ok":false,"error_code":502})})

      assert {:unknown, _} = Reminders.outcome({:error, "<html>"})
      assert {:refused, _} = Reminders.outcome({:error, :no_token})
    end

    test "a lease that expired with no mark is counted as sent, not sent again", %{
      inst: inst,
      tg: tg
    } do
      now = DateTime.utc_now()

      r =
        row(%{
          instance_id: inst.id,
          claimed_at: DateTime.add(now, -121, :second),
          due_at: DateTime.add(now, -150, :second)
        })

      fresh = row(%{instance_id: inst.id, claimed_at: DateTime.add(now, -60, :second)})
      capture_log(fn -> Reminders.send_due(now) end)
      assert sends(tg) == []
      r = reload(r)
      assert {r.state, r.last_error} == {"done", "не знаем, дошло ли"}
      # A live lease is left alone.
      assert reload(fresh).state == "active"
    end

    test "a one-shot more than 24 h late fails unsent", %{inst: inst, tg: tg} do
      r =
        row(%{instance_id: inst.id, next_at: DateTime.add(DateTime.utc_now(), -86_401, :second)})

      capture_log(fn -> Reminders.send_due() end)
      assert sends(tg) == []
      assert {reload(r).state, reload(r).last_error} == {"failed", "пропущено"}

      ok =
        row(%{instance_id: inst.id, next_at: DateTime.add(DateTime.utc_now(), -86_000, :second)})

      Reminders.send_due()
      assert reload(ok).state == "done"
    end

    test "recurring: one catch-up under 1 h late, a skip past that", %{inst: inst, tg: tg} do
      daily =
        row(%{
          instance_id: inst.id,
          kind: "every",
          schedule: "daily 09:00",
          next_at: ~U[2026-12-14 06:00:00.000000Z]
        })

      Reminders.send_due(~U[2026-12-14 06:40:00.000000Z])
      assert length(sends(tg)) == 1
      assert reload(daily).next_at == ~U[2026-12-15 06:00:00.000000Z]

      # Three days late: skipped, the next one after now.
      capture_log(fn -> Reminders.send_due(~U[2026-12-18 07:30:00.000000Z]) end)
      assert length(sends(tg)) == 1
      d = reload(daily)

      assert {d.next_at, d.last_error, d.sent_count} ==
               {~U[2026-12-19 06:00:00.000000Z], "пропущено", 1}

      # Hourly, down 5 h: the latest missed one is under an hour old, so one send.
      hourly =
        row(%{
          instance_id: inst.id,
          kind: "every",
          schedule: "every 1 hours",
          next_at: ~U[2026-12-14 01:00:00.000000Z]
        })

      Reminders.send_due(~U[2026-12-14 06:20:00.000000Z])
      assert length(sends(tg)) == 2
      h = reload(hourly)
      assert {h.sent_count, h.next_at} == {1, ~U[2026-12-14 07:00:00.000000Z]}
    end

    test "an owner change since the reminder was made: not sent", %{inst: inst, tg: tg} do
      r = row(%{instance_id: inst.id})
      Repo.update_all(from(i in Instance, where: i.id == ^inst.id), set: [owner_telegram_id: 999])
      capture_log(fn -> Reminders.send_due() end)
      assert sends(tg) == []
      assert reload(r).state == "failed"
    end

    test "the log never has the text", %{inst: inst, tg: tg} do
      row(%{instance_id: inst.id, text: "СЕКРЕТНЫЙ ТЕКСТ"})
      reply_next(tg, 403, ~s({"ok":false,"error_code":403}))

      level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        capture_log([level: :info], fn ->
          Reminders.send_due()
          add(inst, args(%{"text" => "ДРУГОЙ СЕКРЕТ", "user_request" => "ЕЩЁ СЕКРЕТ"}))

          add(inst, args(%{"text" => "ТРЕТИЙ СЕКРЕТ"}),
            classify: fn _, _ -> {:ok, 200, %{"verdict" => "task", "p_fixed" => 0.1}} end
          )
        end)

      assert log =~ "refused 403"
      assert log =~ "stored"
      assert log =~ "gate task p_fixed=0.1"
      refute log =~ "СЕКРЕТ"
    end
  end

  # --- panel ------------------------------------------------------------------

  # Telegram that accepts the connection, reads the request and then waits:
  # each accepted connection is handed to the test as `{:tg_conn, holder}`;
  # `send(holder, :close)` drops it with no answer.
  defp silent_telegram do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    me = self()

    acceptor =
      spawn(fn ->
        Stream.repeatedly(fn -> :gen_tcp.accept(listen) end)
        |> Enum.each(fn
          {:ok, sock} ->
            holder =
              spawn(fn ->
                receive do
                  :go -> :ok
                end

                _ = :gen_tcp.recv(sock, 0)
                send(me, {:tg_conn, self()})

                receive do
                  :close -> :gen_tcp.close(sock)
                end
              end)

            :gen_tcp.controlling_process(sock, holder)
            send(holder, :go)

          _ ->
            exit(:normal)
        end)
      end)

    prev = Application.get_env(:druzhok, :telegram_api_base)
    Application.put_env(:druzhok, :telegram_api_base, "http://127.0.0.1:#{port}")

    restore = fn -> Application.put_env(:druzhok, :telegram_api_base, prev) end

    on_exit(fn ->
      Process.exit(acceptor, :kill)
      :gen_tcp.close(listen)
    end)

    restore
  end

  describe "send path: claims, timeouts, fresh owner" do
    test "a stale snapshot cannot claim: the row sent meanwhile is not sent again", %{
      inst: inst,
      tg: tg
    } do
      r =
        row(%{
          instance_id: inst.id,
          kind: "every",
          schedule: "every 1 hours",
          next_at: ~U[2026-12-14 06:00:00.000000Z]
        })

      now = ~U[2026-12-14 06:00:01.000000Z]
      assert Reminders.send_due(now) == 1
      assert Reminders.process_row(r, now) == :lost
      assert length(sends(tg)) == 1

      # Same next_at but tried once meanwhile (another pass's 429): still lost.
      two = row(%{instance_id: inst.id, next_at: ~U[2026-12-14 05:59:00.000000Z]})
      Repo.update_all(from(x in Reminder, where: x.id == ^two.id), set: [tries: 1])
      assert Reminders.process_row(two, now) == :lost
      assert length(sends(tg)) == 1
    end

    test "a mark after the claim was taken over changes nothing", %{inst: inst, tg: tg} do
      restore = silent_telegram()
      r = row(%{instance_id: inst.id})
      task = Task.async(fn -> capture_log(fn -> Reminders.send_due() end) end)
      assert_receive {:tg_conn, holder}, 2_000

      # Another claim took the row while our send hung.
      Repo.update_all(from(x in Reminder, where: x.id == ^r.id), set: [claim_token: "other"])
      send(holder, :close)
      Task.await(task)
      restore.()

      r1 = reload(r)
      assert {r1.state, r1.claim_token, r1.sent_count} == {"active", "other", 0}
      assert sends(tg) == []
    end

    test "a send that hangs is cut off; the pass ends and the next ones run", %{
      inst: inst,
      tg: tg
    } do
      Application.put_env(:druzhok, :reminders_send_timeout_ms, 300)
      on_exit(fn -> Application.delete_env(:druzhok, :reminders_send_timeout_ms) end)
      restore = silent_telegram()
      r = row(%{instance_id: inst.id})
      now = DateTime.utc_now()

      started = System.monotonic_time(:millisecond)
      assert Reminders.send_due(now) == 0
      assert System.monotonic_time(:millisecond) - started < 2_000
      assert_received {:tg_conn, _}

      # Left to the lease: claimed, not marked.
      r1 = reload(r)
      assert r1.state == "active" and r1.claimed_at != nil and r1.sent_count == 0

      # The next pass inside the lease leaves it alone ...
      assert Reminders.send_due(DateTime.add(now, 60, :second)) == 0
      restore.()

      # ... and after it, counts it as maybe delivered without sending.
      capture_log(fn -> Reminders.send_due(DateTime.add(now, 180, :second)) end)
      r2 = reload(r)
      assert {r2.state, r2.last_error, r2.claim_token} == {"done", "не знаем, дошло ли", nil}
      assert sends(tg) == []
    end

    test "the bot is read again at claim time: a new owner fails the row unsent", %{
      inst: inst,
      tg: tg
    } do
      r = row(%{instance_id: inst.id})
      # Changed after the pass read the row.
      Repo.update_all(from(i in Instance, where: i.id == ^inst.id), set: [owner_telegram_id: 999])
      capture_log(fn -> Reminders.process_row(r, DateTime.utc_now()) end)
      assert sends(tg) == []
      assert {reload(r).state, reload(r).last_error} == {"failed", "владелец бота сменился"}

      # Stopped after the pass read the row: not claimed, waits.
      two = row(%{instance_id: inst.id, chat_id: 999})
      Repo.update_all(from(i in Instance, where: i.id == ^inst.id), set: [active: false])
      assert Reminders.process_row(two, DateTime.utc_now()) == :lost
      assert {reload(two).state, reload(two).claimed_at} == {"active", nil}
    end

    test "retries obey the lateness rules too", %{inst: inst, tg: tg} do
      now = ~U[2026-12-14 08:30:00.000000Z]

      every =
        row(%{
          instance_id: inst.id,
          kind: "every",
          schedule: "daily 09:00",
          tries: 2,
          due_at: ~U[2026-12-14 06:00:00.000000Z],
          next_at: ~U[2026-12-14 08:29:00.000000Z]
        })

      once =
        row(%{
          instance_id: inst.id,
          tries: 1,
          due_at: DateTime.add(now, -25 * 3600, :second),
          next_at: DateTime.add(now, -60, :second)
        })

      capture_log(fn -> Reminders.send_due(now) end)
      assert sends(tg) == []
      e = reload(every)

      assert {e.state, e.tries, e.sent_count, e.last_error, e.next_at} ==
               {"active", 0, 0, "пропущено", ~U[2026-12-15 06:00:00.000000Z]}

      assert {reload(once).state, reload(once).last_error} == {"failed", "пропущено"}
    end

    test "a maybe-delivered send resets the refusal streak", %{inst: inst, tg: tg} do
      r =
        row(%{
          instance_id: inst.id,
          kind: "every",
          schedule: "daily 09:00",
          fail_streak: 2,
          next_at: ~U[2026-12-14 06:00:00.000000Z]
        })

      reply_next(tg, 502, "Bad Gateway")
      capture_log(fn -> Reminders.send_due(~U[2026-12-14 06:00:01.000000Z]) end)
      assert {reload(r).state, reload(r).fail_streak} == {"active", 0}
    end

    test "the HTTP status decides, whatever the body says", %{inst: inst, tg: tg} do
      now = DateTime.utc_now()
      a = row(%{instance_id: inst.id})
      reply_next(tg, 429, "Too Many Requests")
      capture_log(fn -> Reminders.send_due(now) end)
      assert reload(a).tries == 1
      assert DateTime.diff(reload(a).next_at, now) in 60..62
      Repo.delete_all(from(x in Reminder, where: x.id == ^a.id))

      b = row(%{instance_id: inst.id})
      reply_next(tg, 403, "Forbidden")
      capture_log(fn -> Reminders.send_due() end)
      assert {reload(b).state, reload(b).last_error} == {"failed", "Telegram отказал (403)"}

      c = row(%{instance_id: inst.id})
      reply_next(tg, 502, ~s({"ok":false,"error_code":429,"parameters":{"retry_after":5}}))
      capture_log(fn -> Reminders.send_due() end)
      assert {reload(c).state, reload(c).last_error} == {"done", "не знаем, дошло ли"}
      assert length(sends(tg)) == 3

      big = ~s({"ok":false,"error_code":429,"parameters":{"retry_after":7200}})
      assert {:retry, 7200, "429"} = Reminders.outcome({:error, {:http, 429, big}})
      assert {:retry, 60, "429"} = Reminders.outcome({:error, {:http, 429, "x"}})
      assert {:refused, 404} = Reminders.outcome({:error, {:http, 404, "x"}})
      assert {:unknown, "http 503"} = Reminders.outcome({:error, {:http, 503, big}})

      assert {:retry, 7200, "429"} =
               Reminders.outcome(
                 {:error, %{"error_code" => 429, "parameters" => %{"retry_after" => 7200}}}
               )
    end

    test "a mark that hits no row does not count toward a full pass", %{inst: inst} do
      Application.put_env(:druzhok, :reminders_batch, 1)
      on_exit(fn -> Application.delete_env(:druzhok, :reminders_batch) end)
      row(%{instance_id: inst.id})
      row(%{instance_id: inst.id})

      # Every mark loses (the claim's token is never cleared).
      Repo.query!("""
      CREATE TRIGGER reminders_test_lose_mark BEFORE UPDATE OF claim_token ON reminders
      WHEN NEW.claim_token IS NULL AND OLD.claim_token IS NOT NULL BEGIN SELECT RAISE(IGNORE); END
      """)

      on_exit(fn -> Repo.query!("DROP TRIGGER IF EXISTS reminders_test_lose_mark") end)

      assert Reminders.send_due() == 0
    end
  end

  describe "send path: expired claims, own pool, released rows" do
    # The bot stops right after a claim, before the pass reads it again.
    defp stop_bot_on_claim do
      Repo.query!("""
      CREATE TRIGGER reminders_test_stop_on_claim AFTER UPDATE OF claim_token ON reminders
      WHEN NEW.claim_token IS NOT NULL BEGIN
        UPDATE instances SET active = 0 WHERE id = NEW.instance_id;
      END
      """)

      on_exit(fn -> Repo.query!("DROP TRIGGER IF EXISTS reminders_test_stop_on_claim") end)
    end

    test "an expired claim is counted even when the bot stopped meanwhile; never resent", %{
      inst: inst,
      tg: tg
    } do
      now = DateTime.utc_now() |> Map.put(:microsecond, {0, 6})

      r =
        row(%{
          instance_id: inst.id,
          claimed_at: DateTime.add(now, -121, :second),
          claim_token: "old",
          due_at: DateTime.add(now, -150, :second)
        })

      stop_bot_on_claim()
      capture_log(fn -> Reminders.send_due(now) end)
      r1 = reload(r)
      assert {r1.state, r1.last_error, r1.claimed_at} == {"done", "не знаем, дошло ли", nil}

      Repo.update_all(from(i in Instance, where: i.id == ^inst.id), set: [active: true])
      Reminders.send_due(DateTime.add(now, 300, :second))
      assert sends(tg) == []
    end

    test "a fresh claim released on a stopped bot keeps the row as it was", %{
      inst: inst,
      tg: tg
    } do
      due = ~U[2026-12-14 03:00:00.000000Z]

      r =
        row(%{
          instance_id: inst.id,
          kind: "every",
          schedule: "every 1 hours",
          tries: 2,
          due_at: due,
          next_at: ~U[2026-12-14 03:10:00.000000Z]
        })

      stop_bot_on_claim()
      Reminders.send_due(~U[2026-12-14 05:20:00.000000Z])
      r1 = reload(r)

      assert {r1.state, r1.claimed_at, r1.claim_token, r1.due_at, r1.tries, r1.next_at} ==
               {"active", nil, nil, due, 2, ~U[2026-12-14 03:10:00.000000Z]}

      assert sends(tg) == []
    end

    test "an overdue recurring retry gives way to the latest occurrence, with fresh tries", %{
      inst: inst,
      tg: tg
    } do
      r =
        row(%{
          instance_id: inst.id,
          kind: "every",
          schedule: "every 1 hours",
          tries: 3,
          due_at: ~U[2026-12-14 03:00:00.000000Z],
          next_at: ~U[2026-12-14 05:19:00.000000Z]
        })

      # 05:00 is 20 min old: sent once.
      Reminders.send_due(~U[2026-12-14 05:20:00.000000Z])
      assert length(sends(tg)) == 1
      r1 = reload(r)

      assert {r1.sent_count, r1.tries, r1.next_at} ==
               {1, 0, ~U[2026-12-14 06:00:00.000000Z]}

      # Same, but its first try now hits a 429: retried within its own budget.
      two =
        row(%{
          instance_id: inst.id,
          kind: "every",
          schedule: "every 1 hours",
          tries: 4,
          due_at: ~U[2026-12-14 03:00:00.000000Z],
          next_at: ~U[2026-12-14 05:19:00.000000Z]
        })

      reply_next(tg, 429, "Too Many Requests")
      capture_log(fn -> Reminders.send_due(~U[2026-12-14 05:20:00.000000Z]) end)
      t = reload(two)
      assert {t.state, t.tries, t.due_at} == {"active", 1, ~U[2026-12-14 05:00:00.000000Z]}
    end

    test "reminder sends go through their own Finch pool", %{inst: inst, tg: tg} do
      me = self()
      id = "reminders-finch-#{inspect(me)}"

      :telemetry.attach(
        id,
        [:finch, :queue, :start],
        fn _, _, meta, _ -> send(me, {:pool, meta.name}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      row(%{instance_id: inst.id})
      Reminders.send_due()
      assert length(sends(tg)) == 1
      assert_received {:pool, Druzhok.Reminders.Finch}
    end

    test "no connection from the pool is not sent: retried in 60 s", %{inst: inst, tg: tg} do
      name = :"reminders_test_finch_#{System.unique_integer([:positive])}"
      start_supervised!({Finch, name: name, pools: %{default: [size: 1, count: 1]}})
      Application.put_env(:druzhok, :reminders_finch, name)
      Application.put_env(:druzhok, :reminders_pool_timeout_ms, 100)

      on_exit(fn ->
        Application.delete_env(:druzhok, :reminders_finch)
        Application.delete_env(:druzhok, :reminders_pool_timeout_ms)
      end)

      restore = silent_telegram()
      base = Application.get_env(:druzhok, :telegram_api_base)

      # The only connection hangs on an unrelated call.
      holder = spawn(fn -> Finch.build(:get, base <> "/x") |> Finch.request(name) end)
      assert_receive {:tg_conn, conn}, 2_000

      r = row(%{instance_id: inst.id})
      now = DateTime.utc_now()
      capture_log(fn -> Reminders.send_due(now) end)
      r1 = reload(r)

      assert {r1.state, r1.tries, r1.sent_count, r1.claim_token} == {"active", 1, 0, nil}
      assert DateTime.diff(r1.next_at, now) in 60..62

      assert {:retry, 60, "not sent: pool_timeout"} =
               Reminders.outcome({:error, {:not_sent, :pool_timeout}})

      send(conn, :close)
      Process.exit(holder, :kill)
      restore.()
      assert sends(tg) == []
    end
  end

  describe "send path: owner change, Finch failures, expired claim occurrence" do
    test "a new owner cancels the bot's active reminders in the same write", %{inst: inst} do
      a = row(%{instance_id: inst.id})
      done = row(%{instance_id: inst.id, state: "done"})

      assert {:ok, _, _} =
               Druzhok.BotSettings.update(inst.name, %{"owner_telegram_id" => "999"},
                 restart: :when_quiet
               )

      assert {reload(a).state, reload(a).last_error} == {"canceled", "владелец бота сменился"}
      assert reload(done).state == "done"

      # Anything else saved leaves them alone.
      b = row(%{instance_id: inst.id, chat_id: 999})

      assert {:ok, _, _} =
               Druzhok.BotSettings.update(
                 inst.name,
                 %{"owner_telegram_id" => "999", "mention_only" => "true"},
                 restart: :when_quiet
               )

      assert reload(b).state == "active"

      # A refused write cancels nothing.
      cs = Instance.changeset(Repo.get!(Instance, inst.id), %{owner_telegram_id: 7, name: ""})
      assert {:error, _} = Reminders.update_instance(cs)
      assert reload(b).state == "active"
    end

    # A Finch of its own, its pool for the Telegram stub already started.
    defp own_finch(tg) do
      name = :"reminders_test_finch_#{System.unique_integer([:positive])}"
      start_supervised!({Finch, name: name, pools: %{default: [size: 1, count: 1]}})
      Application.put_env(:druzhok, :reminders_finch, name)
      on_exit(fn -> Application.delete_env(:druzhok, :reminders_finch) end)
      base = Application.get_env(:druzhok, :telegram_api_base)
      {:ok, _} = Finch.build(:post, base <> "/warm/sendMessage", [], "{}") |> Finch.request(name)
      Agent.update(tg.agent, &%{&1 | calls: []})

      [{pool_name, pid, mod}] =
        Registry.select(name, [{{:"$1", :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}])

      %{name: name, pool_name: pool_name, pid: pid, mod: mod}
    end

    # Stop the pool's only worker (its supervisor keeps it stopped).
    defp stop_pool(%{pid: pid}) do
      [sup | _] = Process.info(pid, :dictionary) |> elem(1) |> Keyword.fetch!(:"$ancestors")

      {id, _, _, _} =
        Supervisor.which_children(sup) |> Enum.find(fn {_, p, _, _} -> p == pid end)

      :ok = Supervisor.terminate_child(sup, id)
    end

    defp assert_not_sent(r, now, tg, why) do
      r1 = reload(r)
      assert {r1.state, r1.tries, r1.sent_count, r1.claim_token} == {"active", 1, 0, nil}
      assert r1.last_error == nil
      assert DateTime.diff(r1.next_at, now) in 60..62, why
      assert sends(tg) == []
    end

    test "the Finch instance not running: not sent, retried", %{inst: inst, tg: tg} do
      Application.put_env(:druzhok, :reminders_finch, :reminders_test_no_such_finch)
      on_exit(fn -> Application.delete_env(:druzhok, :reminders_finch) end)
      r = row(%{instance_id: inst.id})
      now = DateTime.utc_now()
      capture_log(fn -> Reminders.send_due(now) end)
      assert_not_sent(r, now, tg, "no finch")
    end

    test "the pool's worker gone: pool_not_available, not sent", %{inst: inst, tg: tg} do
      f = own_finch(tg)
      stop_pool(f)
      r = row(%{instance_id: inst.id})
      now = DateTime.utc_now()
      capture_log(fn -> Reminders.send_due(now) end)
      assert_not_sent(r, now, tg, "pool not available")

      assert {:error, {:not_sent, :pool_not_available}} =
               Druzhok.Telegram.API.send_message_status(@token, 1, "x", %{}, finch: f.name)
    end

    test "the pool dies on checkout: not sent", %{inst: inst, tg: tg} do
      f = own_finch(tg)
      stop_pool(f)
      me = self()

      # A stand-in registered as the pool, dying at the checkout call.
      fake =
        spawn(fn ->
          {:ok, _} = Registry.register(f.name, f.pool_name, f.mod)
          send(me, :registered)

          receive do
            _ -> exit(:boom)
          end
        end)

      assert_receive :registered
      r = row(%{instance_id: inst.id})
      now = DateTime.utc_now()
      capture_log(fn -> Reminders.send_due(now) end)
      refute Process.alive?(fake)
      assert_not_sent(r, now, tg, "checkout exit")

      spawn(fn ->
        {:ok, _} = Registry.register(f.name, f.pool_name, f.mod)
        send(me, :registered)

        receive do
          _ -> exit(:boom)
        end
      end)

      assert_receive :registered

      assert {:error, {:not_sent, :checkout}} =
               Druzhok.Telegram.API.send_message_status(@token, 1, "x", %{}, finch: f.name)
    end

    # A fresh Finch of its own (no pool started yet) with one of its
    # supervisor's children stopped.
    defp finch_without(child) do
      name = :"reminders_test_finch_#{System.unique_integer([:positive])}"
      start_supervised!({Finch, name: name, pools: %{default: [size: 1, count: 1]}})
      Application.put_env(:druzhok, :reminders_finch, name)
      on_exit(fn -> Application.delete_env(:druzhok, :reminders_finch) end)
      top = :"#{name}.Supervisor"
      pid = Process.whereis(:"#{name}.#{child}")

      {id, _, _, _} =
        Supervisor.which_children(top) |> Enum.find(fn {_, p, _, _} -> p == pid end)

      :ok = Supervisor.terminate_child(top, id)
      name
    end

    test "Finch's pool supervisor gone (noproc starting the pool): not sent", %{
      inst: inst,
      tg: tg
    } do
      name = finch_without("PoolSupervisor")

      assert {:error, {:not_sent, :no_finch}} =
               Druzhok.Telegram.API.send_message_status(@token, 1, "x", %{}, finch: name)

      r = row(%{instance_id: inst.id})
      now = DateTime.utc_now()
      capture_log(fn -> Reminders.send_due(now) end)
      assert_not_sent(r, now, tg, "noproc")
    end

    test "Finch's supervisor registry gone: not sent", %{inst: inst, tg: tg} do
      name = finch_without("SupervisorRegistry")

      assert {:error, {:not_sent, :no_finch}} =
               Druzhok.Telegram.API.send_message_status(@token, 1, "x", %{}, finch: name)

      r = row(%{instance_id: inst.id})
      now = DateTime.utc_now()
      capture_log(fn -> Reminders.send_due(now) end)
      assert_not_sent(r, now, tg, "supervisor registry")
    end

    test "only the certain cases retry: any other raise or exit is maybe delivered", %{
      inst: inst,
      tg: tg
    } do
      on_exit(fn -> Application.delete_env(:druzhok, :reminders_send) end)

      # Even with nothing sent: no proof of that, so never sent again.
      Application.put_env(:druzhok, :reminders_send, fn _, _, _, _, _ ->
        raise ArgumentError, "before"
      end)

      a = row(%{instance_id: inst.id})
      capture_log(fn -> Reminders.send_due() end)
      assert {reload(a).state, reload(a).last_error} == {"done", "не знаем, дошло ли"}
      assert sends(tg) == []

      # The real send goes out, then something raises.
      Application.put_env(:druzhok, :reminders_send, fn t, c, x, p, o ->
        _ = Druzhok.Telegram.API.send_message_status(t, c, x, p, o)
        raise ArgumentError, "after"
      end)

      b = row(%{instance_id: inst.id})
      capture_log(fn -> Reminders.send_due() end)
      assert length(sends(tg)) == 1
      assert {reload(b).state, reload(b).last_error} == {"done", "не знаем, дошло ли"}

      # An exit after the request went out: the same.
      Application.put_env(:druzhok, :reminders_send, fn t, c, x, p, o ->
        _ = Druzhok.Telegram.API.send_message_status(t, c, x, p, o)
        exit(:boom)
      end)

      c = row(%{instance_id: inst.id})
      capture_log(fn -> Reminders.send_due() end)
      assert length(sends(tg)) == 2
      assert reload(c).state == "done"
    end

    test "an expired claim counts its own occurrence once and leaves a newer one due", %{
      inst: inst,
      tg: tg
    } do
      # Claimed for 03:00, lease long gone; 05:00 is due and 20 min old.
      r =
        row(%{
          instance_id: inst.id,
          kind: "every",
          schedule: "every 1 hours",
          times_left: 5,
          due_at: ~U[2026-12-14 03:00:00.000000Z],
          claimed_at: ~U[2026-12-14 03:00:01.000000Z],
          claim_token: "old",
          next_at: ~U[2026-12-14 03:00:00.000000Z]
        })

      capture_log(fn -> Reminders.send_due(~U[2026-12-14 05:20:00.000000Z]) end)
      r1 = reload(r)

      assert {r1.sent_count, r1.times_left, r1.last_error, r1.next_at, r1.claimed_at} ==
               {1, 4, "не знаем, дошло ли", ~U[2026-12-14 04:00:00.000000Z], nil}

      assert sends(tg) == []

      # Its own claim: the latest due occurrence, 05:00, sent once.
      Reminders.send_due(~U[2026-12-14 05:20:01.000000Z])
      assert length(sends(tg)) == 1
      r2 = reload(r)
      assert {r2.sent_count, r2.next_at} == {2, ~U[2026-12-14 06:00:00.000000Z]}
    end
  end

  describe "pending adds, owner scope, insert deadline" do
    test "list and cancel only from the owner's private chat", %{inst: inst} do
      r = row(%{instance_id: inst.id})

      for o <- [
            nil,
            origin(%{"chat_type" => "group"}),
            origin(%{"platform" => "app"}),
            origin(%{"chat_id" => "777", "user_id" => "777"})
          ] do
        assert {:error, "Список напоминаний — только в личном чате владельца."} =
                 Reminders.list_tool(inst, o)

        assert {:error, "Отменять напоминания можно только в личном чате владельца."} =
                 Reminders.cancel_tool(inst, r.id, o)
      end

      assert reload(r).state == "active"
      assert {:ok, _, %{active: [_]}} = Reminders.list_tool(inst, origin())

      # Through call/4, as the plugin sends it.
      assert {:error, _} = Reminders.call(inst, "cleohub_reminder_cancel", %{"id" => r.id}, [])

      assert {:ok, _, _} =
               Reminders.call(
                 inst,
                 "cleohub_reminder_cancel",
                 %{"id" => r.id, "_origin" => origin()},
                 []
               )
    end

    # The pending table's process restarted (its table recreated empty).
    defp restart_pending do
      :ok = Supervisor.terminate_child(Druzhok.Supervisor, Druzhok.Reminders.Pending)
      {:ok, _} = Supervisor.restart_child(Druzhok.Supervisor, Druzhok.Reminders.Pending)
    end

    test "a failure after the row is stored still answers the stored row", %{inst: inst} do
      on_exit(fn -> Application.delete_env(:druzhok, :reminders_after_insert) end)
      Application.put_env(:druzhok, :reminders_after_insert, fn -> raise "after" end)

      assert {:ok, text, %{id: id}} = capture_log_result(fn -> add(inst) end)
      assert text =~ "поставлено"
      assert Repo.get!(Reminder, id).state == "active"

      # The pending registry gone after the commit: the cleanup fails quietly.
      Application.put_env(:druzhok, :reminders_after_insert, fn -> restart_pending() end)

      assert {:ok, text, %{id: id2}} =
               capture_log_result(fn -> add(inst, args(%{"text" => "Второе"})) end)

      assert text =~ "поставлено"
      assert Repo.get!(Reminder, id2).state == "active"
      assert count(inst) == 2
    end

    test "an add whose pending mark was lost (registry restarted) is refused, nothing stored", %{
      inst: inst
    } do
      classify = fn _, _ ->
        restart_pending()
        @fixed
      end

      assert {:error, text} = capture_log_result(fn -> add(inst, args(), classify: classify) end)
      assert text =~ @fallback
      assert count(inst) == 0
    end

    test "an add is pending from its very start: a list waits even while it checks its arguments",
         %{inst: inst} do
      a = SlowArgs.new(args(), self())
      task = Task.async(fn -> add(inst, a) end)
      assert_receive {:reading_origin, reader}, 2_000

      # Still in its own checks, already pending.
      assert [_] = Druzhok.Reminders.Pending.seqs(inst.id)
      list = Task.async(fn -> Reminders.list_tool(inst, origin()) end)
      refute Task.yield(list, 200)

      send(reader, :go)
      assert {:ok, _, %{id: id}} = Task.await(task)
      assert {:ok, text, _} = Task.await(list)
      assert text =~ "##{id}"
    end

    test "an add numbered before a list that already ran refuses, nothing stored", %{inst: inst} do
      # Numbered, then held up before it was entered; a list runs meanwhile.
      seq = Druzhok.Reminders.Pending.next_seq()
      assert {:ok, _, %{active: []}} = Reminders.list_tool(inst, origin())

      register = fn id -> Druzhok.Reminders.Pending.register_at(id, seq) end

      assert {:error, text} =
               capture_log_result(fn -> add(inst, args(), register: register) end)

      assert text =~ @fallback
      assert count(inst) == 0

      # Numbered after the list: stores.
      assert {:ok, _, _} = add(inst)
      assert count(inst) == 1
    end

    test "numbering and entering an add is one step", %{inst: inst} do
      seq = Druzhok.Reminders.Pending.register(inst.id)
      assert Druzhok.Reminders.Pending.registered?(inst.id, seq)
      assert seq < Druzhok.Reminders.Pending.next_seq()
      Druzhok.Reminders.Pending.unregister(inst.id, seq)
    end

    test "list and cancel read the owner once and use that value", %{inst: inst} do
      me = self()
      id = "reminders-test-queries"

      :telemetry.attach(
        id,
        [:druzhok, :repo, :query],
        fn _, _, meta, _ -> if self() == me, do: send(me, {:query, meta.source}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
      r = row(%{instance_id: inst.id})

      instance_reads = fn fun ->
        fun.()

        Process.info(self(), :messages)
        |> elem(1)
        |> Enum.count(&match?({:query, "instances"}, &1))
        |> tap(fn _ -> flush_queries() end)
      end

      assert instance_reads.(fn -> {:ok, _, _} = Reminders.list_tool(inst, origin()) end) == 1

      assert instance_reads.(fn -> {:ok, _, _} = Reminders.cancel_tool(inst, r.id, origin()) end) ==
               1
    end

    test "a list waits for every add that started before it", %{inst: inst} do
      slow = fn _, _ ->
        Process.sleep(300)
        @fixed
      end

      pending = fn -> Druzhok.Reminders.Pending.seqs(inst.id) |> length() end

      wait = fn n, wait ->
        if pending.() < n, do: Process.sleep(5) && wait.(n, wait), else: :ok
      end

      a =
        Task.async(fn ->
          add(inst, args(%{"text" => "Первое"}), classify: slow)
        end)

      wait.(1, wait)

      b =
        Task.async(fn ->
          add(inst, args(%{"text" => "Второе"}), classify: slow)
        end)

      wait.(2, wait)
      assert {:ok, text, %{active: active}} = Reminders.list_tool(inst, origin())
      assert text =~ "Первое" and text =~ "Второе"
      assert length(active) == 2
      assert {:ok, _, _} = Task.await(a)
      assert {:ok, _, _} = Task.await(b)
      assert pending.() == 0
    end

    test "after an owner change the new owner sees and cancels only their own", %{inst: inst} do
      old_active = row(%{instance_id: inst.id, text: "старый активный"})

      old_sent =
        row(%{
          instance_id: inst.id,
          text: "старый отправленный",
          state: "done",
          last_sent_at: DateTime.utc_now()
        })

      old_canceled =
        row(%{
          instance_id: inst.id,
          text: "старый отменённый",
          kind: "every",
          schedule: "daily 09:00",
          state: "canceled",
          last_sent_at: DateTime.utc_now()
        })

      old_failed =
        row(%{instance_id: inst.id, text: "старый не отправленный", state: "failed"})

      {:ok, _} =
        Repo.get!(Instance, inst.id)
        |> Instance.changeset(%{owner_telegram_id: 999})
        |> Reminders.update_instance()

      new = row(%{instance_id: inst.id, chat_id: 999, text: "новый"})
      inst = Repo.get!(Instance, inst.id)
      theirs = origin(%{"chat_id" => "999", "user_id" => "999"})

      {:ok, text, map} = Reminders.list_tool(inst, theirs)
      assert text =~ "новый"
      refute text =~ "старый"
      assert Enum.map(map.active ++ map.failed ++ map.sent, & &1.id) == [new.id]

      assert Enum.map(Reminders.panel_jobs(inst, 999), & &1.id) == ["reminder-#{new.id}"]

      for old <- [old_active, old_sent, old_canceled, old_failed] do
        assert {:error, _} = Reminders.cancel_tool(inst, old.id, theirs)
      end

      Repo.update_all(from(x in Reminder, where: x.id == ^old_active.id), set: [state: "active"])
      assert {:error, _} = Reminders.cancel_tool(inst, old_active.id, theirs)
      assert reload(old_active).state == "active"

      # The former owner's chat can neither read nor cancel any more.
      assert {:error, "Список напоминаний — только в личном чате владельца."} =
               Reminders.list_tool(inst, origin())

      assert {:error, "Отменять" <> _} = Reminders.cancel_tool(inst, new.id, origin())
      assert Reminders.panel_jobs(inst, @owner) == []

      assert {:ok, _, _} = Reminders.cancel_tool(inst, new.id, theirs)
    end

    test "the deadline is checked inside the insert's transaction", %{inst: inst} do
      Application.put_env(:druzhok, :reminder_deadline_ms, 300)
      Application.put_env(:druzhok, :reminders_before_insert, fn -> Process.sleep(400) end)
      on_exit(fn -> Application.delete_env(:druzhok, :reminders_before_insert) end)

      assert {:error, text} = capture_log_result(fn -> add(inst) end)
      assert text =~ "не успел" and text =~ @fallback
      assert count(inst) == 0
    end

    test "the database held by another writer: refused at once, nothing stored", %{inst: inst} do
      me = self()

      holder =
        spawn(fn ->
          Repo.transaction(
            fn ->
              Repo.query!("UPDATE instances SET updated_at = updated_at WHERE id = ?", [inst.id])
              send(me, :held)

              receive do
                :release -> :ok
              after
                5_000 -> :ok
              end
            end,
            timeout: 10_000
          )

          send(me, :released)
        end)

      assert_receive :held, 2_000
      started = System.monotonic_time(:millisecond)
      result = capture_log_result(fn -> add(inst) end)
      took = System.monotonic_time(:millisecond) - started
      send(holder, :release)
      assert_receive :released, 2_000

      assert {:error, text} = result
      assert text =~ "не сохранилось" and text =~ @fallback
      assert took < 1_500, "took #{took} ms"
      assert count(inst) == 0
    end
  end

  test "panel_jobs: active and failed ones in the job shape, marked", %{inst: inst} do
    a =
      row(%{
        instance_id: inst.id,
        kind: "every",
        schedule: "weekdays 08:00",
        next_at: ~U[2027-01-11 05:00:00.000000Z],
        times_left: 3
      })

    f = row(%{instance_id: inst.id, state: "failed", last_error: "пропущено"})
    row(%{instance_id: inst.id, state: "done"})

    assert [ja, jf] = Reminders.panel_jobs(inst, @owner)
    assert ja.id == "reminder-#{a.id}"
    assert ja.schedule == "напоминание · по будням в 08:00"

    assert {ja.state, ja.prompt, ja.next_run_at} ==
             {"scheduled", "Выпить таблетку", "2027-01-11T05:00:00.000000Z"}

    assert ja.repeat == %{times: 3, completed: 0}
    assert ja.name =~ "Напоминание"
    assert jf.id == "reminder-#{f.id}"
    assert {jf.state, jf.last_status, jf.next_run_at} == {"error", "пропущено", nil}
    assert jf.schedule =~ "один раз, 15 декабря"
  end

  # --- settings and CLI ---------------------------------------------------------

  describe "the switch" do
    test "set from the CLI path never restarts now: settings_seq for a quiet restart", %{
      inst: inst
    } do
      Repo.update_all(from(i in Instance, where: i.id == ^inst.id),
        set: [reminders_enabled: false]
      )

      before = Repo.get!(Instance, inst.id)

      assert {:ok, updated, true} =
               Druzhok.BotSettings.update(inst.name, %{"reminders_enabled" => "true"})

      assert updated.reminders_enabled
      assert updated.settings_seq == (before.settings_seq || 0) + 1
      assert updated.start_seq == before.start_seq

      assert {:error, {:set_alone, [:reminders_enabled]}} =
               Druzhok.BotSettings.update(inst.name, %{
                 "reminders_enabled" => "false",
                 "model" => "other"
               })

      assert Repo.get!(Instance, inst.id).reminders_enabled
      assert updated.settings_path == :quiet

      assert {:ok, live, false} =
               Druzhok.BotSettings.update(inst.name, %{"sleep_enabled" => "false"})

      assert live.settings_path == :now
    end

    test "a mixed set is refused before anything is touched: sites stay up", %{inst: inst} do
      stub = Druzhok.RuocStub.start()

      Repo.update_all(from(i in Instance, where: i.id == ^inst.id),
        set: [website_hosting_enabled: true]
      )

      assert {:error, {:set_alone, [:reminders_enabled]}} =
               Druzhok.BotSettings.update(inst.name, %{
                 "reminders_enabled" => "false",
                 "website_hosting_enabled" => "false"
               })

      assert Druzhok.RuocStub.calls(stub, "GET /v1/sites") == []
      assert Druzhok.RuocStub.calls(stub, "DELETE /v1/sites/:site") == []
      assert Repo.get!(Instance, inst.id).website_hosting_enabled
    end

    test "ops/druzhok set / show / reminders", %{inst: inst} do
      Repo.update_all(from(i in Instance, where: i.id == ^inst.id),
        set: [reminders_enabled: false]
      )

      out =
        capture_io(fn ->
          assert Druzhok.CLI.main(["set", inst.name, "reminders_enabled=true"]) == 0
        end)

      assert out =~ "quiet moment"

      r =
        row(%{
          instance_id: inst.id,
          text: "Личный текст",
          next_at: ~U[2027-01-11 05:00:00.000000Z]
        })

      out = capture_io(fn -> assert Druzhok.CLI.main(["show", inst.name]) == 0 end)
      assert out =~ ~r/reminders_enabled\s+true/
      assert out =~ ~r/reminders\s+1 active/

      out = capture_io(fn -> assert Druzhok.CLI.main(["reminders", "list", inst.name]) == 0 end)
      assert out =~ "##{r.id}"
      assert out =~ "chars=12"
      refute out =~ "Личный"

      assert capture_io(fn ->
               assert Druzhok.CLI.main(["reminders", "cancel", inst.name]) == 0
             end) =~ "canceled 1"

      assert capture_io(:stderr, fn ->
               assert Druzhok.CLI.main(["reminders", "cancel", "nobot-x"]) == 1
             end) =~ "no such bot"

      assert capture_io(fn -> Druzhok.CLI.main(["help"]) end) =~ "reminders classify"
    end

    test "ops/druzhok set with the switch unchanged and another restart field restarts now", %{
      inst: inst
    } do
      out =
        capture_io(fn ->
          assert Druzhok.CLI.main([
                   "set",
                   inst.name,
                   "reminders_enabled=true",
                   "timezone=Asia/Almaty"
                 ]) == 0
        end)

      assert out =~ "saved; restart requested"
      refute out =~ "no restart now"
      assert Repo.get!(Instance, inst.id).start_seq > inst.start_seq
    end

    test "ops/druzhok reminders classify prints the pre-check and the model verdict" do
      stub = Druzhok.RuocStub.start(routes: false)

      Bypass.stub(stub.bypass, "POST", "/partner/classify/reminder", fn conn ->
        Plug.Conn.resp(conn, 200, ~s({"verdict":"task","p_fixed":0.12}))
      end)

      out =
        capture_io(fn ->
          Druzhok.CLI.main([
            "reminders",
            "classify",
            "каждое утро пиши, что нового в мире",
            "Что нового"
          ])
        end)

      assert out =~ "pre-check: pass"
      assert out =~ "model:     refuse (task p_fixed=0.12)"

      out =
        capture_io(fn ->
          Druzhok.CLI.main(["reminders", "classify", "напомни проверить почту", "Почта"])
        end)

      assert out =~ "pre-check: refuse (stem_in_user_request)"
    end
  end
end

defmodule Druzhok.RemindersTest.SlowArgs do
  @moduledoc false
  # Tool arguments whose `_origin` read waits for the test's go-ahead (once).
  @behaviour Access
  defstruct [:map, :test]

  def new(map, test), do: %__MODULE__{map: map, test: test}

  @impl true
  def fetch(%__MODULE__{map: map, test: test}, "_origin" = key) do
    unless Process.get(:slow_args_went) do
      Process.put(:slow_args_went, true)
      send(test, {:reading_origin, self()})

      receive do
        :go -> :ok
      end
    end

    Map.fetch(map, key)
  end

  def fetch(%__MODULE__{map: map}, key), do: Map.fetch(map, key)

  @impl true
  def get_and_update(%__MODULE__{map: map} = a, key, fun) do
    {v, m} = Map.get_and_update(map, key, fun)
    {v, %{a | map: m}}
  end

  @impl true
  def pop(%__MODULE__{map: map} = a, key) do
    {v, m} = Map.pop(map, key)
    {v, %{a | map: m}}
  end
end
