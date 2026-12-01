defmodule Druzhok.MusicTest do
  @moduledoc "Songs: the bot asks, the owner pays in the panel, the poller delivers (voice-music spec, «Music»)."
  # async: false: app env, Settings rows and shared instance rows.
  use ExUnit.Case, async: false

  import Ecto.Query
  alias Druzhok.{AudioStub, Instance, Music, Repo, RuocStub, Settings}
  alias Druzhok.Music.{Job, Recordings}

  @token "123:abc"
  @owner 456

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
    {:ok, files} = Agent.start(fn -> %{} end)
    prev = Application.get_env(:druzhok, :telegram_api_base)
    Application.put_env(:druzhok, :telegram_api_base, "http://localhost:#{bypass.port}")

    on_exit(fn ->
      Agent.stop(calls)
      Agent.stop(fail)
      Agent.stop(files)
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

    %{calls: calls, fail: fail, files: files}
  end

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

    test "a submitting row never marked sent: after 8 min failed as not started (a restart mid-preparation)",
         %{inst: inst, job: job, tg: tg} do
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
          "voice" => %{"file_id" => file_id, "duration" => 8}}
      })
    end

    defp ask_ref(inst, n \\ 1, args \\ %{}), do: ask(inst, Map.merge(%{"reference" => n, "lyrics" => "мяу мяу"}, args))

    defp references(stub), do: RuocStub.calls(stub, "POST /v1/audio/references") |> Enum.map(& &1.params)

    test "the request keeps the recording, quotes without it and replies to it", %{inst: inst, stub: stub, tg: tg} do
      record(inst, 10, "hum")
      record(inst, 11, "ask")

      assert {:ok, text, %{reference: true}} = ask_ref(inst, 2)
      assert text =~ "по записи"

      job = only_job(inst)
      assert job.reference_file_id == "hum" and job.reference_message_id == 10
      refute Map.has_key?(job.request, "reference_id")
      assert [q] = RuocStub.calls(stub, "POST /v1/audio/quote") |> Enum.map(& &1.params)
      refute Map.has_key?(q, "reference_id")

      assert [%{"text" => msg, "reply_parameters" => reply}] = messages(tg)
      assert msg == "Песня по этой записи: весёлая песня про кота, Mureka, 0,07 ₽"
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

    test "pay downloads, converts, uploads, then submits JSON with reference_id", %{inst: inst, stub: stub, tg: tg} do
      record(inst, 10, "hum")
      {:ok, _, _} = ask_ref(inst)
      job = only_job(inst)

      assert {:ok, %{state: "pending"}} = Music.pay(inst, job.token)
      assert [%{"raw" => "MP3:OGG:hum", "content_type" => "audio/mpeg"}] = references(stub)

      assert [%{"reference_id" => "aref_1", "lyrics" => "мяу мяу", "max_kopecks" => 7, "model" => "ruoc-mureka"}] =
               submits(stub)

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

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("timed out")
      true -> Process.sleep(30) && wait_until(fun, tries - 1)
    end
  end
end
