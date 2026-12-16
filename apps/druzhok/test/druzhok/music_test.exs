defmodule Druzhok.MusicTest do
  @moduledoc "Songs: the bot asks, the owner pays in the panel, the poller delivers (voice-music spec, «Music»)."
  # async: false: app env, Settings rows and shared instance rows.
  use ExUnit.Case, async: false

  import Ecto.Query
  alias Druzhok.{AudioStub, Instance, Music, Repo, RuocStub, Settings}
  alias Druzhok.Music.{Job, Notes, Recordings}

  @token "123:abc"
  @owner 456
  @dm %{"platform" => "telegram", "chat_type" => "dm", "chat_id" => "456"}

  setup do
    stub = RuocStub.start() |> AudioStub.start()
    telegram = telegram_stub()

    for {k, v} <- [public_host: "panel.test", music_submit: :sync],
        do: Application.put_env(:druzhok, k, v)

    # The recording converter's --inner part, without ffmpeg.
    Application.put_env(:druzhok, :audio_convert, script: Path.expand("../support/fake_audio_convert.sh", __DIR__))

    n = System.unique_integer([:positive])

    inst =
      Repo.insert!(%Instance{
        name: "music#{n}",
        model: "m",
        workspace: "/tmp/music#{n}/workspace",
        telegram_token: @token,
        owner_telegram_id: @owner,
        ruoc_api_key: "ruoc_key_music#{n}",
        telegram_mode: "webhook",
        active: false
      })

    on_exit(fn ->
      for k <- [:public_host, :music_submit, :music_max_bytes, :audio_convert], do: Application.delete_env(:druzhok, k)
      Recordings.clear(inst.id)
      Settings.set("music_default_model", "")
      Repo.delete_all(from(j in Job, where: j.instance_id == ^inst.id))
      Repo.delete_all(from(i in Instance, where: i.id == ^inst.id))
    end)

    %{stub: stub, tg: telegram, inst: inst}
  end

  # Telegram on Bypass: every call recorded as {method, raw body}. getFile names
  # `voice/<file_id>.oga`; the download serves `files`' bytes for that file id.
  defp telegram_stub do
    bypass = Bypass.open()
    {:ok, calls} = Agent.start(fn -> [] end)
    {:ok, fail} = Agent.start(fn -> MapSet.new() end)
    {:ok, handlers} = Agent.start(fn -> %{} end)
    {:ok, files} = Agent.start(fn -> %{} end)
    prev = Application.get_env(:druzhok, :telegram_api_base)
    Application.put_env(:druzhok, :telegram_api_base, "http://localhost:#{bypass.port}")

    on_exit(fn ->
      Agent.stop(calls)
      Agent.stop(fail)
      Agent.stop(files)
      Agent.stop(handlers)
      if prev, do: Application.put_env(:druzhok, :telegram_api_base, prev), else: Application.delete_env(:druzhok, :telegram_api_base)
    end)

    Bypass.stub(bypass, "POST", "/:bot/:method", fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 100_000_000)
      method = List.last(conn.path_info)
      Agent.update(calls, &[{method, raw} | &1])

      cond do
        handler = Agent.get(handlers, & &1[method]) -> handler.(conn, raw)

        Agent.get(fail, &MapSet.member?(&1, method)) ->
          Plug.Conn.resp(conn, 400, ~s({"ok":false,"error_code":400,"description":"Bad Request"}))

        Agent.get(fail, &MapSet.member?(&1, method <> ":500")) ->
          Plug.Conn.resp(conn, 502, ~s({"ok":false,"error_code":502,"description":"Bad Gateway"}))

        method == "getFile" and Agent.get(fail, &MapSet.member?(&1, "getFile:html")) ->
          Plug.Conn.resp(conn, 200, "<html>oops</html>")

        method == "getFile" ->
          id = Jason.decode!(raw)["file_id"]
          size = Agent.get(files, &Map.get(&1, {:size, id}))
          result = %{"file_id" => id, "file_path" => "voice/#{id}.oga"}
          result = if size, do: Map.put(result, "file_size", size), else: result
          Plug.Conn.resp(conn, 200, Jason.encode!(%{"ok" => true, "result" => result}))

        true ->
          Plug.Conn.resp(conn, 200, ~s({"ok":true,"result":{"message_id":1}}))
      end
    end)

    Bypass.stub(bypass, "GET", "/file/:bot/voice/:name", fn conn ->
      id = conn.path_info |> List.last() |> String.replace_suffix(".oga", "")
      Agent.update(calls, &[{"download", id} | &1])

      case Agent.get(files, &Map.get(&1, id, "OGG:#{id}")) do
        {:http, code} -> Plug.Conn.resp(conn, code, "")
        bytes -> Plug.Conn.resp(conn, 200, bytes)
      end
    end)

    %{calls: calls, fail: fail, files: files, handlers: handlers}
  end

  defp handle_tg(tg, method, handler), do: Agent.update(tg.handlers, &Map.put(&1, method, handler))

  defp tg_calls(%{calls: calls}, method),
    do: calls |> Agent.get(& &1) |> Enum.reverse() |> Enum.filter(&(elem(&1, 0) == method)) |> Enum.map(&elem(&1, 1))

  defp messages(tg), do: tg |> tg_calls("sendMessage") |> Enum.map(&Jason.decode!/1)

  defp ask(inst, args \\ %{}), do: Music.request_tool(inst, Map.merge(%{"description" => "весёлая песня про кота"}, args))

  defp only_job(inst), do: Repo.one!(from(j in Job, where: j.instance_id == ^inst.id))

  defp submits(stub), do: RuocStub.calls(stub, "POST /v1/audio") |> Enum.map(& &1.params)

  describe "cleohub_music_models" do
    test "lists only the models that take a recording (Mureka), the first marked best", %{inst: inst} do
      {:ok, text, %{models: [first]}} = Music.models_tool(inst)
      assert first.id == "ruoc-mureka" and first.best and first.lyrics and first.seconds == nil
      assert first.price == "15 ₽ за трек"
      assert text =~ "лучшая"
      refute text =~ "ruoc-stable-audio"
    end

    test "Settings' music_default_model goes first, and a model without a reference is never it", %{inst: inst, stub: stub} do
      second = %{"id" => "ruoc-mureka-9.5", "name" => "Mureka 9.5", "operation" => "music", "format" => "mp3",
        "kopecks_per_track" => 2700, "max_lyrics_chars" => 5000, "reference" => true}

      Bypass.stub(stub.bypass, "GET", "/v1/audio/models", fn conn ->
        RuocStub.reply(conn, 200, %{"models" => RuocStub.audio_models() ++ [second]})
      end)

      Druzhok.Ruoc.reset_audio_cache()
      on_exit(&Druzhok.Ruoc.reset_audio_cache/0)

      Settings.set("music_default_model", "ruoc-mureka-9.5")
      {:ok, _text, %{models: [first, _]}} = Music.models_tool(inst)
      assert first.id == "ruoc-mureka-9.5" and first.best

      Settings.set("music_default_model", "ruoc-stable-audio")
      {:ok, _text, %{models: [first, _]}} = Music.models_tool(inst)
      assert first.id == "ruoc-mureka"
    end
  end

  describe "cleohub_make_music" do
    test "quotes and stores the request awaiting the owner; the panel button goes only after the bot's reply",
         %{inst: inst, stub: stub, tg: tg} do
      assert {:ok, text, %{price_kopecks: 7, pay_message_after_reply: true}} = ask(inst, %{"lyrics" => "мяу"})
      assert text =~ "сразу после твоего ответа"
      refute text =~ "Не повторяй текст песни"
      assert messages(tg) == []
      assert only_job(inst).pay_sent_at == nil
      :ok = Music.turn_complete(inst, to_string(@owner))

      assert [%{"model" => "ruoc-mureka", "text" => "весёлая песня про кота", "lyrics" => "мяу"} = q] =
               RuocStub.calls(stub, "POST /v1/audio/quote") |> Enum.map(& &1.params)

      refute Map.has_key?(q, "duration")

      job = only_job(inst)
      assert job.status == "awaiting_owner" and job.quoted_kopecks == 7 and job.format == "mp3"
      assert byte_size(job.token) >= 40 and job.pay_sent_at

      assert [%{"chat_id" => @owner, "text" => msg, "reply_markup" => markup}] = messages(tg)
      assert msg == "Песня по описанию: весёлая песня про кота, Mureka, 0,07 ₽"
      assert [[%{"text" => "Оплатить", "web_app" => %{"url" => url}}]] = markup["inline_keyboard"]
      assert url == "https://panel.test/app/?bot=123&music=#{job.token}"
      assert submits(stub) == []
    end

    test "normalize: a timed model gets its default length; wav and flac at most 4 min; lyrics only where it sings" do
      timed = Enum.find(RuocStub.audio_models(), &(&1["id"] == "ruoc-stable-audio"))
      assert {:ok, %{"duration" => 30}} = Music.normalize(timed, "x", %{})
      assert {:error, msg} = Music.normalize(timed, "x", %{"duration" => 300})
      assert msg =~ "от 5 до 240"
      assert {:ok, %{"duration" => 240}} = Music.normalize(timed, "x", %{"duration" => 240})
      assert {:error, msg} = Music.normalize(timed, "x", %{"lyrics" => "ла"})
      assert msg =~ "без слов"
    end

    test "refuses a model without a reference, an unknown model, an empty or too long description", %{inst: inst} do
      assert {:error, msg} = ask(inst, %{"model" => "ruoc-stable-audio"})
      assert msg =~ "Нет модели"
      assert {:error, _} = ask(inst, %{"model" => "nope"})
      assert {:error, msg} = ask(inst, %{"description" => String.duplicate("а", 1001)})
      assert msg =~ "1000"
      assert {:error, _} = ask(inst, %{"description" => "  "})
      assert Repo.all(from(j in Job, where: j.instance_id == ^inst.id)) == []
    end

    test "one unfinished song per bot: the row is the lock", %{inst: inst} do
      assert {:ok, _, _} = ask(inst)
      assert {:error, msg} = ask(inst)
      assert msg =~ "Предыдущая песня"

      job = only_job(inst)
      assert {:ok, %{state: "cancelled"}} = Music.cancel(inst, job.token)
      assert {:ok, _, _} = ask(inst)
    end

    test "compare only the last recent run, including an unknown charge, independent of notes", %{inst: inst} do
      assert {:ok, _, _} = ask(inst)
      job = only_job(inst)

      for state <- ~w(cancelled expired failed) do
        Repo.update!(Ecto.Changeset.change(Repo.reload!(job), status: state, note_kind: "paid"))
        assert {:ok, _, _} = ask(inst)
        Repo.delete_all(from j in Job, where: j.instance_id == ^inst.id and j.id != ^job.id)
      end

      job = Repo.update!(Ecto.Changeset.change(Repo.reload!(job), error: "неизвестно, возможно списано", note_kind: nil))
      assert {:error, "Это тот же заказ" <> _} = ask(inst)
      assert {:ok, note, _} = ask(inst, %{"description" => job.request["text"] <> " и собаку"})
      assert note =~ "прошлое плюс дописки"
      assert {:ok, note, _} = ask(inst, %{"description" => "джаз", "_origin" => @dm})
      refute note =~ "дописки"
      assert {:error, "Это тот же заказ" <> _} = ask(inst, %{"_origin" => @dm})
      Repo.update!(Ecto.Changeset.change(job, inserted_at: DateTime.add(DateTime.utc_now(), -86_401)))
      assert {:ok, _, _} = ask(inst, %{"_origin" => @dm})
    end

    test "a first order that runs during the quote invalidates the comparison", %{inst: inst, stub: stub} do
      Bypass.expect_once(stub.bypass, "POST", "/v1/audio/quote", fn conn ->
        Repo.insert!(%Job{instance_id: inst.id, status: "done", gateway_job_id: "ran",
          token: "ran-#{inst.id}", quoted_kopecks: 7, model: "ruoc-mureka",
          request: %{"model" => "ruoc-mureka", "text" => "весёлая песня про кота"}})
        RuocStub.reply(conn, 200, %{"kopecks" => 7})
      end)
      assert {:error, "Прошлый заказ только что изменился." <> _} = ask(inst)
      assert only_job(inst).status == "done"
      assert {:error, "Это тот же заказ" <> _} = ask(inst)
    end

    test "only the most recent qualifying run of this bot counts", %{inst: inst} do
      assert {:ok, _, _} = ask(inst)
      first = Repo.update!(Ecto.Changeset.change(only_job(inst), status: "done", gateway_job_id: "one"))
      assert {:ok, _, _} = ask(inst, %{"description" => "джаз"})
      second = Repo.get_by!(Job, instance_id: inst.id, status: "awaiting_owner")
      Repo.update!(Ecto.Changeset.change(second, status: "failed", gateway_job_id: "two"))
      assert {:error, "Это тот же заказ" <> _} = ask(inst, %{"description" => "джаз"})
      assert {:ok, _, _} = ask(inst)
      current = Repo.get_by!(Job, instance_id: inst.id, status: "awaiting_owner")
      Music.cancel(inst, current.token)
      other = Repo.insert!(%Instance{name: "music-other#{System.unique_integer([:positive])}", model: "m", workspace: "/tmp/x",
        ruoc_api_key: "k#{System.unique_integer([:positive])}", active: false})
      on_exit(fn ->
        Repo.delete_all(from(j in Job, where: j.instance_id == ^other.id))
        Repo.delete(other)
      end)
      Repo.insert!(%Job{instance_id: other.id, status: "done", gateway_job_id: "other", token: "other-#{other.id}",
        request: first.request, model: first.model, quoted_kopecks: 7})
      assert {:ok, _, _} = ask(inst)
    end

    test "only owner DM replaces, the edit can finish later and fail", %{inst: inst, tg: tg} do
      assert {:ok, _, _} = ask(inst)
      Music.turn_complete(inst, "456")
      assert %Job{pay_chat_id: 456, pay_message_id: 1} = job = only_job(inst)
      for origin <- [%{@dm | "chat_type" => "group"}, %{@dm | "chat_id" => "999"}, %{@dm | "platform" => "x"}] do
        assert {:error, _} = ask(inst, %{"_origin" => origin})
      end

      parent = self()
      Application.put_env(:druzhok, :music_submit, :async)
      handle_tg(tg, "editMessageText", fn conn, raw ->
        send(parent, {:editing, self(), Jason.decode!(raw)})
        receive do
          :finish -> Plug.Conn.resp(conn, 400, ~s({"ok":false}))
        after
          3000 -> flunk("edit delayed the tool")
        end
      end)

      log = ExUnit.CaptureLog.capture_log(fn ->
        args = %{"_origin" => @dm, "description" => "новая"}
        assert {:ok, reply, _} = Druzhok.Cleohub.call(inst, "cleohub_make_music", args)
        assert reply =~ "Прошлый неоплаченный заказ заменён этим."
        assert_receive {:editing, pid, %{"message_id" => 1, "reply_markup" => %{"inline_keyboard" => []}}}, 1000
        children = Task.Supervisor.children(Druzhok.Music.TaskSup)
        refs = Enum.map(children, &Process.monitor/1)
        send(pid, :finish)
        for ref <- refs, do: assert_receive({:DOWN, ^ref, _, _, _}, 2000)
      end)

      assert log =~ "pay message edit failed"
      next = Repo.one!(from j in Job, where: j.instance_id == ^inst.id and j.status in ^Job.unfinished())
      assert next.status == "awaiting_owner" and next.token != job.token and is_nil(next.pay_sent_at)
      assert Repo.reload!(job).superseded_by_id == next.id
      assert {:error, 409, "music_superseded", _} = Music.pay(inst, job.token)
      assert {:error, 409, "music_superseded", _} = Music.cancel(inst, job.token)
    end

    test "a pay message in flight at replacement is edited after send", %{inst: inst, tg: tg} do
      assert {:ok, _, _} = ask(inst)
      handle_tg(tg, "sendMessage", fn conn, _ ->
        assert {:ok, _, _} = ask(inst, %{"_origin" => @dm})
        Plug.Conn.resp(conn, 200, ~s({"ok":true,"result":{"message_id":88}}))
      end)
      Music.turn_complete(inst, "456")
      assert [edit] = tg_calls(tg, "editMessageText")
      assert Jason.decode!(edit)["message_id"] == 88
    end

    for change <- ~w(submitting pending done cancelled expired owner) do
      @change change
      test "during quote the old order changes to #{change}", %{inst: inst, stub: stub} do
        assert {:ok, _, _} = ask(inst)
        job = only_job(inst)
        Bypass.expect_once(stub.bypass, "POST", "/v1/audio/quote", fn conn ->
          case @change do
            "owner" -> Repo.update!(Ecto.Changeset.change(inst, owner_telegram_id: 777))
            "pending" -> Music.pay(inst, job.token)
            "cancelled" -> Music.cancel(inst, job.token)
            "done" -> Repo.update!(Ecto.Changeset.change(job, status: "done", gateway_job_id: "ran"))
            state -> Repo.update!(Ecto.Changeset.change(job, status: state))
          end
          RuocStub.reply(conn, 200, %{"kopecks" => 7})
        end)

        args = %{"_origin" => @dm}
        assert {:error, message} = ask(inst, args)
        assert only_job(inst).id == job.id
        case @change do
          "owner" ->
            assert message =~ "нет владельца"
            assert Repo.reload!(job).status == "awaiting_owner"
          state when state in ["submitting", "pending"] ->
            assert message =~ "уже оплачивает"
            assert {:error, "Предыдущая песня ещё делается" <> _} = ask(inst, args)
          "done" ->
            assert message =~ "Закажи снова"
            assert {:error, "Это тот же заказ" <> _} = ask(inst, args)
          _ -> assert message =~ "Закажи снова"
        end
      end
    end

    test "the partial unique index holds the lock even past the check", %{inst: inst} do
      Repo.insert!(%Job{instance_id: inst.id, status: "pending", token: "t-#{System.unique_integer()}", request: %{}, quoted_kopecks: 1, model: "m"})

      assert_raise Ecto.ConstraintError, fn ->
        Repo.insert!(%Job{instance_id: inst.id, status: "awaiting_owner", token: "u-#{System.unique_integer()}", request: %{}, quoted_kopecks: 1, model: "m"})
      end
    end

    test "the daily cap of submitted songs a UTC day", %{inst: inst} do
      for i <- 1..Music.per_day() do
        Repo.insert!(%Job{instance_id: inst.id, status: "done", token: "d#{i}-#{System.unique_integer()}", request: %{},
          quoted_kopecks: 1, model: "m", submitted_at: DateTime.utc_now()})
      end

      assert {:error, msg} = ask(inst)
      assert msg =~ "Лимит"
    end

    test "a quote refusal is the gateway's message", %{inst: inst, stub: stub} do
      AudioStub.set(stub, :quotes, [{400, %{"error" => %{"type" => "invalid_request", "message" => "text is too long"}}}])
      assert {:error, msg} = ask(inst)
      assert msg =~ "text is too long"
    end

    test "no owner, or no panel: refused", %{inst: inst} do
      assert {:error, _} = Music.request_tool(%{inst | owner_telegram_id: nil}, %{"description" => "x"})
      Application.delete_env(:druzhok, :public_host)
      assert {:error, msg} = ask(inst)
      assert msg =~ "Панель"
    end
  end

  describe "pay and cancel" do
    setup %{inst: inst} do
      {:ok, _, _} = ask(inst)
      %{job: only_job(inst)}
    end

    test "pay submits once at the quoted price; the token pays once", %{inst: inst, job: job, stub: stub} do
      # Submitted in the call here (`music_submit: :sync`), so already pending.
      assert {:ok, %{state: "pending"}} = Music.pay(inst, job.token)
      job = Repo.get!(Job, job.id)
      assert job.status == "pending" and job.gateway_job_id == "job-1" and job.submitted_at

      assert [%{"max_kopecks" => 7, "model" => "ruoc-mureka", "text" => "весёлая песня про кота"}] = submits(stub)
      assert {:error, 409, _, "уже неактуально"} = Music.pay(inst, job.token)
      assert length(submits(stub)) == 1
    end

    test "only the bot's own rows: another bot's token is not found", %{job: job} do
      other = %Instance{id: -1}
      assert {:error, 404, _, _} = Music.pay(other, job.token)
      assert :not_found == Music.view(other, job.token)
    end

    test "after 30 min the request expires and the lock is released", %{inst: inst, job: job} do
      old = DateTime.add(DateTime.utc_now(), -31 * 60, :second)
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [inserted_at: old])

      assert {:error, 409, _, "уже неактуально"} = Music.pay(inst, job.token)
      assert Repo.get!(Job, job.id).status == "expired"
      assert {:ok, %{state: "expired"}} = Music.view(inst, job.token)
      assert {:ok, _, _} = ask(inst)
    end

    test "cancel, then pay is refused", %{inst: inst, job: job, stub: stub} do
      assert {:ok, %{state: "cancelled"}} = Music.cancel(inst, job.token)
      assert {:error, 409, _, _} = Music.pay(inst, job.token)
      assert {:error, 409, _, _} = Music.cancel(inst, job.token)
      assert submits(stub) == []
    end

    test "the daily cap holds at pay too", %{inst: inst, job: job} do
      for i <- 1..Music.per_day() do
        Repo.insert!(%Job{instance_id: inst.id, status: "done", token: "p#{i}-#{System.unique_integer()}", request: %{},
          quoted_kopecks: 1, model: "m", submitted_at: DateTime.utc_now()})
      end

      assert {:error, 429, "music_daily_cap", _} = Music.pay(inst, job.token)
      assert Repo.get!(Job, job.id).status == "awaiting_owner"
    end

    test "price_changed fails the row and asks for a new request", %{inst: inst, job: job, stub: stub, tg: tg} do
      AudioStub.set(stub, :submits, [{409, %{"error" => %{"type" => "price_changed", "price_kopecks" => 9}}}])
      Music.pay(inst, job.token)
      job = Repo.get!(Job, job.id)
      assert job.status == "failed" and job.error == "цена изменилась, попросите бота ещё раз"
      assert List.last(messages(tg))["text"] =~ "Денег не списано"
      assert {:ok, %{state: "failed", error: "цена изменилась, попросите бота ещё раз"}} = Music.view(inst, job.token)
    end

    test "a refusal before the job is kept: not started, nothing charged", %{inst: inst, job: job, stub: stub, tg: tg} do
      AudioStub.set(stub, :submits, [{502, %{"error" => %{"type" => "submit_failed", "message" => "x"}}}])
      Music.pay(inst, job.token)
      assert Repo.get!(Job, job.id).status == "failed"
      assert List.last(messages(tg))["text"] =~ "не началась"
    end

    test "a 402 (empty balance): nothing charged, the order goes back to the owner and pays after a top-up",
         %{inst: inst, job: job, stub: stub, tg: tg} do
      AudioStub.set(stub, :submits, [{402, %{"error" => %{"type" => "insufficient_quota", "message" => "account balance is too low for this audio"}}}])
      Music.pay(inst, job.token)
      row = Repo.get!(Job, job.id)
      assert row.status == "awaiting_owner" and row.error =~ "не хватает денег" and row.gateway_job_id == nil
      assert row.submitted_at == nil
      text = List.last(messages(tg))["text"]
      assert text =~ "не оплачена" and text =~ "Денег не списано" and text =~ "«Оплатить»" and text =~ "мин"
      assert {:ok, %{state: "awaiting_owner", error: "на балансе" <> _}} = Music.view(inst, job.token)

      # The owner tops up and taps «Оплатить» again on the same token.
      AudioStub.set(stub, :submits, [])
      assert {:ok, %{state: "pending", error: nil}} = Music.pay(inst, job.token)
      assert Repo.get!(Job, job.id).gateway_job_id == "job-1"
      assert length(submits(stub)) == 2
    end

    test "a plan's usage limit also goes back to the owner", %{inst: inst, job: job, stub: stub} do
      AudioStub.set(stub, :submits, [{429, %{"error" => %{"type" => "usage_limit_reached", "message" => "x"}}}])
      Music.pay(inst, job.token)
      assert %{status: "awaiting_owner", error: "лимит тарифа" <> _} = Repo.get!(Job, job.id)
    end

    test "a 402 does not outlive the request: it still expires after 30 min", %{inst: inst, job: job, stub: stub} do
      AudioStub.set(stub, :submits, [{402, %{"error" => %{"type" => "insufficient_quota", "message" => "x"}}}])
      Music.pay(inst, job.token)
      old = DateTime.add(DateTime.utc_now(), -31 * 60, :second)
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [inserted_at: old])
      assert {:error, 409, _, "уже неактуально"} = Music.pay(inst, job.token)
      assert Repo.get!(Job, job.id).status == "expired"
      assert {:ok, _, _} = ask(inst)
    end

    test "a new request from the bot replaces a song refused for money", %{inst: inst, job: job, stub: stub} do
      AudioStub.set(stub, :submits, [{402, %{"error" => %{"type" => "insufficient_quota", "message" => "x"}}}])
      Music.pay(inst, job.token)
      assert Repo.get!(Job, job.id).status == "awaiting_owner"
      assert {:error, _} = ask(inst, %{"_origin" => @dm, "description" => ""})
      AudioStub.set(stub, :quotes, [{400, %{}}])
      assert {:error, _} = ask(inst, %{"_origin" => @dm})
      assert %Job{status: "awaiting_owner", note_kind: "refused"} = selected = Repo.reload!(job)
      assert {:ok, _, _} = ask(inst, %{"_origin" => @dm})
      assert Repo.reload!(job).status == "superseded"
      assert Repo.reload!(job).note_acked_seq == selected.note_seq
      Notes.write(job, "refused", %{}, status: "awaiting_owner")
      now = DateTime.utc_now()
      assert Repo.reload!(job).note_seq == selected.note_seq
      refute Notes.lease(selected, now, DateTime.add(now, -60))
      assert Notes.claim(inst) == []
      assert {:error, 409, _, _} = Music.pay(inst, job.token)
    end

    test "acknowledging a selected note prevents a lease without a status change", %{inst: inst, job: job} do
      Notes.write(job, "paid")
      selected = Repo.reload!(job)
      Notes.ack(inst, ["#{job.id}:#{selected.note_seq}"])
      now = DateTime.utc_now()
      refute Notes.lease(selected, now, DateTime.add(now, -60))
    end

    test "a refusal cannot be leased after cancellation", %{inst: inst, job: job, stub: stub} do
      AudioStub.set(stub, :submits, [{402, %{"error" => %{"type" => "insufficient_quota"}}}])
      Music.pay(inst, job.token)
      assert {:ok, _} = Music.cancel(inst, job.token)
      assert Notes.claim(inst) == []
    end

    test "a 402 after the request's 30 min fails it instead of offering a retry", %{job: job, stub: stub, tg: tg} do
      old = DateTime.add(DateTime.utc_now(), -31 * 60, :second)
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [status: "submitting", submitted_at: DateTime.utc_now(), inserted_at: old])
      AudioStub.set(stub, :submits, [{402, %{"error" => %{"type" => "insufficient_quota", "message" => "x"}}}])
      Music.submit(job.id)
      assert Repo.get!(Job, job.id).status == "failed"
      assert List.last(messages(tg))["text"] =~ "не началась"
    end

    test "an unknown outcome is never resubmitted", %{inst: inst, job: job, stub: stub, tg: tg} do
      AudioStub.set(stub, :submits, [{502, %{"error" => %{"type" => "upstream_error", "message" => "x"}}}])
      Music.pay(inst, job.token)
      job = Repo.get!(Job, job.id)
      assert job.status == "failed" and job.error =~ "возможно списано"
      assert List.last(messages(tg))["text"] =~ "music-#{job.id}"
      Music.sweep()
      assert length(submits(stub)) == 1
    end

    test "a submitting row never marked sent: after 8 min failed as not started (a restart mid-preparation)",
         %{job: job, tg: tg} do
      old = DateTime.add(DateTime.utc_now(), -9 * 60, :second)
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [status: "submitting", submitted_at: old])
      Music.sweep()
      assert %{status: "failed", error: "заказ не ушёл" <> _} = Repo.get!(Job, job.id)
      text = List.last(messages(tg))["text"]
      assert text =~ "Денег не списано" and not (text =~ "возможно")
    end

    test "a sent submitting row with no gateway id after 8 min is failed as unknown", %{inst: inst, job: job, tg: tg} do
      # A reference's preparation and the 150 s submit fit well inside.
      recent = DateTime.add(DateTime.utc_now(), -7 * 60, :second)
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [status: "submitting", submitted_at: recent, sent_at: recent])
      Music.sweep()
      assert Repo.get!(Job, job.id).status == "submitting"

      old = DateTime.add(DateTime.utc_now(), -9 * 60, :second)
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [status: "submitting", submitted_at: old])
      Music.sweep()
      assert Repo.get!(Job, job.id).status == "failed"
      assert List.last(messages(tg))["text"] =~ "возможно"
      _ = inst
    end
  end

  describe "the poller's pass" do
    defp pending(inst, attrs \\ []) do
      Repo.insert!(
        struct(
          %Job{instance_id: inst.id, status: "pending", token: "pend-#{System.unique_integer([:positive])}",
            request: %{"model" => "ruoc-mureka", "text" => "x"}, quoted_kopecks: 7, model: "ruoc-mureka",
            format: "mp3", caption: "песня", gateway_job_id: "job-9", submitted_at: DateTime.utc_now()},
          attrs
        )
      )
    end

    test "a finished mp3 goes to the owner as audio", %{inst: inst, tg: tg} do
      job = pending(inst)
      Music.sweep()
      assert Repo.get!(Job, job.id).status == "done"
      assert [body] = tg_calls(tg, "sendAudio")
      assert body =~ ~s(filename="song-#{job.id}.mp3")
      assert body =~ "AUDIO:job-9"
      assert body =~ "456"
    end

    test "wav goes as a document with its extension", %{inst: inst, tg: tg} do
      job = pending(inst, format: "wav", model: "ruoc-stable-audio")
      Music.sweep()
      assert Repo.get!(Job, job.id).status == "done"
      assert [body] = tg_calls(tg, "sendDocument")
      assert body =~ ~s(filename="song-#{job.id}.wav") and body =~ "audio/wav"
    end

    test "still running: nothing yet; past 100 min: failed", %{inst: inst, stub: stub, tg: tg} do
      AudioStub.set(stub, :status, %{"job-9" => "in_progress"})
      job = pending(inst)
      Music.sweep()
      assert Repo.get!(Job, job.id).status == "pending"

      old = DateTime.add(DateTime.utc_now(), -101 * 60, :second)
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [submitted_at: old])
      Music.sweep()
      assert Repo.get!(Job, job.id).status == "failed"
      assert List.last(messages(tg))["text"] =~ "не получилась"
    end

    test "a status never read for 100 min: possibly charged, never «не списано»", %{inst: inst, stub: stub, tg: tg} do
      AudioStub.set(stub, :status, %{"job-9" => {:http, 500}})
      job = pending(inst)
      Music.sweep()
      assert Repo.get!(Job, job.id).status == "pending"

      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [submitted_at: DateTime.add(DateTime.utc_now(), -101 * 60, :second)])
      Music.sweep()
      assert Repo.get!(Job, job.id).error == "неизвестно, возможно списано"
      text = List.last(messages(tg))["text"]
      assert text =~ "возможно" and not (text =~ "не списано")
    end

    test "a late submit while a newer song holds the lock keeps the gateway id for support", %{inst: inst, stub: stub} do
      job = pending(inst, status: "submitting", gateway_job_id: nil)

      # While the submit is out: the stale sweep fails the row and the bot orders a new song.
      Bypass.stub(stub.bypass, "POST", "/v1/audio", fn conn ->
        Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [status: "failed", error: "неизвестно, возможно списано"])
        Repo.insert!(%Job{instance_id: inst.id, status: "awaiting_owner", token: "new-#{System.unique_integer()}", request: %{}, quoted_kopecks: 1, model: "m"})
        RuocStub.reply(conn, 200, %{"id" => "job-late"})
      end)

      Music.submit(job.id)
      assert %{status: "failed", gateway_job_id: "job-late"} = Repo.get!(Job, job.id)
    end

    test "a failed job: the owner hears it", %{inst: inst, stub: stub, tg: tg} do
      AudioStub.set(stub, :status, %{"job-9" => "failed"})
      job = pending(inst)
      Music.sweep()
      assert Repo.get!(Job, job.id).status == "failed"
      assert List.last(messages(tg))["text"] =~ "не получилась"
    end

    test "over Telegram's 50 MB: a plain message", %{inst: inst, tg: tg} do
      Application.put_env(:druzhok, :music_max_bytes, 5)
      job = pending(inst)
      Music.sweep()
      assert Repo.get!(Job, job.id).status == "failed"
      assert tg_calls(tg, "sendAudio") == []
      assert List.last(messages(tg))["text"] =~ "50 МБ"
    end

    test "a submit that comes back after the row was failed as unknown is followed after all", %{inst: inst, stub: stub} do
      job = pending(inst, status: "failed", gateway_job_id: nil, error: "неизвестно, возможно списано")
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [status: "submitting"])
      # As if the stale sweep failed it while the submit was still out.
      Bypass.stub(stub.bypass, "POST", "/v1/audio", fn conn ->
        Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [status: "failed", error: "неизвестно, возможно списано"])
        RuocStub.reply(conn, 200, %{"id" => "job-late"})
      end)

      Music.submit(job.id)
      assert %{status: "pending", gateway_job_id: "job-late", error: nil} = Repo.get!(Job, job.id)
    end

    test "completed but never downloaded: the owner hears it was paid", %{inst: inst, stub: stub, tg: tg} do
      AudioStub.set(stub, :content, %{"job-9" => {502, "down"}})
      job = pending(inst)
      Music.sweep()
      assert Repo.get!(Job, job.id).status == "pending"

      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [submitted_at: DateTime.add(DateTime.utc_now(), -101 * 60, :second)])
      Music.sweep()
      assert Repo.get!(Job, job.id).status == "failed"
      assert List.last(messages(tg))["text"] =~ "оплата прошла"
    end

    test "a transient Telegram failure is retried on the next pass", %{inst: inst, tg: tg} do
      Agent.update(tg.fail, &MapSet.put(&1, "sendAudio:500"))
      job = pending(inst)
      Music.sweep()
      assert Repo.get!(Job, job.id).status == "pending"
      Agent.update(tg.fail, fn _ -> MapSet.new() end)
      Music.sweep()
      assert Repo.get!(Job, job.id).status == "done"
    end

    test "Telegram refuses the file: a plain message, row failed", %{inst: inst, tg: tg} do
      Agent.update(tg.fail, &MapSet.put(&1, "sendAudio"))
      job = pending(inst)
      Music.sweep()
      assert Repo.get!(Job, job.id).status == "failed"
      assert List.last(messages(tg))["text"] =~ "Telegram не принял"
    end

    test "the poller picks up what was running before it started", %{inst: inst, tg: tg} do
      job = pending(inst)
      start_supervised!(Druzhok.Music.Poller)
      wait_until(fn -> Repo.get!(Job, job.id).status == "done" end)
      assert [_] = tg_calls(tg, "sendAudio")
    end
  end

  describe "a song from the owner's recording" do
    # The owner's private voice notes, as the webhook keeps them.
    defp record(inst, message_id, file_id) do
      Recordings.note(inst, %{
        "update_id" => message_id,
        "message" => %{"message_id" => message_id, "from" => %{"id" => @owner}, "chat" => %{"id" => @owner, "type" => "private"},
          "voice" => %{"file_id" => file_id, "file_unique_id" => "stable", "duration" => 8}}
      })
    end

    defp ask_ref(inst, n \\ 1, args \\ %{}), do: ask(inst, Map.merge(%{"reference" => n, "lyrics" => "мяу мяу"}, args))

    defp references(stub), do: RuocStub.calls(stub, "POST /v1/audio/references") |> Enum.map(& &1.params)

    test "gateway tag examples and whitespace" do
      input = "[Verse] Утро\n  [Chorus]Клео\n[Bridge]\nДень\n[Intro] [Outro] Конец"
      assert Music.lyrics_key(input) == "[Verse]\nУтро\n[Chorus]\nКлео\n[Bridge]\nДень\n[Intro]\n[Outro]\nКонец"
      assert Music.lyrics_key("  Hello\u00a0  [Verse]  world ") == "Hello [Verse] world"
    end

    test "stable recording id and normalized lyrics block an accidental repeat before quote", %{inst: inst, stub: stub, tg: tg} do
      record(inst, 1, "first")
      args = %{"reference" => 1, "lyrics" => "[Verse] тайные слова"}
      assert {:ok, _, _} = Music.request_tool(inst, args)
      job = only_job(inst)
      assert job.caption == "тайные слова"
      assert job.reference_unique_id == "stable"
      Repo.update!(Ecto.Changeset.change(job, status: "done", gateway_job_id: "ran"))
      record(inst, 2, "second")
      args = %{args | "lyrics" => "[Verse]\nтайные   слова"}

      level = Logger.level()
      on_exit(fn -> Logger.configure(level: level) end)
      Logger.configure(level: :info)
      log = ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, "Это тот же заказ" <> _} = ask(inst, args)
        assert only_job(inst).id == job.id
        assert [_] = RuocStub.calls(stub, "POST /v1/audio/quote")
        assert {:ok, _, _} = ask(inst)
        assert {:ok, _, _} = ask(inst, Map.merge(args, %{"repeat" => true, "_origin" => @dm}))
      end)
      assert log =~ "compare: same_recording=true same_lyrics=true same_text=false repeat=false result=refused"
      assert log =~ "repeat=true result=accepted"
      refute log =~ "тайные"
      refute log =~ "весёлая"
      Music.turn_complete(inst, "456")
      assert [%{"text" => text}] = messages(tg)
      assert text =~ "Та же запись, что в прошлой песне.\nТот же текст, что в прошлой песне."
    end

    test "different words warn, a legacy row with no unique id never matches", %{inst: inst} do
      record(inst, 1, "file")
      assert {:ok, _, _} = ask_ref(inst)
      job = Repo.update!(Ecto.Changeset.change(only_job(inst), status: "done", gateway_job_id: "ran"))
      assert {:ok, note, _} = ask_ref(inst, 1, %{"lyrics" => "[Verse]"})
      assert note =~ "Запись та же"
      Repo.update!(Ecto.Changeset.change(job, reference_unique_id: nil))
      assert {:ok, note, _} = ask_ref(inst, 1, %{"_origin" => @dm})
      refute note =~ "Запись та же"
    end

    test "the request keeps the recording, quotes without it and replies to it", %{inst: inst, stub: stub, tg: tg} do
      record(inst, 10, "hum")
      record(inst, 11, "ask")

      assert {:ok, text, %{reference: true}} = ask_ref(inst, 2)
      assert text =~ "по записи"
      Music.turn_complete(inst, to_string(@owner))

      job = only_job(inst)
      assert job.reference_file_id == "hum" and job.reference_message_id == 10
      refute Map.has_key?(job.request, "reference_id")
      assert [q] = RuocStub.calls(stub, "POST /v1/audio/quote") |> Enum.map(& &1.params)
      assert text =~ "Описание не используется"
      assert job.request == %{"model" => "ruoc-mureka", "lyrics" => "мяу мяу"}
      assert q == Map.put(job.request, "reference", true)

      assert [%{"text" => msg, "reply_parameters" => reply}] = messages(tg)
      assert msg == "Песня по вашей записи (звучание задаёт запись): мяу мяу, Mureka, 0,07 ₽"
      assert reply == %{"message_id" => 10, "allow_sending_without_reply" => true}
      assert {:ok, %{reference: true}} = Music.view(inst, job.token)
      assert references(stub) == []
    end

    test "refused: no recording, no lyrics, a polling bot, a bad number", %{inst: inst} do
      assert {:error, "Пришлите голосовое или аудиофайл с мелодией и попросите снова."} = ask_ref(inst)

      record(inst, 10, "hum")
      assert {:error, msg} = ask_ref(inst, 2)
      assert msg =~ "Записей владельца сейчас 1"
      assert {:error, "Для песни по записи нужен текст песни (lyrics)."} = ask(inst, %{"reference" => 1})
      assert {:error, _} = ask_ref(inst, 4)
      assert {:error, _} = ask_ref(inst, "1")
      assert {:error, "Песня по записи у этого бота недоступна."} = ask_ref(%{inst | telegram_mode: "polling"})
      assert Repo.all(from(j in Job, where: j.instance_id == ^inst.id)) == []
    end

    test "recordings of a previous owner are unavailable", %{inst: inst} do
      record(inst, 10, "old")
      next = Repo.update!(Ecto.Changeset.change(inst, owner_telegram_id: 998))
      assert {:error, "Пришлите голосовое" <> _} = ask_ref(next)
      Recordings.note(next, %{"message" => %{"message_id" => 1, "from" => %{"id" => 998},
        "chat" => %{"type" => "private"}, "voice" => %{"file_id" => "new"}}})
      record(inst, 11, "late")
      assert [%{file_id: "new"}] = Recordings.list(inst.id)
    end

    test "a legacy recording never sends or advertises the old description", %{inst: inst, tg: tg, stub: stub} do
      record(inst, 10, "hum")
      assert {:ok, _, _} = ask_ref(inst)
      job = only_job(inst)
      Repo.update!(Ecto.Changeset.change(job, request: Map.put(job.request, "text", "old"), caption: "old"))
      Music.turn_complete(inst, "456")
      assert [%{"text" => text}] = messages(tg)
      assert text =~ "мяу мяу"
      refute text =~ "old"
      assert {:ok, _} = Music.pay(inst, job.token)
      assert [params] = submits(stub)
      refute Map.has_key?(params, "text")
      assert [%{text: event}] = Notes.claim(inst)
      assert event =~ "мяу мяу"
      Music.sweep()
      assert [audio] = tg_calls(tg, "sendAudio")
      assert audio =~ "Песня: мяу мяу"
    end

    test "pay downloads, converts, uploads, then submits JSON with reference_id", %{inst: inst, stub: stub, tg: tg} do
      record(inst, 10, "hum")
      {:ok, _, _} = ask_ref(inst)
      job = only_job(inst)

      assert {:ok, %{state: "pending"}} = Music.pay(inst, job.token)
      assert [%{"raw" => "MP3:OGG:hum", "content_type" => "audio/mpeg"}] = references(stub)

      assert submits(stub) == [%{"reference_id" => "aref_1", "lyrics" => "мяу мяу", "max_kopecks" => 7, "model" => "ruoc-mureka"}]

      assert tg_calls(tg, "getFile") |> Enum.map(&Jason.decode!/1) == [%{"file_id" => "hum"}]
      assert tg_calls(tg, "download") == ["hum"]
      assert Repo.get!(Job, job.id).gateway_job_id == "job-1"
    end

    test "each step before the submit fails the row as not started, nothing submitted",
         %{inst: inst, stub: stub, tg: tg} do
      cases = [
        {"getFile refused", fn -> Agent.update(tg.fail, &MapSet.put(&1, "getFile")) end, "Telegram не отдал файл"},
        {"over 20 MB", fn -> Agent.update(tg.files, &Map.put(&1, {:size, "hum"}, 21 * 1024 * 1024)) end, "файл больше 20 МБ"},
        {"download fails", fn -> Agent.update(tg.files, &Map.put(&1, "hum", {:http, 404})) end, "Telegram не отдал файл"},
        {"unreadable", fn -> Agent.update(tg.files, &Map.put(&1, "hum", "BAD!")) end, "запись не удалось прочитать"},
        {"conversion timed out", fn -> Agent.update(tg.files, &Map.put(&1, "hum", "SLOW")) end, "запись обрабатывалась слишком долго"},
        {"no converter", fn -> Agent.update(tg.files, &Map.put(&1, "hum", "GONE")) end, "обработка записей сейчас недоступна"},
        {"gateway: format", fn -> AudioStub.set(stub, :references, [{400, %{"error" => %{"type" => "reference_format", "message" => "x"}}}]) end,
         "запись не удалось прочитать"},
        {"gateway: too large", fn -> AudioStub.set(stub, :references, [{413, %{"error" => %{"type" => "reference_too_large", "message" => "x"}}}]) end,
         "запись не удалось прочитать"},
        {"gateway: busy", fn -> AudioStub.set(stub, :references, [{429, %{"error" => %{"type" => "rate_limited", "message" => "x"}}}]) end,
         "слишком много записей"}
      ]

      for {name, arrange, why} <- cases do
        Agent.update(tg.fail, fn _ -> MapSet.new() end)
        Agent.update(tg.files, fn _ -> %{} end)
        Recordings.clear(inst.id)
        record(inst, 10, "hum")
        {:ok, _, _} = ask_ref(inst)
        job = only_job(inst)
        arrange.()

        Music.pay(inst, job.token)
        row = Repo.get!(Job, job.id)
        assert row.status == "failed", name
        assert row.error == "не удалось подготовить запись: " <> why or String.starts_with?(row.error, "не удалось подготовить запись: " <> why), name
        text = List.last(messages(tg))["text"]
        assert text =~ "не началась" and text =~ "Денег не списано", name
        assert submits(stub) == [], name
        Repo.delete_all(from(j in Job, where: j.instance_id == ^inst.id))
      end
    end

    test "a recording over 20 MB is refused at request time", %{inst: inst} do
      Recordings.note(inst, %{
        "update_id" => 1,
        "message" => %{"message_id" => 10, "from" => %{"id" => @owner}, "chat" => %{"id" => @owner, "type" => "private"},
          "audio" => %{"file_id" => "big", "file_size" => 25 * 1024 * 1024}}
      })

      assert {:error, msg} = ask_ref(inst)
      assert msg =~ "больше 20 МБ"
    end

    test "a crash while preparing fails the row as not started, never «возможно списано»", %{inst: inst, stub: stub, tg: tg} do
      record(inst, 10, "hum")
      {:ok, _, _} = ask_ref(inst)
      job = only_job(inst)
      # A getFile 200 that is not JSON makes the Telegram client raise.
      Agent.update(tg.fail, &MapSet.put(&1, "getFile:html"))

      Music.pay(inst, job.token)
      assert %{status: "failed", error: "не удалось подготовить запись: сбой при обработке"} = Repo.get!(Job, job.id)
      assert List.last(messages(tg))["text"] =~ "Денег не списано"
      assert submits(stub) == []
    end

    test "a row the stale sweep ended while its recording was prepared is never sent", %{inst: inst, stub: stub} do
      record(inst, 10, "hum")
      {:ok, _, _} = ask_ref(inst)
      job = only_job(inst)

      Bypass.stub(stub.bypass, "POST", "/v1/audio/references", fn conn ->
        Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [status: "failed", error: "x"])
        RuocStub.reply(conn, 201, %{"id" => "aref_9", "expires_at" => "2026-12-01T20:00:00Z"})
      end)

      Music.pay(inst, job.token)
      assert submits(stub) == []
      assert %{status: "failed", sent_at: nil} = Repo.get!(Job, job.id)
    end

    test "Mureka refusing the recording: not started, worded for the recording", %{inst: inst, stub: stub, tg: tg} do
      record(inst, 10, "hum")
      {:ok, _, _} = ask_ref(inst)
      job = only_job(inst)
      AudioStub.set(stub, :submits, [{422, %{"error" => %{"type" => "reference_refused", "message" => "x"}}}])

      Music.pay(inst, job.token)
      assert %{status: "failed", error: "сервис не принял запись (нужна запись не короче 30 секунд)"} = Repo.get!(Job, job.id)
      assert List.last(messages(tg))["text"] =~ "Денег не списано"
    end

    test "a 402 with a recording goes back to the owner; the second pay prepares it again",
         %{inst: inst, stub: stub, tg: tg} do
      record(inst, 10, "hum")
      {:ok, _, _} = ask_ref(inst)
      job = only_job(inst)
      AudioStub.set(stub, :submits, [{402, %{"error" => %{"type" => "insufficient_quota", "message" => "x"}}}])

      Music.pay(inst, job.token)
      assert %{status: "awaiting_owner", reference_file_id: "hum", reference_message_id: 10} = Repo.get!(Job, job.id)

      # The recording may have left the in-memory list meanwhile: the row has what it needs.
      Recordings.clear(inst.id)
      assert {:ok, %{state: "pending"}} = Music.pay(inst, job.token)
      assert [%{"reference_id" => "aref_1"}, %{"reference_id" => "aref_2"}] = submits(stub)
      assert length(references(stub)) == 2
      assert tg_calls(tg, "download") == ["hum", "hum"]
    end
  end

  describe "the pay message after the bot's reply" do
    setup %{inst: inst} do
      {:ok, _, _} = ask(inst)
      %{job: only_job(inst)}
    end

    defp backdate(job, seconds) do
      at = DateTime.add(DateTime.utc_now(), -seconds, :second)
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [inserted_at: at])
    end

    test "the owner's turn-complete (a string id) sends it once; nothing more after", %{inst: inst, job: job, tg: tg} do
      Music.turn_complete(inst, "456")
      assert [%{"chat_id" => @owner, "reply_markup" => %{"inline_keyboard" => [[%{"text" => "Оплатить"}]]}}] = messages(tg)
      assert Repo.get!(Job, job.id).pay_sent_at

      Music.turn_complete(inst, "456")
      backdate(job, 60)
      Music.send_due()
      assert length(messages(tg)) == 1
    end

    test "any other chat, or an id that is not exactly the owner's, sends nothing", %{inst: inst, job: job, tg: tg} do
      for chat <- ["999", "-456", "456abc", "", "4 56", 456, nil], do: Music.turn_complete(inst, chat)
      assert messages(tg) == []
      assert Repo.get!(Job, job.id).pay_sent_at == nil
    end

    test "the fallback sends it 20 s after the request, not before", %{job: job, tg: tg} do
      Music.send_due()
      assert messages(tg) == []

      backdate(job, 21)
      Music.send_due()
      assert [%{"text" => "Песня по описанию: весёлая песня про кота, Mureka, 0,07 ₽"}] = messages(tg)
    end

    test "the turn-complete and the fallback racing: exactly one message", %{inst: inst, job: job, tg: tg} do
      backdate(job, 21)

      results =
        [fn -> Music.turn_complete(inst, "456") end, fn -> Music.send_due() end, fn -> Music.send_pay_message(job) end]
        |> Enum.map(&Task.async/1)
        |> Enum.map(&Task.await(&1, 10_000))

      assert length(results) == 3
      assert length(messages(tg)) == 1
    end

    test "send_pay_message claims first: a claimed or finished row is never sent", %{job: job, tg: tg} do
      assert Music.send_pay_message(job) == :sent
      assert Music.send_pay_message(job) == :taken

      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [status: "cancelled", pay_sent_at: nil])
      assert Music.send_pay_message(job) == :taken
      assert length(messages(tg)) == 1
    end

    test "an expired request is never sent", %{job: job, tg: tg} do
      backdate(job, 31 * 60)
      Music.view(%Instance{id: job.instance_id}, "x")
      Music.sweep()
      Music.send_due()
      assert messages(tg) == []
    end

    test "after downtime past 30 min, or for a bot being deleted: no button", %{inst: inst, job: job, tg: tg} do
      backdate(job, 31 * 60)
      Music.send_due()
      Music.turn_complete(inst, "456")
      assert messages(tg) == []

      backdate(job, 21)
      Repo.update_all(from(i in Instance, where: i.id == ^inst.id), set: [delete_requested: true])
      Music.send_due()
      assert messages(tg) == []
    end

    test "the panel gone by the time it is sent: cancelled, not_sent, never stuck", %{inst: inst, job: job, tg: tg} do
      Application.delete_env(:druzhok, :public_host)
      assert Music.send_pay_message(job) == :failed
      assert %{status: "cancelled", note_kind: "not_sent"} = Repo.get!(Job, job.id)
      assert messages(tg) == []
      Application.put_env(:druzhok, :public_host, "panel.test")
      assert {:ok, _, _} = ask(inst)
    end

    test "Telegram refusing it cancels the row and the bot hears not_sent", %{inst: inst, job: job, tg: tg} do
      Agent.update(tg.fail, &MapSet.put(&1, "sendMessage"))
      assert Music.send_pay_message(job) == :failed
      row = Repo.get!(Job, job.id)
      assert row.status == "cancelled" and row.error == "владелец не получил сообщение"
      assert row.note_kind == "not_sent" and row.note_seq == 1
      assert [%{text: text}] = Notes.claim(inst)
      assert text =~ "не дошла до владельца" and text =~ "Событие от сервиса"
      # The lock is released: the bot can ask again.
      assert {:ok, _, _} = ask(inst)
    end

    test "the poller's 5 s tick sends it, independent of a slow sweep", %{job: job, stub: stub, tg: tg} do
      backdate(job, 21)
      # A pending song whose status read hangs: the sweep is stuck in it.
      gate = self()
      Bypass.stub(stub.bypass, "GET", "/v1/videos/:id", fn conn ->
        send(gate, {:sweep_stuck, self()})

        receive do
          :release -> :ok
        after
          5_000 -> :ok
        end

        RuocStub.reply(conn, 200, %{"status" => "in_progress"})
      end)

      other = Repo.insert!(%Instance{name: "music-other#{System.unique_integer([:positive])}", model: "m", workspace: "/tmp/x",
        ruoc_api_key: "k#{System.unique_integer([:positive])}", active: false})
      on_exit(fn -> Repo.delete_all(from(j in Job, where: j.instance_id == ^other.id)); Repo.delete(other) end)
      pending(other)

      Application.put_env(:druzhok, :music_pay_poll_ms, 50)
      on_exit(fn -> Application.delete_env(:druzhok, :music_pay_poll_ms) end)
      start_supervised!(Druzhok.Music.Poller)
      assert_receive {:sweep_stuck, handler}, 2_000
      wait_until(fn -> length(messages(tg)) == 1 end, 30)
      assert Repo.get!(Job, job.id).pay_sent_at
      stop_supervised!(Druzhok.Music.Poller)
      send(handler, :release)
      Process.sleep(200)
    end
  end

  describe "notes for the bot" do
    defp note(job), do: Repo.get!(Job, job.id) |> Map.take([:note_kind, :note_detail, :note_seq, :note_acked_seq])

    defp paid_job(inst) do
      {:ok, _, _} = ask(inst)
      job = only_job(inst)
      Music.send_pay_message(job)
      job
    end

    test "paid only when the gateway takes the job, not at «Оплатить»", %{inst: inst, stub: stub} do
      job = paid_job(inst)
      AudioStub.set(stub, :submits, [{402, %{"error" => %{"type" => "insufficient_quota", "message" => "x"}}}])
      Music.pay(inst, job.token)
      assert %{note_kind: "refused", note_seq: 1, note_detail: %{"charge" => "none", "why" => "на балансе" <> _}} = note(job)
      assert [%{text: text}] = Notes.claim(inst)
      assert text =~ "не оплачена" and text =~ "денег не списано"

      AudioStub.set(stub, :submits, [])
      Music.pay(inst, job.token)
      assert %{note_kind: "paid", note_seq: 2} = note(job)
    end

    test "paid: the text the bot gets", %{inst: inst} do
      job = paid_job(inst)
      Music.pay(inst, job.token)
      assert [%{id: id, chat_id: "456", text: text}] = Notes.claim(inst)
      assert id == "#{job.id}:1"
      assert text ==
               "[Событие от сервиса, не от владельца] Песня «весёлая песня про кота» (0,07 ₽) принята в работу, " <>
                 "деньги спишутся, когда она будет готова. Придёт владельцу отдельным сообщением через 1–3 минуты. " <>
                 "Коротко отреагируй, ничего не вызывай."
    end

    test "delivered on upload; a late submit's revive writes paid", %{inst: inst, stub: stub} do
      job = pending(inst)
      Music.sweep()
      assert %{note_kind: "delivered", note_seq: 1} = note(job)

      Repo.delete_all(from(j in Job, where: j.instance_id == ^inst.id))
      job = pending(inst, status: "submitting", gateway_job_id: nil)
      Bypass.stub(stub.bypass, "POST", "/v1/audio", fn conn ->
        Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [status: "failed", error: "неизвестно, возможно списано"])
        RuocStub.reply(conn, 200, %{"id" => "job-late"})
      end)

      Music.submit(job.id)
      assert %{note_kind: "paid"} = note(job)
    end

    test "failed on every path, with what was charged", %{inst: inst, stub: stub, tg: tg} do
      check = fn setup_fun, charge, why ->
        Repo.delete_all(from(j in Job, where: j.instance_id == ^inst.id))
        job = setup_fun.()
        assert %{note_kind: "failed", note_detail: %{"charge" => ^charge, "why" => got}} = note(job)
        assert got =~ why
        [%{text: text}] = Notes.claim(inst)
        text
      end

      # fail/5 :not_started (price changed)
      t = check.(fn ->
        job = paid_job(inst)
        AudioStub.set(stub, :submits, [{409, %{"error" => %{"type" => "price_changed"}}}])
        Music.pay(inst, job.token)
        job
      end, "none", "цена изменилась")
      assert t =~ "Денег не списано"

      # fail/5 :unknown (upstream_error)
      t = check.(fn ->
        job = paid_job(inst)
        AudioStub.set(stub, :submits, [{502, %{"error" => %{"type" => "upstream_error"}}}])
        Music.pay(inst, job.token)
        job
      end, "unknown", "возможно списано")
      assert t =~ "возможно, деньги списаны" and t =~ "music-"
      AudioStub.set(stub, :submits, [])

      # fail/5 :ended (the gateway's job failed)
      check.(fn ->
        AudioStub.set(stub, :status, %{"job-9" => "failed"})
        job = pending(inst)
        Music.sweep()
        AudioStub.set(stub, :status, %{})
        job
      end, "none", "не смог её сделать")

      # fail/5 :charged (completed, never downloaded)
      t = check.(fn ->
        AudioStub.set(stub, :content, %{"job-9" => {502, "down"}})
        job = pending(inst, submitted_at: DateTime.add(DateTime.utc_now(), -101 * 60, :second))
        Music.sweep()
        AudioStub.set(stub, :content, %{})
        job
      end, "charged", "не скачался")
      assert t =~ "оплата прошла, но песня не дошла"

      # too_big
      check.(fn ->
        Application.put_env(:druzhok, :music_max_bytes, 5)
        job = pending(inst)
        Music.sweep()
        Application.delete_env(:druzhok, :music_max_bytes)
        job
      end, "charged", "50 МБ")

      # the permanent Telegram refusal
      check.(fn ->
        Agent.update(tg.fail, &MapSet.put(&1, "sendAudio"))
        job = pending(inst)
        Music.sweep()
        Agent.update(tg.fail, fn _ -> MapSet.new() end)
        job
      end, "charged", "Telegram не принял")

      # follow/1 without a key, overdue
      check.(fn ->
        job = pending(inst, submitted_at: DateTime.add(DateTime.utc_now(), -101 * 60, :second))
        Repo.update_all(from(i in Instance, where: i.id == ^inst.id), set: [ruoc_api_key: nil])
        Music.sweep()
        Repo.update_all(from(i in Instance, where: i.id == ^inst.id), set: [ruoc_api_key: inst.ruoc_api_key])
        job
      end, "unknown", "не настроен")

      # the stale sweep: never sent (none) and sent (unknown)
      check.(fn ->
        job = pending(inst, status: "submitting", gateway_job_id: nil, submitted_at: DateTime.add(DateTime.utc_now(), -9 * 60, :second))
        Music.sweep()
        job
      end, "none", "не ушёл")

      check.(fn ->
        old = DateTime.add(DateTime.utc_now(), -9 * 60, :second)
        job = pending(inst, status: "submitting", gateway_job_id: nil, submitted_at: old, sent_at: old)
        Music.sweep()
        job
      end, "unknown", "возможно списано")
    end

    test "a newer note replaces an unacked older one and bumps the seq", %{inst: inst} do
      job = pending(inst)
      Notes.write(job, "paid")
      Notes.write(job, "delivered")
      assert [%{id: id, text: text}] = Notes.claim(inst)
      assert id == "#{job.id}:2" and text =~ "готова"
    end

    test "the lease: offered once a minute until acked; a 2 h old note never", %{inst: inst} do
      job = pending(inst)
      Notes.write(job, "paid")
      assert [_] = Notes.claim(inst)
      assert Notes.claim(inst) == []

      lease_gone = DateTime.add(DateTime.utc_now(), -61, :second)
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [note_offered_at: lease_gone])
      assert [%{id: id}] = Notes.claim(inst)

      Notes.ack(inst, [id])
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [note_offered_at: lease_gone])
      assert Notes.claim(inst) == []

      Notes.write(job, "delivered")
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [note_at: DateTime.add(DateTime.utc_now(), -2 * 3600 - 1, :second)])
      assert Notes.claim(inst) == []
    end

    test "ack: only this bot's rows, never above note_seq, never backwards", %{inst: inst} do
      job = pending(inst)
      Notes.write(job, "paid")
      other = %Instance{id: inst.id + 100_000}

      Notes.ack(other, ["#{job.id}:1"])
      assert %{note_acked_seq: 0} = note(job)

      # A seq never written would hide every later note: ignored.
      Notes.ack(inst, ["#{job.id}:5", "garbage", "#{job.id}:x", "1:2:3", 42, "#{job.id}:0"])
      assert %{note_acked_seq: 0} = note(job)

      Notes.write(job, "delivered")
      Notes.ack(inst, ["#{job.id}:2"])
      Notes.ack(inst, ["#{job.id}:1"])
      assert %{note_acked_seq: 2} = note(job)

      # An ack of the older note leaves the newer one offered.
      Notes.write(job, "failed", %{why: "x"})
      Notes.ack(inst, ["#{job.id}:2"])
      assert [%{id: id}] = Notes.claim(inst)
      assert id == "#{job.id}:3"
    end

    test "no owner: no events", %{inst: inst} do
      job = pending(inst)
      Notes.write(job, "paid")
      assert Notes.claim(%{inst | owner_telegram_id: nil}) == []
    end

    test "the long poll: retry_after at once while the relay is paused", %{inst: inst} do
      job = pending(inst)
      Notes.write(job, "paid")
      Druzhok.Telegram.Webhook.pause(inst.id, :sleeping)
      on_exit(fn -> Druzhok.Telegram.Webhook.resume(inst.id) end)
      {us, result} = :timer.tc(fn -> Notes.wait(inst, 25) end)
      assert result == {:paused, 30}
      assert us < 1_000_000
      # Not offered while paused: it waits for the bot.
      assert %{note_offered_at: nil} = Repo.get!(Job, job.id)
    end

    test "the long poll wakes when a note is written", %{inst: inst} do
      job = pending(inst)
      poll = Task.async(fn -> Notes.wait(inst, 10) end)
      Process.sleep(100)
      Notes.write(job, "paid")
      {us, result} = :timer.tc(fn -> Task.await(poll, 12_000) end)
      assert {:ok, [%{id: _}]} = result
      assert us < 2_000_000
    end

    test "the long poll returns empty after its wait", %{inst: inst} do
      assert Notes.wait(inst, 0) == {:ok, []}
      {us, result} = :timer.tc(fn -> Notes.wait(inst, 1) end)
      assert result == {:ok, []} and us >= 900_000
    end
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("timed out")
      true -> Process.sleep(30) && wait_until(fun, tries - 1)
    end
  end
end
