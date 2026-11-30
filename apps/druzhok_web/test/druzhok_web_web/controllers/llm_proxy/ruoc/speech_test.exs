defmodule DruzhokWebWeb.LlmProxy.Ruoc.SpeechTest do
  @moduledoc "POST /v1/audio/speech over ruoc's audio jobs (voice-music spec, «Speech proxy»)."
  use DruzhokWebWeb.RuocProxyCase

  alias Druzhok.{AudioStub, Repo, RuocStub}

  @body %{"model" => "gpt-4o-mini-tts", "voice" => "alloy", "input" => "Привет, как дела?", "response_format" => "opus"}

  setup %{stub: stub} do
    Application.put_env(:druzhok_web, :speech_poll_ms, 5)
    Application.put_env(:druzhok_web, :speech_wait_ms, 300)
    Druzhok.Speech.Jobs.reset()

    on_exit(fn ->
      Application.delete_env(:druzhok_web, :speech_poll_ms)
      Application.delete_env(:druzhok_web, :speech_wait_ms)
    end)

    %{stub: AudioStub.start(stub)}
  end

  defp speak(conn, body \\ @body, key \\ nil) do
    conn = if key, do: put_req_header(conn, "x-idempotency-key", key), else: conn
    post(conn, "/v1/audio/speech", body)
  end

  defp submits(stub), do: RuocStub.calls(stub, "POST /v1/audio") |> Enum.map(& &1.params)
  defp quotes(stub), do: RuocStub.calls(stub, "POST /v1/audio/quote") |> Enum.map(& &1.params)

  defp set_pair(instance, model, voice) do
    instance |> Ecto.Changeset.change(tts_model: model, tts_voice: voice) |> Repo.update!()
  end

  test "quote, submit at that price, poll, download: the bytes come back", %{conn: conn, stub: stub, instance: instance} do
    AudioStub.set(stub, :status, %{"job-1" => ["pending", "in_progress", "completed"]})
    conn = speak(conn)

    assert conn.status == 200
    assert conn.resp_body == "AUDIO:job-1"
    assert get_resp_header(conn, "content-type") == ["audio/mpeg"]
    assert get_resp_header(conn, "x-should-retry") == []

    # hermes's model and voice are ignored: the catalogue's first speech model and its default voice.
    assert [%{"model" => "ruoc-tts-fast", "voice" => "alice", "text" => "Привет, как дела?"} = q] = quotes(stub)
    refute Map.has_key?(q, "speed") or Map.has_key?(q, "style")
    assert [%{"max_kopecks" => 7, "model" => "ruoc-tts-fast"}] = submits(stub)

    assert [log] = usage_logs(instance)
    assert log.request_type == "tts" and log.provider == "ruoc" and log.cost_cents == 0
    assert log.model == "ruoc-tts-fast"
    assert log.prompt_tokens == String.length(@body["input"])
  end

  test "the bot's own voice; instructions become style and speed is clamped where the model takes them",
       %{conn: conn, stub: stub, instance: instance} do
    set_pair(instance, "ruoc-tts-fast", "boris")
    body = Map.merge(@body, %{"instructions" => "весело", "speed" => 3.5})
    assert speak(conn, body).status == 200
    assert [%{"model" => "ruoc-tts-fast", "voice" => "boris", "style" => "весело", "speed" => 2.0}] = submits(stub)
  end

  test "a model without style or speed gets neither", %{conn: conn, stub: stub, instance: instance} do
    set_pair(instance, "ruoc-tts-plain", "vera")
    assert speak(conn, Map.merge(@body, %{"instructions" => "весело", "speed" => 1.5})).status == 200
    assert [s] = submits(stub)
    assert s["voice"] == "vera"
    refute Map.has_key?(s, "style") or Map.has_key?(s, "speed")
  end

  test "an unlisted pair falls to Settings' default, an unlisted default to the catalogue's first",
       %{conn: conn, stub: stub, instance: instance} do
    set_pair(instance, "ruoc-tts-fast", "nobody")
    Druzhok.Settings.set("tts_default_model", "ruoc-tts-plain")
    Druzhok.Settings.set("tts_default_voice", "vera")
    assert speak(conn, @body, "k1").status == 200
    assert [%{"model" => "ruoc-tts-plain", "voice" => "vera"}] = submits(stub)

    Druzhok.Settings.set("tts_default_model", "gone")
    assert speak(build_conn() |> authed(instance), @body, "k2").status == 200
    assert [_, %{"model" => "ruoc-tts-fast", "voice" => "alice"}] = submits(stub)
  end

  test "a model without a voice speaks in its default voice", %{conn: conn, stub: stub, instance: instance} do
    set_pair(instance, "ruoc-tts-plain", nil)
    assert speak(conn).status == 200
    assert [%{"model" => "ruoc-tts-plain", "voice" => "vera"}] = submits(stub)
  end

  test "no catalogue: the stored pair goes through, without speed or style",
       %{conn: conn, stub: stub, instance: instance} do
    Bypass.stub(stub.bypass, "GET", "/v1/audio/models", fn c -> RuocStub.reply(c, 500, %{}) end)
    Druzhok.Ruoc.reset_audio_cache()
    set_pair(instance, "ruoc-tts-fast", "boris")

    assert speak(conn, Map.merge(@body, %{"instructions" => "весело", "speed" => 1.5})).status == 200
    assert [s] = submits(stub)
    assert s["model"] == "ruoc-tts-fast" and s["voice"] == "boris"
    refute Map.has_key?(s, "style") or Map.has_key?(s, "speed")
  end

  test "no catalogue and nothing stored: 503", %{conn: conn, stub: stub} do
    Bypass.stub(stub.bypass, "GET", "/v1/audio/models", fn c -> RuocStub.reply(c, 500, %{}) end)
    Druzhok.Ruoc.reset_audio_cache()
    assert json_response(speak(conn), 503)["error"]["message"] == "Text-to-speech not configured"
    assert submits(stub) == []
  end

  test "a text over max_chars is spoken in pieces at sentence ends, joined in order; style is dropped",
       %{conn: conn, stub: stub, instance: instance} do
    set_pair(instance, "ruoc-tts-short", "gleb")
    text = "Первое предложение тут. Второе предложение здесь! Третье?"
    conn = speak(conn, Map.merge(@body, %{"input" => text, "instructions" => "тихо"}))

    assert conn.status == 200
    sent = submits(stub)
    assert Enum.map(sent, & &1["text"]) == ["Первое предложение тут.", "Второе предложение здесь! Третье?"]
    assert Enum.all?(sent, &(not Map.has_key?(&1, "style")))
    assert conn.resp_body == "AUDIO:job-1AUDIO:job-2"
  end

  test "input + style over max_chars drops the style but keeps one piece", %{conn: conn, stub: stub, instance: instance} do
    set_pair(instance, "ruoc-tts-short", "gleb")
    assert speak(conn, Map.merge(@body, %{"input" => String.duplicate("а", 38), "instructions" => "тихо"})).status == 200
    assert [s] = submits(stub)
    refute Map.has_key?(s, "style")
  end

  test "a retry with the same idempotency key resumes the job and never submits again",
       %{conn: conn, stub: stub, instance: instance} do
    AudioStub.set(stub, :status, %{"job-1" => "pending"})
    first = speak(conn, @body, "idem-1")
    assert first.status == 504
    assert get_resp_header(first, "x-should-retry") == ["false"]
    assert length(submits(stub)) == 1

    AudioStub.set(stub, :status, %{"job-1" => "completed"})
    second = speak(build_conn() |> authed(instance), @body, "idem-1")
    assert second.status == 200
    assert second.resp_body == "AUDIO:job-1"
    assert length(submits(stub)) == 1
    assert length(quotes(stub)) == 1

    # A new key is a new answer.
    assert speak(build_conn() |> authed(instance), @body, "idem-2").status == 200
    assert length(submits(stub)) == 2
  end

  test "a retry of a split request submits only the pieces never submitted",
       %{conn: conn, stub: stub, instance: instance} do
    set_pair(instance, "ruoc-tts-short", "gleb")
    text = "Первое предложение тут. Второе предложение здесь!"
    AudioStub.set(stub, :status, %{"job-2" => "pending"})
    assert speak(conn, Map.put(@body, "input", text), "idem-split").status == 504
    assert length(submits(stub)) == 2

    AudioStub.set(stub, :status, %{})
    again = speak(build_conn() |> authed(instance), Map.put(@body, "input", text), "idem-split")
    assert again.status == 200 and again.resp_body == "AUDIO:job-1AUDIO:job-2"
    assert length(submits(stub)) == 2
    # The first piece's bytes were kept: it is not downloaded again.
    assert length(RuocStub.calls(stub, "GET /v1/videos/:id/content/0")) == 2
  end

  test "price_changed re-quotes once inside the proxy", %{conn: conn, stub: stub} do
    AudioStub.set(stub, :submits, [{409, %{"error" => %{"type" => "price_changed", "price_kopecks" => 9}}}])
    AudioStub.set(stub, :quotes, [{200, %{"kopecks" => 7}}, {200, %{"kopecks" => 9}}])
    assert speak(conn).status == 200
    assert Enum.map(submits(stub), & &1["max_kopecks"]) == [7, 9]
  end

  test "a second price_changed is an error hermes does not retry", %{conn: conn, stub: stub} do
    conflict = {409, %{"error" => %{"type" => "price_changed"}}}
    AudioStub.set(stub, :submits, [conflict, conflict])
    conn = speak(conn)
    assert conn.status == 502
    assert get_resp_header(conn, "x-should-retry") == ["false"]
  end

  test "a spent window before any submit is the balance notice, as for transcription",
       %{conn: conn, stub: stub, instance: instance} do
    watch_cabinet()
    AudioStub.set(stub, :submits, [{429, %{"error" => %{"type" => "usage_limit_reached", "message" => "x"}}}])
    conn = speak(conn)
    assert conn.status == 402
    assert json_response(conn, 402)["error"]["type"] == "insufficient_quota"
    assert get_resp_header(conn, "x-should-retry") == []
    assert_owner_told(instance)
  end

  test "a 402 before any submit is relayed as it came", %{conn: conn, stub: stub} do
    watch_cabinet()
    AudioStub.set(stub, :submits, [{402, %{"error" => %{"type" => "insufficient_quota", "message" => "low"}}}])
    conn = speak(conn)
    assert json_response(conn, 402)["error"]["message"] == "low"
    refute_owner_told()
  end

  test "a failed job answers with no retry", %{conn: conn, stub: stub} do
    AudioStub.set(stub, :status, %{"job-1" => "failed"})
    conn = speak(conn)
    assert conn.status == 502
    assert get_resp_header(conn, "x-should-retry") == ["false"]
  end

  test "a submit whose outcome is unknown is never submitted again", %{conn: conn, stub: stub, instance: instance} do
    AudioStub.set(stub, :submits, [{502, %{"error" => %{"type" => "upstream_error", "message" => "?"}}}])
    first = speak(conn, @body, "idem-unknown")
    assert first.status == 502
    assert get_resp_header(first, "x-should-retry") == ["false"]

    again = speak(build_conn() |> authed(instance), @body, "idem-unknown")
    assert again.status == 502
    assert length(submits(stub)) == 1
  end

  test "a download that fails after the job is done answers with no retry", %{conn: conn, stub: stub} do
    AudioStub.set(stub, :content, %{"job-1" => {410, "gone"}})
    conn = speak(conn)
    assert conn.status == 502
    assert get_resp_header(conn, "x-should-retry") == ["false"]
  end

  test "without an idempotency key the same request within 15 min is the same audio",
       %{conn: conn, stub: stub, instance: instance} do
    assert speak(conn).status == 200
    assert speak(build_conn() |> authed(instance)).resp_body == "AUDIO:job-1"
    assert length(submits(stub)) == 1
    # Paid once, counted once.
    assert length(usage_logs(instance)) == 1
  end

  test "a retry that arrives while the first attempt still works waits for it and submits nothing",
       %{stub: stub, instance: instance} do
    Application.put_env(:druzhok_web, :speech_wait_ms, 5_000)
    AudioStub.set(stub, :status, %{"job-1" => "pending"})
    first = Task.async(fn -> speak(build_conn() |> authed(instance), @body, "idem-race") end)

    # The first attempt has submitted and is polling.
    wait_until(fn -> length(submits(stub)) == 1 end)
    second = Task.async(fn -> speak(build_conn() |> authed(instance), @body, "idem-race") end)
    Process.sleep(100)
    AudioStub.set(stub, :status, %{"job-1" => "completed"})

    assert Task.await(first, 10_000).status == 200
    assert Task.await(second, 10_000).resp_body == "AUDIO:job-1"
    assert length(submits(stub)) == 1
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("timed out")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end

  test "400 over 8000 characters, and the usage preview is cut at 500", %{conn: conn, stub: stub, instance: instance} do
    assert speak(conn, Map.put(@body, "input", String.duplicate("а", 8001))).status == 400
    assert submits(stub) == []
    assert speak(build_conn() |> authed(instance), Map.put(@body, "input", String.duplicate("б", 3000))).status == 200
    assert [log] = usage_logs(instance)
    assert String.length(log.prompt_preview) == 500
  end

  test "400 without input", %{conn: conn, stub: stub} do
    assert json_response(speak(conn, Map.delete(@body, "input")), 400)["error"]["message"] == "input is required"
    assert submits(stub) == []
  end
end
