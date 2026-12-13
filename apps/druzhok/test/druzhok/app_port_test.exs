defmodule Druzhok.AppPortTest do
  use ExUnit.Case, async: false
  alias Druzhok.{AppPort, BotFixtures, Instance, Repo, Ruoc, RuocStub}
  alias Druzhok.App.Hermes
  alias Druzhok.Lifecycle.{Idle, Wake, Scheduler}

  setup do
    bypass = Bypass.open()

    env = [
      app_test_endpoint: "http://localhost:#{bypass.port}",
      app_wake_ms: 0,
      ruoc_app_partner_token: "app-secret"
    ]

    for {k, v} <- env do
      old = Application.get_env(:druzhok, k)
      Application.put_env(:druzhok, k, v)

      on_exit(fn ->
        if old,
          do: Application.put_env(:druzhok, k, old),
          else: Application.delete_env(:druzhok, k)
      end)
    end

    %{
      bot: BotFixtures.relay_instance(%{api_server_key: AppPort.key(), app_account_id: "a"}),
      bypass: bypass
    }
  end

  test "private listener follows the netns and survives unlink only for cleanup", %{bot: b} do
    assert AppPort.port(%{id: 999}) == 21999
    refute AppPort.port(%{id: 1000})
    env = AppPort.env(b, "http://host/v1")
    assert env["DRUZHOK_APP_DELIVERY_URL"] == "http://host/hooks/app-delivery"
    assert env["API_SERVER_HOST"] == "127.0.0.1"
    Druzhok.HostStub.use()
    Druzhok.HostStub.set_net_isolation(true)
    assert AppPort.env(%{b | net_isolated: true}, "")["API_SERVER_HOST"] == Druzhok.BotNet.addr(b)
    off = %{b | app_account_id: nil}
    assert AppPort.env(off, "") == %{}
    Repo.insert_all("app_cleanup", [%{instance_id: b.id, session_id: "s", created_at: 0}])
    assert AppPort.env(off, "")["API_SERVER_KEY"] == b.api_server_key
  end

  test "shared app ports follow the next and running netns separately", %{bot: bot} do
    Druzhok.HostStub.use()
    big = %{bot | id: 1000, net_isolated: true, started_net_isolated: false}
    refute AppPort.port(big)
    Druzhok.HostStub.set_net_isolation(true)
    assert AppPort.port(big) == 21000
    assert AppPort.port(%{big | id: 1009}) == 21009
    assert AppPort.port(%{big | id: 65_534}) == 21534
    assert AppPort.env(big, "")["API_SERVER_HOST"] == "10.78.3.232"
    assert AppPort.env(big, "")["API_SERVER_PORT"] == "21000"
    refute AppPort.running_port(big)
    assert {:error, :waking} = Hermes.build(big, :get, "/health", nil)

    running = %{big | started_net_isolated: true, net_isolated: false}
    assert AppPort.env(running, "") == %{}
    assert AppPort.running_port(running) == 21000
    Application.delete_env(:druzhok, :app_test_endpoint)

    assert {:ok, %{host: "10.78.3.232", port: 21000}} =
             Hermes.build(running, :get, "/health", nil)

    for id <- [0, -1, nil, 65_535] do
      refute AppPort.port(%{big | id: id})
      refute AppPort.running_port(%{running | id: id})
    end
  end

  test "tokenless bots sleep, wake once, respect backoff and never restart a healthy listener", %{
    bot: b,
    bypass: bypass
  } do
    assert :idle == Idle.check(b, only: [:wanted])
    assert Scheduler.can_sleep?(b)
    refute Wake.reason(b, cron: {:ok, nil}, waking_at: nil)
    Bypass.expect_once(bypass, "GET", "/health", fn c -> Plug.Conn.resp(c, 200, "ok") end)
    assert {:ok, _} = Hermes.ensure_awake(b)
    assert Repo.get!(Instance, b.id).start_seq == 0
    Repo.update!(Ecto.Changeset.change(b, sleeping: true))
    for _ <- 1..2, do: assert({:error, :waking} == Hermes.ensure_awake(b))
    current = Repo.get!(Instance, b.id)
    assert current.start_seq == 1

    Repo.update!(
      Ecto.Changeset.change(current,
        applied_seq: 1,
        failed_seq: 1,
        start_failures: 1,
        start_failed_at: DateTime.utc_now()
      )
    )

    assert {:error, :waking} == Hermes.ensure_awake(b)
    assert Repo.get!(Instance, b.id).start_seq == 1
  end

  test "app partner on provision and lifecycle deletion", %{bot: bot} do
    stub = RuocStub.start()
    assert {:ok, %{account_id: id}} = Ruoc.create_account("x", "ref", partner: "app")
    %{data_root: root} = BotFixtures.with_tmp_data_root()
    Druzhok.HostStub.use()
    BotFixtures.start_lifecycle()

    Repo.update!(
      Ecto.Changeset.change(bot,
        ruoc_partner: "app",
        ruoc_account_id: id,
        workspace: Path.join([root, bot.name, "workspace"])
      )
    )

    assert :ok = Druzhok.BotManager.delete(bot.name, wait: true)

    for route <- [
          "POST /partner/accounts",
          "DELETE /partner/accounts/:id/sites",
          "POST /partner/accounts/:id/suspend"
        ] do
      [call] = RuocStub.calls(stub, route)
      assert {"authorization", "Bearer app-secret"} in call.headers
    end
  end
end
