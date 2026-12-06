defmodule DruzhokWebWeb.HooksControllerTest do
  # RuocProxyCase: async: false, a ruoc stub, one bot with a tenant key.
  use DruzhokWebWeb.RuocProxyCase

  import Ecto.Query

  alias Druzhok.{Inflight, Repo}
  alias Druzhok.Music.{Job, Notes}

  @owner 777

  setup %{instance: instance} do
    instance =
      instance
      |> Ecto.Changeset.change(telegram_token: "4242:abc", owner_telegram_id: @owner)
      |> Repo.update!()

    tg = Bypass.open()
    {:ok, sent} = Agent.start(fn -> [] end)

    Bypass.stub(tg, "POST", "/:bot/:method", fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      Agent.update(sent, &[{List.last(conn.path_info), Jason.decode!(raw)} | &1])
      Plug.Conn.resp(conn, 200, ~s({"ok":true,"result":{"message_id":1}}))
    end)

    prev = for k <- [:telegram_api_base, :public_host, :music_submit], into: %{}, do: {k, Application.get_env(:druzhok, k)}
    Application.put_env(:druzhok, :telegram_api_base, "http://localhost:#{tg.port}")
    Application.put_env(:druzhok, :public_host, "panel.test")
    Application.put_env(:druzhok, :music_submit, :sync)

    on_exit(fn ->
      Agent.stop(sent)
      for {k, v} <- prev, do: if(v, do: Application.put_env(:druzhok, k, v), else: Application.delete_env(:druzhok, k))
      Repo.delete_all(from(j in Job, where: j.instance_id == ^instance.id))
    end)

    job =
      Repo.insert!(%Job{instance_id: instance.id, status: "awaiting_owner", token: "tok-#{System.unique_integer([:positive])}-padding-padding",
        request: %{"text" => "песня"}, quoted_kopecks: 2700, model: "ruoc-mureka", format: "mp3", caption: "песня про кота"})

    %{instance: instance, job: job, sent: sent}
  end

  defp messages(sent), do: sent |> Agent.get(& &1) |> Enum.filter(&(elem(&1, 0) == "sendMessage")) |> Enum.map(&elem(&1, 1))

  defp post_json(conn, path, body),
    do: conn |> put_req_header("content-type", "application/json") |> post(path, Jason.encode!(body))

  describe "auth" do
    test "every route needs the tenant key" do
      conn = build_conn() |> put_req_header("content-type", "application/json")
      assert post(conn, "/hooks/turn-complete", ~s({"chat_id":"777"})).status == 401
      assert get(conn, "/hooks/events").status == 401
      assert post(conn, "/hooks/events/ack", ~s({"ids":[]})).status == 401
      assert post(conn, "/hooks/storage/reserve", ~s({"bytes":1})).status == 401
      assert post(conn, "/hooks/storage/release", ~s({"id":"r_1"})).status == 401
    end
  end

  describe "POST /hooks/storage/reserve and /release" do
    setup %{instance: instance} do
      # Fresh reservations: the app's server keeps a bot's reading for 5 s.
      :ok = Supervisor.terminate_child(Druzhok.Supervisor, Druzhok.StorageReservations)
      {:ok, _} = Supervisor.restart_child(Druzhok.Supervisor, Druzhok.StorageReservations)
      Druzhok.HostStub.use()
      gb = 1024 * 1024

      Druzhok.HostStub.set_disk(
        instance.name,
        {:ok, %{used_kb: 1000 * 1024, limit_kb: gb + 256 * 1024, files: 1, file_limit: 125_000}}
      )

      :ok
    end

    test "grants, refuses past the shown limit, and release gives it back", %{conn: conn} do
      gb = 1024 * 1024

      assert %{"ok" => true, "id" => "r_" <> _ = id, "used_kb" => 1_024_000, "limit_kb" => ^gb} =
               conn |> post_json("/hooks/storage/reserve", %{bytes: 20 * 1024 * 1024}) |> json_response(200)

      assert %{"ok" => false, "used_kb" => 1_044_480, "limit_kb" => ^gb} =
               conn |> post_json("/hooks/storage/reserve", %{bytes: 20 * 1024 * 1024}) |> json_response(200)

      assert conn |> post_json("/hooks/storage/release", %{id: id}) |> response(204)

      assert %{"ok" => true} =
               conn |> post_json("/hooks/storage/reserve", %{bytes: 20 * 1024 * 1024}) |> json_response(200)
    end

    test "a failed live reading is 503", %{conn: conn, instance: instance} do
      Druzhok.HostStub.set_disk(instance.name, {:error, :boom})

      ExUnit.CaptureLog.capture_log(fn ->
        assert conn |> post_json("/hooks/storage/reserve", %{bytes: 1}) |> json_response(503)
      end)
    end

    test "no limit: ok with limit_kb null", %{conn: conn, instance: instance} do
      Druzhok.HostStub.set_disk(instance.name, :unknown)

      assert %{"ok" => true, "limit_kb" => nil} =
               conn |> post_json("/hooks/storage/reserve", %{bytes: 1}) |> json_response(200)
    end

    test "bytes must be a non-negative integer; a release without an id is 204", %{conn: conn} do
      for bad <- [%{}, %{bytes: "5"}, %{bytes: -1}, %{bytes: 1.5}],
          do: assert(conn |> post_json("/hooks/storage/reserve", bad) |> json_response(400))

      assert conn |> post_json("/hooks/storage/release", %{}) |> response(204)
    end
  end

  describe "POST /hooks/turn-complete" do
    test "the owner's chat id as a string sends the pay message once", %{conn: conn, job: job, sent: sent} do
      assert conn |> post_json("/hooks/turn-complete", %{chat_id: "777"}) |> response(204)
      assert [%{"chat_id" => @owner, "reply_markup" => %{"inline_keyboard" => [[%{"text" => "Оплатить"}]]}}] = messages(sent)
      assert Repo.get!(Job, job.id).pay_sent_at

      assert conn |> post_json("/hooks/turn-complete", %{chat_id: "777"}) |> response(204)
      assert length(messages(sent)) == 1
    end

    test "the owner's id as a JSON number is taken too", %{conn: conn, sent: sent} do
      assert conn |> post_json("/hooks/turn-complete", %{chat_id: 777}) |> response(204)
      assert length(messages(sent)) == 1
    end

    test "another chat or no chat id: 204 and nothing sent", %{conn: conn, job: job, sent: sent} do
      for body <- [%{chat_id: "778"}, %{chat_id: 778}, %{}, %{chat_id: "-100777"}, %{chat_id: [777]}],
          do: assert(conn |> post_json("/hooks/turn-complete", body) |> response(204))

      assert messages(sent) == []
      assert Repo.get!(Job, job.id).pay_sent_at == nil
    end

    test "only this bot's rows", %{conn: conn, sent: sent} do
      other = create_instance(%{ruoc_api_key: "ruoc_other_#{System.unique_integer([:positive])}"})
      other = other |> Ecto.Changeset.change(owner_telegram_id: @owner, telegram_token: "1:abc") |> Repo.update!()
      on_exit(fn -> Repo.delete_all(from(j in Job, where: j.instance_id == ^other.id)) end)

      theirs =
        Repo.insert!(%Job{instance_id: other.id, status: "awaiting_owner", token: "theirs-#{System.unique_integer([:positive])}-padding",
          request: %{}, quoted_kopecks: 1, model: "m", caption: "x"})

      assert conn |> post_json("/hooks/turn-complete", %{chat_id: "777"}) |> response(204)
      assert length(messages(sent)) == 1
      assert Repo.get!(Job, theirs.id).pay_sent_at == nil
    end
  end

  describe "GET /hooks/events and the ack" do
    test "a note comes out with string ids, then the ack stops it", %{conn: conn, job: job} do
      Notes.write(job, "paid")
      assert %{"events" => [%{"id" => id, "chat_id" => "777", "text" => text}]} = conn |> get("/hooks/events?wait=25") |> json_response(200)
      assert id == "#{job.id}:1" and text =~ "принята в работу" and text =~ "27 ₽"

      assert conn |> post_json("/hooks/events/ack", %{ids: [id]}) |> response(204)
      assert Repo.get!(Job, job.id).note_acked_seq == 1

      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: [note_offered_at: DateTime.add(DateTime.utc_now(), -61, :second)])
      assert %{"events" => []} = conn |> get("/hooks/events") |> json_response(200)
    end

    test "the ack is scoped to the bot and capped at note_seq", %{conn: conn, job: job} do
      Notes.write(job, "paid")
      other = create_instance(%{ruoc_api_key: "ruoc_other_#{System.unique_integer([:positive])}"})
      other_conn = authed(build_conn(), other)

      assert other_conn |> post_json("/hooks/events/ack", %{ids: ["#{job.id}:1"]}) |> response(204)
      assert conn |> post_json("/hooks/events/ack", %{ids: ["#{job.id}:9", "nope"]}) |> response(204)
      assert conn |> post_json("/hooks/events/ack", %{ids: "#{job.id}:1"}) |> response(204)
      assert Repo.get!(Job, job.id).note_acked_seq == 0
    end

    test "a paused relay: retry_after at once", %{conn: conn, instance: instance, job: job} do
      Notes.write(job, "paid")
      Druzhok.Telegram.Webhook.pause(instance.id, :stopping)
      {us, resp} = :timer.tc(fn -> conn |> get("/hooks/events?wait=25") |> json_response(200) end)
      assert resp == %{"events" => [], "retry_after" => 30}
      assert us < 1_000_000
    end

    test "the long poll is held until a note is written, outside Inflight and the usage log",
         %{conn: conn, instance: instance, job: job} do
      poll = Task.async(fn -> conn |> get("/hooks/events?wait=10") |> json_response(200) end)
      Process.sleep(200)
      refute Inflight.busy?(instance.id)
      Notes.write(job, "delivered")
      assert %{"events" => [%{"text" => text}]} = Task.await(poll, 12_000)
      assert text =~ "готова"
      assert usage_logs(instance) == []
    end

    test "a bad wait is no wait", %{conn: conn} do
      assert %{"events" => []} = conn |> get("/hooks/events?wait=abc") |> json_response(200)
      assert %{"events" => []} = conn |> get("/hooks/events?wait=-5") |> json_response(200)
    end
  end
end
