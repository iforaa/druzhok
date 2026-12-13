defmodule DruzhokWebWeb.AppControllerTest do
  use DruzhokWebWeb.ConnCase, async: false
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
  end

  test "app creation, partner reference, cap and lifecycle deletion", %{stub: stub} do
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
  end
end
