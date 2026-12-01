defmodule Druzhok.MusicTest do
  @moduledoc "Songs: the bot asks, the owner pays in the panel, the poller delivers (voice-music spec, «Music»)."
  # async: false: app env, Settings rows and shared instance rows.
  use ExUnit.Case, async: false

  import Ecto.Query
  alias Druzhok.{AudioStub, Instance, Music, Repo, RuocStub, Settings}
  alias Druzhok.Music.Job

  @token "123:abc"
  @owner 456

  setup do
    stub = RuocStub.start() |> AudioStub.start()
    telegram = telegram_stub()

    for {k, v} <- [public_host: "panel.test", music_submit: :sync],
        do: Application.put_env(:druzhok, k, v)

    n = System.unique_integer([:positive])

    inst =
      Repo.insert!(%Instance{
        name: "music#{n}",
        model: "m",
        workspace: "/tmp/music#{n}/workspace",
        telegram_token: @token,
        owner_telegram_id: @owner,
        ruoc_api_key: "ruoc_key_music#{n}",
        active: false
      })

    on_exit(fn ->
      for k <- [:public_host, :music_submit, :music_max_bytes], do: Application.delete_env(:druzhok, k)
      Settings.set("music_default_model", "")
      Repo.delete_all(from(j in Job, where: j.instance_id == ^inst.id))
      Repo.delete_all(from(i in Instance, where: i.id == ^inst.id))
    end)

    %{stub: stub, tg: telegram, inst: inst}
  end

  # Telegram on Bypass: every call recorded as {method, raw body}.
  defp telegram_stub do
    bypass = Bypass.open()
    {:ok, calls} = Agent.start(fn -> [] end)
    {:ok, fail} = Agent.start(fn -> MapSet.new() end)
    prev = Application.get_env(:druzhok, :telegram_api_base)
    Application.put_env(:druzhok, :telegram_api_base, "http://localhost:#{bypass.port}")

    on_exit(fn ->
      Agent.stop(calls)
      Agent.stop(fail)
      if prev, do: Application.put_env(:druzhok, :telegram_api_base, prev), else: Application.delete_env(:druzhok, :telegram_api_base)
    end)

    Bypass.stub(bypass, "POST", "/:bot/:method", fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 100_000_000)
      method = List.last(conn.path_info)
      Agent.update(calls, &[{method, raw} | &1])

      cond do
        Agent.get(fail, &MapSet.member?(&1, method)) ->
          Plug.Conn.resp(conn, 400, ~s({"ok":false,"error_code":400,"description":"Bad Request"}))

        Agent.get(fail, &MapSet.member?(&1, method <> ":500")) ->
          Plug.Conn.resp(conn, 502, ~s({"ok":false,"error_code":502,"description":"Bad Gateway"}))

        true ->
          Plug.Conn.resp(conn, 200, ~s({"ok":true,"result":{"message_id":1}}))
      end
    end)

    %{calls: calls, fail: fail}
  end

  defp tg_calls(%{calls: calls}, method),
    do: calls |> Agent.get(& &1) |> Enum.reverse() |> Enum.filter(&(elem(&1, 0) == method)) |> Enum.map(&elem(&1, 1))

  defp messages(tg), do: tg |> tg_calls("sendMessage") |> Enum.map(&Jason.decode!/1)

  defp ask(inst, args \\ %{}), do: Music.request_tool(inst, Map.merge(%{"description" => "весёлая песня про кота"}, args))

  defp only_job(inst), do: Repo.one!(from(j in Job, where: j.instance_id == ^inst.id))

  defp submits(stub), do: RuocStub.calls(stub, "POST /v1/audio") |> Enum.map(& &1.params)

  describe "cleohub_music_models" do
    test "lists the music models, ruoc's first marked best, with price texts", %{inst: inst} do
      {:ok, text, %{models: [first, second]}} = Music.models_tool(inst)
      assert first.id == "ruoc-mureka" and first.best and first.lyrics and first.seconds == nil
      assert second.id == "ruoc-stable-audio" and not second.best and second.seconds == %{min: 5, max: 300}
      assert first.price == "15 ₽ за трек"
      assert second.price == "0,10 ₽ за секунду (30 с — 3 ₽)"
      assert text =~ "лучшая"
    end

    test "Settings' music_default_model goes first", %{inst: inst} do
      Settings.set("music_default_model", "ruoc-stable-audio")
      {:ok, _text, %{models: [first, _]}} = Music.models_tool(inst)
      assert first.id == "ruoc-stable-audio" and first.best
    end
  end

  describe "cleohub_make_music" do
    test "quotes, stores the request awaiting the owner and sends them the panel button",
         %{inst: inst, stub: stub, tg: tg} do
      assert {:ok, text, %{price_kopecks: 7}} = ask(inst, %{"lyrics" => "мяу"})
      assert text =~ "Отправила владельцу"

      assert [%{"model" => "ruoc-mureka", "text" => "весёлая песня про кота", "lyrics" => "мяу"} = q] =
               RuocStub.calls(stub, "POST /v1/audio/quote") |> Enum.map(& &1.params)

      refute Map.has_key?(q, "duration")

      job = only_job(inst)
      assert job.status == "awaiting_owner" and job.quoted_kopecks == 7 and job.format == "mp3"
      assert byte_size(job.token) >= 40

      assert [%{"chat_id" => @owner, "text" => msg, "reply_markup" => markup}] = messages(tg)
      assert msg == "Песня: весёлая песня про кота, Mureka, 0,07 ₽"
      assert [[%{"text" => "Оплатить", "web_app" => %{"url" => url}}]] = markup["inline_keyboard"]
      assert url == "https://panel.test/app/?bot=123&music=#{job.token}"
      assert submits(stub) == []
    end

    test "a timed model gets its default length; wav and flac at most 4 min", %{inst: inst, stub: stub} do
      assert {:ok, _, _} = ask(inst, %{"model" => "ruoc-stable-audio"})
      assert only_job(inst).request["duration"] == 30
      Repo.delete_all(from(j in Job, where: j.instance_id == ^inst.id))

      assert {:error, msg} = ask(inst, %{"model" => "ruoc-stable-audio", "duration" => 300})
      assert msg =~ "от 5 до 240"
      assert {:ok, _, _} = ask(inst, %{"model" => "ruoc-stable-audio", "duration" => 240})
      assert [_, %{"duration" => 240}] = RuocStub.calls(stub, "POST /v1/audio/quote") |> Enum.map(& &1.params)
    end

    test "refuses lyrics on an instrumental model, an unknown model, an empty description", %{inst: inst} do
      assert {:error, msg} = ask(inst, %{"model" => "ruoc-stable-audio", "lyrics" => "ла"})
      assert msg =~ "без слов"
      assert {:error, _} = ask(inst, %{"model" => "nope"})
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

    test "the partial unique index holds the lock even past the check", %{inst: inst} do
      Repo.insert!(%Job{instance_id: inst.id, status: "pending", token: "t-#{System.unique_integer()}", request: %{}, quoted_kopecks: 1, model: "m"})

      assert_raise Ecto.ConstraintError, fn ->
        Repo.insert!(%Job{instance_id: inst.id, status: "awaiting_owner", token: "u-#{System.unique_integer()}", request: %{}, quoted_kopecks: 1, model: "m"})
      end
    end

    test "10 submitted songs a UTC day", %{inst: inst} do
      for i <- 1..10 do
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
      for i <- 1..10 do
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
      assert {:ok, _, _} = ask(inst)
      assert Repo.get!(Job, job.id).status == "expired"
      assert {:error, 409, _, _} = Music.pay(inst, job.token)
    end

    test "a 402 after the request's 30 min fails it instead of offering a retry", %{inst: inst, job: job, stub: stub, tg: tg} do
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

    test "a submitting row with no gateway id after 5 min is failed as unknown", %{inst: inst, job: job, tg: tg} do
      recent = DateTime.add(DateTime.utc_now(), -3 * 60, :second)
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [status: "submitting", submitted_at: recent])
      Music.sweep()
      assert Repo.get!(Job, job.id).status == "submitting"

      old = DateTime.add(DateTime.utc_now(), -6 * 60, :second)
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

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("timed out")
      true -> Process.sleep(30) && wait_until(fun, tries - 1)
    end
  end
end
