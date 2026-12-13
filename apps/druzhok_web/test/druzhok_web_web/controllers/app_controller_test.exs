defmodule DruzhokWebWeb.AppControllerTest do
  use DruzhokWebWeb.ConnCase, async: false
  require Ecto.Query
  alias Druzhok.{Repo, Instance, RuocStub, AppPort}
  alias Druzhok.App.{Accounts, Identity}

  setup do
    stub = RuocStub.start()
    hermes = Bypass.open()

    for {key, v} <- [
          edge_secret: "edge",
          fetch_secret: "internal",
          ruoc_app_partner_token: "partner",
          app_test_endpoint: "http://localhost:#{hermes.port}",
          app_wake_ms: 0
        ] do
      old = Application.get_env(:druzhok, key)
      Application.put_env(:druzhok, key, v)

      on_exit(fn ->
        if old,
          do: Application.put_env(:druzhok, key, old),
          else: Application.delete_env(:druzhok, key)
      end)
    end

    :ets.delete_all_objects(Identity)

    Bypass.stub(stub.bypass, "POST", "/partner/app-identity", fn c ->
      assert ["Bearer partner"] == get_req_header(c, "authorization")
      {:ok, body, c} = read_body(c)
      %{"key" => "ruoc_" <> account} = Jason.decode!(body)

      RuocStub.reply(c, 200, %{
        account_id: account,
        user_id: "u",
        guest: account == "guest",
        email_verified: account != "pending"
      })
    end)

    Bypass.stub(hermes, "GET", "/health", fn c -> resp(c, 200, "ok") end)
    %{hermes: hermes, stub: stub}
  end

  defp phone(id) do
    build_conn()
    |> put_req_header("x-druzhok-edge", "edge")
    |> put_req_header("authorization", "Bearer ruoc_" <> id)
    |> put_req_header("content-type", "application/json")
  end

  defp bot(id, attrs \\ []) do
    Repo.insert!(
      struct!(
        %Instance{
          id: id,
          name: "test#{id}",
          model: "m",
          workspace: "/tmp/test#{id}/workspace",
          telegram_token: "777:token",
          tenant_key: "tenant#{id}",
          ruoc_api_key: "bot#{id}",
          api_server_key: AppPort.key()
        },
        attrs
      )
    )
  end

  defp unlink(account) do
    build_conn()
    |> put_req_header("authorization", "Bearer internal")
    |> put_req_header("content-type", "application/json")
    |> post("/internal/app-unlink", Jason.encode!(%{account_id: account}))
    |> json_response(200)
  end

  test "edge, verified identity, no bot and cache eviction" do
    assert get(build_conn(), "/m/api/me").status == 404

    for a <- ["guest", "pending"] do
      assert json_response(get(phone(a), "/m/api/me"), 403)["error"]["type"] ==
               "email_unconfirmed"
    end

    assert json_response(get(phone("a"), "/m/api/me"), 200) == %{"bot" => nil}
    assert Identity.get(Identity.hash("ruoc_a")) == "a"
    assert unlink("a") == %{"result" => "none"}
    refute Identity.get(Identity.hash("ruoc_a"))
    assert post(phone("a"), "/m/api/bot", "{}").status == 401
  end

  test "single-use link codes, both conflicts, throttle and transactional unlink" do
    b = bot(10)
    old = Accounts.issue(b)
    new = Accounts.issue(b)

    link = fn account, code ->
      post(phone(account), "/m/api/link", Jason.encode!(%{code: code}))
    end

    assert link.("a", old.code).status == 400
    assert link.("a", new.code).status == 200
    assert json_response(link.("a", new.code), 409)["error"]["type"] == "bot_exists"
    assert link.("b", new.code).status == 400
    another = Accounts.issue(b)
    assert json_response(link.("b", another.code), 409)["error"]["type"] == "bot_linked"
    for _ <- 1..5, do: assert(link.("c", "wrong").status == 400)
    assert json_response(link.("c", another.code), 429)["error"]["type"] == "too_many_attempts"
    Repo.insert_all("app_sessions", [%{instance_id: b.id, session_id: "root", created_at: 1}])

    Repo.insert_all("app_push_tokens", [
      %{instance_id: b.id, token: "abc", env: "sandbox", updated_at: 1}
    ])

    Repo.insert_all("app_runs", [
      %{instance_id: b.id, session_id: "root", run_id: "r", state: "pending", started_at: 1}
    ])

    Repo.insert_all("app_paused_jobs", [%{instance_id: b.id, job_id: "x"}])
    assert unlink("a") == %{"result" => "unlinked"}
    refute Repo.get!(Instance, b.id).app_account_id

    for table <- ~w(app_sessions app_push_tokens app_runs app_link_codes app_paused_jobs),
        do: refute(Repo.exists?(Accounts.rows(table, b)))

    assert AppPort.cleanup?(b.id)
    waiting = Accounts.issue(b)
    assert json_response(link.("new", waiting.code), 503)["error"]["type"] == "waking"
  end

  test "app creation, partner reference, cap and lifecycle deletion", %{stub: stub} do
    Repo.query!("UPDATE sqlite_sequence SET seq=0 WHERE name='instances'")
    Druzhok.Settings.set("bot_creation", "closed")

    assert json_response(post(phone("a"), "/m/api/bot", "{}"), 503)["error"]["type"] ==
             "creation_closed"

    Druzhok.Settings.set("bot_creation", "open")
    Druzhok.Settings.set("app_bot_cap", "1")
    assert post(phone("a"), "/m/api/bot", "{}").status == 200
    b = Accounts.bot("a")
    assert b.name =~ ~r/^app-[a-z2-7]{8}$/
    assert b.ruoc_partner == "app" and is_nil(b.telegram_token)
    [call] = RuocStub.calls(stub, "POST /partner/accounts")
    assert call.params["external_ref"] == "#{b.name}:app:a"
    assert {"authorization", "Bearer partner"} in call.headers
    assert json_response(post(phone("b"), "/m/api/bot", "{}"), 503)["error"]["type"] == "no_slots"
    assert unlink("a") == %{"result" => "deleting", "bot_account_id" => b.ruoc_account_id}
    assert %{delete_requested: true, active: false} = Repo.get!(Instance, b.id)
    Repo.delete!(b)
    :ets.delete_all_objects(Identity)
    assert unlink("a") == %{"result" => "deleting", "bot_account_id" => b.ruoc_account_id}
  end

  @tag :tmp_dir
  test "app creation crosses 999 only with a private network and stops at 65534", %{
    tmp_dir: roots,
    stub: stub
  } do
    Druzhok.HostStub.use()
    File.mkdir_p!(Path.join(roots, "root-20261201"))

    for {key, value} <- [roots_dir: roots, new_bot_isolation: true] do
      previous = Application.fetch_env(:druzhok, key)
      Application.put_env(:druzhok, key, value)

      on_exit(fn ->
        case previous do
          {:ok, old} -> Application.put_env(:druzhok, key, old)
          :error -> Application.delete_env(:druzhok, key)
        end
      end)
    end

    bot(999)
    Repo.query!("UPDATE sqlite_sequence SET seq=999 WHERE name='instances'")
    create = fn account -> post(phone(account), "/m/api/bot", "{}") end
    assert json_response(create.("a"), 503)["error"]["type"] == "no_slots"
    Druzhok.HostStub.set_net_isolation(true)
    assert create.("a").status == 200
    assert %{id: 1000, net_isolated: true, telegram_token: nil} = b = Accounts.bot("a")
    env = Druzhok.Runtime.Hermes.env_vars(b)
    assert env["API_SERVER_PORT"] == "21000"
    assert env["TELEGRAM_WEBHOOK_PORT"] == "20000"
    assert env["API_SERVER_HOST"] == env["BOT_NET_ADDR"]
    assert env["API_SERVER_HOST"] == "10.78.3.232"

    Repo.query!("UPDATE sqlite_sequence SET seq=65534 WHERE name='instances'")
    assert json_response(create.("b"), 503)["error"]["type"] == "no_slots"
    assert [_] = RuocStub.calls(stub, "POST /partner/accounts")
  end

  test "a large Telegram bot links only with a private listener" do
    Druzhok.HostStub.use()
    b = bot(12_345, net_isolated: true)
    code = Accounts.issue(b).code
    link = fn -> post(phone("a"), "/m/api/link", Jason.encode!(%{code: code})) end
    assert json_response(link.(), 503)["error"]["type"] == "no_slots"
    Druzhok.HostStub.set_net_isolation(true)
    assert link.().status == 200
    linked = Accounts.bot("a")
    assert AppPort.port(linked) == 21345
    refute AppPort.running_port(linked)
    assert unlink("a") == %{"result" => "unlinked"}
    assert AppPort.env(Repo.get!(Instance, b.id), "")["API_SERVER_PORT"] == "21345"
  end

  defp session(b, id) do
    Repo.insert_all("app_sessions", [%{instance_id: b.id, session_id: id, created_at: 1}])
  end

  defp run_row(b, id) do
    Repo.insert_all("app_runs", [
      %{
        instance_id: b.id,
        session_id: "root",
        run_id: id,
        state: "pending",
        started_at: System.system_time(:second)
      }
    ])
  end

  test "tenant isolation before wake for sessions, events, settings, push and cabinet routes" do
    a = bot(10, app_account_id: "a", telegram_token: nil, sleeping: true)
    b = bot(11, app_account_id: "b", language: "en")
    session(b, "private")
    run_row(b, "run")

    for path <- [
          "/sessions/private/messages",
          "/sessions/telegram/messages",
          "/runs/run/events",
          "/groups"
        ] do
      assert json_response(get(phone("a"), "/m/api" <> path), 404)["error"]["type"] == "not_found"
    end

    for op <- [:patch, :delete, :post] do
      path = "/m/api/sessions/private" <> if(op == :post, do: "/chat", else: "")
      assert dispatch(phone("a"), @endpoint, op, path, "{}").status == 404
    end

    assert post(phone("a"), "/m/api/files/memory", "{}").status == 404
    assert json_response(get(phone("a"), "/m/api/sessions"), 200) == %{"sessions" => []}

    assert json_response(get(phone("a"), "/m/api/settings?instance_id=11"), 200)["language"] ==
             "ru"

    changes = %{changes: %{voice_replies: true, images_enabled: true}}
    body = json_response(post(phone("a"), "/m/api/settings", Jason.encode!(changes)), 200)
    assert body["voice_replies"] and body["images_enabled"]
    refute body["billing_url"]
    refute Repo.get!(Instance, b.id).app_voice_replies
    assert Repo.get!(Instance, a.id).start_seq == 0

    assert post(phone("a"), "/m/api/push-token", Jason.encode!(%{token: "abc0", env: "sandbox"})).status ==
             200

    assert delete(phone("b"), "/m/api/push-token", ~s({"token":"abc0"})).status == 200
    assert Repo.exists?(Accounts.rows("app_push_tokens", a))
    waking = get(phone("a"), "/m/api/main")
    assert json_response(waking, 503)["error"]["type"] == "waking"
    assert get_resp_header(waking, "retry-after") == ["5"]
  end

  test "main once, root chat image input, event stream, delivery fallback and cleanup retry", %{
    hermes: h
  } do
    b = bot(10, app_account_id: "a")

    Bypass.expect_once(h, "POST", "/api/sessions", fn c ->
      {:ok, body, c} = read_body(c)
      assert Jason.decode!(body)["source"] == "api_server"
      RuocStub.reply(c, 201, %{session: %{id: "root"}})
    end)

    for _ <- 1..2,
        do:
          assert(json_response(get(phone("a"), "/m/api/main"), 200) == %{"session_id" => "root"})

    assert delete(phone("a"), "/m/api/sessions/root").status == 409

    Bypass.expect_once(h, "POST", "/v1/runs", fn c ->
      assert get_req_header(c, "authorization") == ["Bearer " <> b.api_server_key]
      {:ok, body, c} = read_body(c)

      assert %{
               "session_id" => "root",
               "instructions" => rules,
               "input" => [
                 %{"content" => [_, %{"image_url" => %{"url" => "data:image/png;base64,YQ=="}}]}
               ]
             } = Jason.decode!(body)

      assert rules =~ "КлеоХаб на iPhone"
      refute rules =~ "Цены тарифов называть можно"
      RuocStub.reply(c, 202, %{run_id: "r"})
    end)

    assert json_response(
             post(
               phone("a"),
               "/m/api/sessions/root/chat",
               ~s({"text":"hi","image":{"mime":"image/png","data":"YQ=="}})
             ),
             200
           )["run_id"] == "r"

    Bypass.expect_once(h, "GET", "/v1/runs/r/events", fn c ->
      {:ok, c} = chunk(send_chunked(c, 200), "data: hello\n\n: stream cl")
      {:ok, c} = chunk(c, "osed\n\n")
      c
    end)

    assert get(phone("a"), "/m/api/runs/r/events").resp_body =~ "data: hello"
    assert Repo.exists?(Ecto.Query.where(Druzhok.App.Chats.run(b, "r"), state: "streamed"))

    Bypass.expect_once(h, "GET", "/api/sessions/root/messages", fn c ->
      assert URI.decode_query(c.query_string) == %{
               "include_compacted" => "true",
               "before_cursor" => "a+b"
             }

      RuocStub.reply(c, 200, %{messages: [%{content: "old"}]})
    end)

    assert json_response(
             get(
               phone("a"),
               "/m/api/sessions/root/messages?before_cursor=a%2Bb&include_compacted=false"
             ),
             200
           )["messages"] == [%{"content" => "old"}]

    run_row(b, "busy")
    attempts = :atomics.new(1, [])
    parent = self()

    Bypass.expect(h, "POST", "/api/sessions/root/messages", fn c ->
      {:ok, body, c} = read_body(c)
      assert get_req_header(c, "authorization") == ["Bearer " <> b.api_server_key]
      assert Jason.decode!(body) == %{"role" => "assistant", "content" => "hi"}

      case :atomics.add_get(attempts, 1, 1) do
        1 ->
          RuocStub.reply(c, 409, %{error: %{code: "session_active_turn"}})

        2 ->
          send(parent, :appended)
          RuocStub.reply(c, 200, %{})
      end
    end)

    hook = fn ->
      build_conn()
      |> put_req_header("authorization", "Bearer tenant10")
      |> put_req_header("content-type", "application/json")
      |> post("/hooks/app-delivery", ~s({"text":"hi","session_id":"gone"}))
    end

    assert hook.().status == 200
    refute_receive :appended, 400
    assert Druzhok.App.Watcher.finish(b, "busy", "completed")
    assert_receive :appended, 3000
    assert unlink("a")["result"] == "unlinked"
    assert hook.().status == 200
    assert :atomics.get(attempts, 1) == 2

    Bypass.expect_once(h, "DELETE", "/api/sessions/root", fn c ->
      RuocStub.reply(c, 409, %{error: %{code: "session_active_turn"}})
    end)

    assert {:error, :active_turn} == Druzhok.App.Jobs.cleanup(Repo.get!(Instance, b.id))
    assert AppPort.cleanup?(b.id)
    Bypass.expect_once(h, "DELETE", "/api/sessions/root", fn c -> resp(c, 404, "") end)
    assert :ok == Druzhok.App.Jobs.cleanup(Repo.get!(Instance, b.id))
    refute AppPort.cleanup?(b.id)
    assert Repo.get!(Instance, b.id).start_seq == 1
  end

  test "unlink cancels a refused reminder while the turn is still running", %{hermes: h} do
    b = bot(10, app_account_id: "a", app_main_session: "root")
    session(b, "root")
    run_row(b, "busy")

    Bypass.expect_once(h, "POST", "/api/sessions/root/messages", fn c ->
      RuocStub.reply(c, 409, %{error: %{code: "session_active_turn"}})
    end)

    before = Task.Supervisor.children(Druzhok.App.Tasks)

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer tenant10")
      |> put_req_header("content-type", "application/json")
      |> post(
        "/hooks/app-delivery",
        ~s({"text":"private","session_id":"root","job_id":"job","at":"2026-12-13T10:00:00Z"})
      )

    assert conn.status == 200
    [pid] = Task.Supervisor.children(Druzhok.App.Tasks) -- before
    ref = Process.monitor(pid)
    assert unlink("a") == %{"result" => "unlinked"}
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 3000
  end

  test "only app jobs can be changed on linked bots, consent resumes only what it paused", %{
    hermes: h
  } do
    b = bot(10, app_account_id: "a")
    session(b, "root")
    %{data_root: root} = Druzhok.BotFixtures.with_tmp_data_root()
    path = Path.join([root, b.name, "cron"])
    File.mkdir_p!(path)

    jobs = [
      %{id: "on", origin: %{platform: "app", chat_id: "root"}},
      %{id: "off", origin: %{platform: "app", chat_id: "root"}, enabled: false},
      %{id: "tg", origin: %{platform: "telegram"}},
      %{id: "none"}
    ]

    File.write!(Path.join(path, "jobs.json"), Jason.encode!(%{jobs: jobs}))

    ids = fn ->
      json_response(get(phone("a"), "/m/api/jobs"), 200)["jobs"] |> Enum.map(& &1["id"])
    end

    assert ids.() == ["on", "off"]
    assert post(phone("a"), "/m/api/jobs/tg/pause", "{}").status == 404
    assert delete(phone("a"), "/m/api/jobs/none").status == 404

    for {op, grant} <- [{"pause", false}, {"resume", true}] do
      Bypass.expect_once(h, "POST", "/api/jobs/on/" <> op, fn c -> RuocStub.reply(c, 200, %{}) end)

      assert post(phone("a"), "/m/api/consent", Jason.encode!(%{granted: grant})).status == 200
    end

    Repo.update!(Ecto.Changeset.change(b, telegram_token: nil))
    assert ids.() == ["on", "off", "none"]
  end

  test "re-grant retires expired and missing reminders, retrying only transient failures", %{
    hermes: h
  } do
    b = bot(10, app_account_id: "a")
    %{data_root: root} = Druzhok.BotFixtures.with_tmp_data_root()
    path = Path.join([root, b.name, "cron"])
    File.mkdir_p!(path)

    jobs =
      [
        %{id: "expired", schedule: %{kind: "once", run_at: "2026-01-01T00:00:00Z"}},
        %{id: "gone", schedule: %{kind: "once"}},
        %{id: "repeat", schedule: %{kind: "interval", minutes: 30}}
      ]
      |> Enum.map(&Map.put(&1, :origin, %{platform: "app", chat_id: "root"}))

    File.write!(Path.join(path, "jobs.json"), Jason.encode!(%{jobs: jobs}))

    for job <- jobs do
      Bypass.expect_once(h, "POST", "/api/jobs/#{job.id}/pause", fn c ->
        RuocStub.reply(c, 200, %{})
      end)
    end

    grant = fn granted ->
      post(phone("a"), "/m/api/consent", Jason.encode!(%{granted: granted}))
    end

    paused = fn ->
      Repo.all(Ecto.Query.select(Accounts.rows("app_paused_jobs", b), [j], j.job_id))
      |> Enum.sort()
    end

    assert grant.(false).status == 200
    assert paused.() == ~w(expired gone repeat)

    Bypass.expect_once(h, "POST", "/api/jobs/expired/resume", fn c ->
      RuocStub.reply(c, 500, %{
        error:
          "Cannot resume: one-shot time 2026-01-01T00:00:00Z is in the past (grace window: 120s) and will never fire."
      })
    end)

    Bypass.expect_once(h, "POST", "/api/jobs/gone/resume", fn c ->
      RuocStub.reply(c, 404, %{error: "Job not found"})
    end)

    Bypass.expect_once(h, "POST", "/api/jobs/repeat/resume", fn c ->
      RuocStub.reply(c, 500, %{error: "Cron store unavailable"})
    end)

    assert grant.(true).status == 503
    refute Repo.get!(Instance, b.id).app_consent
    assert paused.() == ["repeat"]

    Bypass.expect_once(h, "POST", "/api/jobs/repeat/resume", fn c ->
      RuocStub.reply(c, 200, %{job: %{id: "repeat", enabled: true}})
    end)

    assert grant.(true).status == 200
    assert Repo.get!(Instance, b.id).app_consent
    assert paused.() == []
  end

  defmodule FakeApple do
    def init(pid), do: pid

    def call(conn, pid) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      send(
        pid,
        {:push, Plug.Conn.get_http_protocol(conn), conn.request_path, conn.req_headers,
         Jason.decode!(body)}
      )

      Plug.Conn.send_resp(conn, 410, "")
    end
  end

  @tag :tmp_dir
  test "a persisted run not streaming sends signed APNs over HTTP/2 and removes a gone device", %{
    tmp_dir: dir,
    hermes: h
  } do
    pid = start_supervised!({Bandit, plug: {FakeApple, self()}, ip: {127, 0, 0, 1}, port: 0})
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    path = Path.join(dir, "key.p8")
    key = :public_key.generate_key({:namedCurve, :secp256r1})

    File.write!(
      path,
      :public_key.pem_encode([:public_key.pem_entry_encode(:PrivateKeyInfo, key)])
    )

    Application.put_env(:druzhok, :apns_key_file, path)
    Application.put_env(:druzhok, :apns_endpoint, "http://127.0.0.1:#{port}")

    on_exit(fn ->
      Application.delete_env(:druzhok, :apns_key_file)
      Application.delete_env(:druzhok, :apns_endpoint)
    end)

    for k <- ["APNS_KEY_ID", "APNS_TEAM_ID"] do
      old = System.get_env(k)
      System.put_env(k, "test")
      on_exit(fn -> if old, do: System.put_env(k, old), else: System.delete_env(k) end)
    end

    b = bot(10, app_account_id: "a")
    session(b, "root")
    run_row(b, "run")
    {:ok, _} = Druzhok.Apns.register(b, %{"env" => "sandbox", "token" => "AABB"})

    Bypass.expect_once(h, "GET", "/v1/runs/run", fn c ->
      RuocStub.reply(c, 200, %{status: "completed", output: String.duplicate("я", 125)})
    end)

    Druzhok.App.Watcher.poll(b, "run", "root")
    assert_receive {:push, :"HTTP/2", "/3/device/aabb", headers, body}, 5000
    assert body["data"] == %{"session_id" => "root"}
    assert body["aps"]["alert"]["body"] == String.duplicate("я", 120)
    assert {"apns-topic", "ru.ruoc.mobile"} in headers
    {"authorization", "bearer " <> token} = List.keyfind(headers, "authorization", 0)
    [header, claims, sig] = String.split(token, ".")
    <<r::256, s::256>> = Base.url_decode64!(sig, padding: false)
    der = :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, s})
    assert :public_key.verify(header <> "." <> claims, :sha256, der, key)

    assert Druzhok.BotFixtures.eventually(fn ->
             not Repo.exists?(Accounts.rows("app_push_tokens", b))
           end)
  end

  test "me projects only the free windows and accounts for funded overflow", %{stub: stub} do
    bot(10, app_account_id: "a", telegram_token: nil, sleeping: true)

    for {overflow, balance, exhausted} <- [{true, 10, false}, {true, 0, true}, {false, 10, true}] do
      Bypass.expect_once(stub.bypass, "GET", "/v1/balance", fn c ->
        assert get_req_header(c, "authorization") == ["Bearer bot10"]

        RuocStub.reply(c, 200, %{
          balance_nanorub: balance,
          limits: %{
            plan_name: "secret",
            overflow: overflow,
            session: %{used_percent: 100, resets_at: "2026-12-13T10:00:00Z"},
            weekly: %{used_percent: 100, resets_at: "2026-12-14T10:00:00Z"}
          }
        })
      end)

      body = json_response(get(phone("a"), "/m/api/me"), 200)["bot"]
      assert body["state"] == "asleep"
      assert body["limit"]["exhausted"] == exhausted
      assert body["limit"]["exhausted_until"] == if(exhausted, do: "2026-12-14T10:00:00Z")
      refute Jason.encode!(body) =~ "secret"
    end
  end

  test "side chat creation ignores caller id and source, patch and delete keep the local list in sync",
       %{hermes: h} do
    bot(10, app_account_id: "a")

    Bypass.expect_once(h, "POST", "/api/sessions", fn c ->
      {:ok, body, c} = read_body(c)
      assert Jason.decode!(body) == %{"source" => "api_server", "title" => "one"}
      RuocStub.reply(c, 201, %{session: %{id: "side"}})
    end)

    assert post(phone("a"), "/m/api/sessions", ~s({"source":"telegram","id":"tg","title":"one"})).status ==
             200

    Bypass.expect_once(h, "PATCH", "/api/sessions/side", fn c ->
      RuocStub.reply(c, 200, %{session: %{title: "two"}})
    end)

    assert patch(phone("a"), "/m/api/sessions/side", ~s({"title":"two"})).status == 200

    assert [%{"session_id" => "side", "title" => "two"}] =
             json_response(get(phone("a"), "/m/api/sessions"), 200)["sessions"]

    attempts = :atomics.new(1, [])

    Bypass.expect(h, "DELETE", "/api/sessions/side", fn c ->
      case :atomics.add_get(attempts, 1, 1) do
        1 -> RuocStub.reply(c, 409, %{error: %{code: "session_active_turn"}})
        2 -> resp(c, 404, "")
      end
    end)

    assert delete(phone("a"), "/m/api/sessions/side").status == 200
    assert json_response(get(phone("a"), "/m/api/sessions"), 200)["sessions"] == []
  end

  test "download is restricted to regular workspace files without waking" do
    b = bot(10, app_account_id: "a", sleeping: true)
    %{data_root: root} = Druzhok.BotFixtures.with_tmp_data_root()
    path = Path.join([root, b.name, "workspace"])
    File.mkdir_p!(path)
    File.write!(Path.join(path, "file.txt"), "contents")
    File.ln_s!("file.txt", Path.join(path, "link"))

    for name <- ["../other", "link", "sites/other", ""] do
      assert get(phone("a"), "/m/api/storage/file?path=" <> URI.encode_www_form(name)).status ==
               404
    end

    assert get(phone("a"), "/m/api/storage/file?path=file.txt").resp_body == "contents"
    assert Repo.get!(Instance, b.id).start_seq == 0
  end

  test "permanent upstream errors never request wake retries", %{hermes: h} do
    b = bot(10, app_account_id: "a")
    session(b, "side")

    for {status, expected} <- [{409, 400}, {404, 404}, {500, 503}] do
      Bypass.expect_once(h, "POST", "/api/sessions", fn c -> resp(c, status, "{}") end)
      c = post(phone("a"), "/m/api/sessions", "{}")
      refute json_response(c, expected)["error"]["type"] == "waking"
      assert get_resp_header(c, "retry-after") == []
    end

    Bypass.expect_once(h, "POST", "/v1/runs", fn c -> resp(c, 409, "{}") end)
    assert post(phone("a"), "/m/api/sessions/side/chat", ~s({"text":"hi"})).status == 400
  end

  test "jobs-only unlink retries a failed deletion before turning the API off", %{hermes: h} do
    b = bot(10, app_account_id: "a")
    %{data_root: root} = Druzhok.BotFixtures.with_tmp_data_root()
    path = Path.join([root, b.name, "cron"])
    File.mkdir_p!(path)

    File.write!(
      Path.join(path, "jobs.json"),
      Jason.encode!(%{jobs: [%{id: "job", origin: %{platform: "app", chat_id: "gone"}}]})
    )

    assert unlink("a")["result"] == "unlinked"
    current = Repo.get!(Instance, b.id)
    Bypass.expect_once(h, "DELETE", "/api/jobs/job", fn c -> resp(c, 500, "") end)
    assert {:error, :unavailable} == Druzhok.App.Jobs.cleanup(current)
    assert AppPort.cleanup?(b.id)
    Bypass.expect_once(h, "DELETE", "/api/jobs/job", fn c -> resp(c, 204, "") end)
    assert :ok == Druzhok.App.Jobs.cleanup(current)
    refute AppPort.cleanup?(b.id)
  end
end
