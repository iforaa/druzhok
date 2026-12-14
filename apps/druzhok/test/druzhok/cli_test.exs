defmodule Druzhok.CLITest do
  # async: false — app env (RuocStub) and rows in the shared test DB.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import Ecto.Query, only: [from: 2]
  alias Druzhok.{CLI, Instance, Repo, RuocStub}

  defp ago(s), do: DateTime.utc_now() |> DateTime.add(-s) |> DateTime.truncate(:second)

  defp account(id, ref, attrs \\ %{}) do
    Map.merge(
      %{"account_id" => id, "external_ref" => ref, "label" => "druzhok:#{ref}", "status" => "active",
        "plan" => "Старт", "created_at" => DateTime.to_iso8601(ago(7200))},
      attrs
    )
  end

  defp bot(name, attrs) do
    inst =
      Repo.insert!(
        struct(Instance, Map.merge(%{name: name, model: "m", workspace: "/tmp/#{name}/workspace", tenant_key: "dk-#{name}"}, attrs))
      )

    on_exit(fn -> Repo.delete_all(from(i in Instance, where: i.id == ^inst.id)) end)
    inst
  end

  defp serve_accounts(stub, list) do
    Bypass.stub(stub.bypass, "GET", "/partner/accounts", fn conn ->
      conn = RuocStub.record(stub, "GET /partner/accounts", conn)
      RuocStub.reply(conn, 200, list)
    end)
  end

  # main/1's exit status and everything it printed.
  defp run_cli(args) do
    parent = self()
    out = capture_io(fn -> capture_io(:stderr, fn -> send(parent, {:status, CLI.main(args)}) end) end)
    assert_received {:status, status}
    {status, out}
  end

  describe "ruoc_findings/2" do
    test "the four cases, and nothing for a matched bot" do
      n = System.unique_integer([:positive])
      ok = %Instance{name: "ok#{n}", owner_telegram_id: 5, ruoc_account_id: "a-ok"}
      missing = %Instance{name: "miss#{n}", ruoc_account_id: "a-gone"}
      suspended = %Instance{name: "susp#{n}", ruoc_account_id: "a-susp"}
      mismatch = %Instance{name: "mis#{n}", owner_telegram_id: 9, ruoc_account_id: "a-mis"}

      stuck = %Instance{name: "stuck#{n}", ruoc_account_id: "a-stuck", delete_requested: true,
                        delete_error: "ruoc suspend: HTTP 404", delete_failures: 3}

      accounts = [
        %{account_id: "a-ok", external_ref: "ok#{n}:5", status: "active"},
        %{account_id: "a-susp", external_ref: "susp#{n}:-", status: "suspended"},
        %{account_id: "a-mis", external_ref: "mis#{n}:8", status: "active"},
        %{account_id: "a-stuck", external_ref: "stuck#{n}:-", status: "active"},
        %{account_id: "a-orphan", external_ref: "gone:1", status: "active"},
        %{account_id: "a-old", external_ref: "old:1", status: "suspended"}
      ]

      findings = CLI.ruoc_findings(accounts, [ok, missing, suspended, mismatch, stuck])

      assert [{:orphan, %{account_id: "a-orphan"}}] = for({:orphan, _} = f <- findings, do: f)
      assert [{:missing, %{name: "miss" <> _}}] = for({:missing, _} = f <- findings, do: f)
      assert [{:suspended, %{name: "susp" <> _}, _}] = for({:suspended, _, _} = f <- findings, do: f)
      assert [{:ref_mismatch, %{name: "mis" <> _}, _, ref}] = for({:ref_mismatch, _, _, _} = f <- findings, do: f)
      assert ref == "mis#{n}:9"
      assert [{:stuck_delete, %{name: "stuck" <> _}}] = for({:stuck_delete, _} = f <- findings, do: f)
      assert length(findings) == 5
    end
  end

  describe "ruoc-check" do
    setup do
      %{stub: RuocStub.start()}
    end

    test "reports each case and exits 1; changes nothing", %{stub: stub} do
      n = System.unique_integer([:positive])
      bot("chk#{n}", %{owner_telegram_id: 3, ruoc_account_id: "a-#{n}"})
      bot("miss#{n}", %{ruoc_account_id: "a-miss#{n}"})
      bot("ref#{n}", %{ruoc_account_id: "a-ref#{n}"})
      bot("del#{n}", %{ruoc_account_id: "a-del#{n}", delete_requested: true, delete_error: "ruoc suspend: HTTP 404: no", delete_failures: 2})

      serve_accounts(stub, [
        account("a-#{n}", "chk#{n}:3"),
        account("a-ref#{n}", "ref#{n}:77"),
        account("a-del#{n}", "del#{n}:-"),
        account("a-orphan#{n}", "lost#{n}:1")
      ])

      {status, out} = run_cli(["ruoc-check"])
      assert status == 1
      assert out =~ "orphan: account a-orphan#{n}"
      assert out =~ "missing: bot miss#{n} has account a-miss#{n}"
      assert out =~ "ref mismatch: bot ref#{n} account a-ref#{n} has ref ref#{n}:77, expected ref#{n}:-"
      assert out =~ "stuck delete: bot del#{n} (2 attempts): ruoc suspend: HTTP 404: no"
      refute out =~ "bot chk#{n}"
      assert RuocStub.calls(stub, "POST /partner/accounts/:id/suspend") == []
      refute host_override?(hd(RuocStub.calls(stub, "GET /partner/accounts")), stub)
    end

    test "--suspend-orphans suspends only orphans older than an hour", %{stub: stub} do
      n = System.unique_integer([:positive])

      serve_accounts(stub, [
        account("a-old#{n}", "old#{n}:1"),
        account("a-new#{n}", "new#{n}:1", %{"created_at" => DateTime.to_iso8601(ago(600))})
      ])

      {status, out} = run_cli(["ruoc-check", "--suspend-orphans"])
      assert status == 1
      assert out =~ "suspended orphan a-old#{n}"
      assert out =~ "left orphan a-new#{n}"
      assert [%{path: path}] = RuocStub.calls(stub, "POST /partner/accounts/:id/suspend")
      assert path == "/partner/accounts/a-old#{n}/suspend"
    end

    test "a gateway failure is an error", %{stub: stub} do
      Bypass.down(stub.bypass)
      assert {1, _} = run_cli(["ruoc-check"])
    end
  end

  test "migrate-ruoc is gone" do
    assert {1, _} = run_cli(["migrate-ruoc", "x"])
  end

  defp host_override?(call, stub),
    do: List.keyfind(call.headers, "host", 0) not in [nil, {"host", "localhost:#{stub.bypass.port}"}]

  describe "group_reading" do
    setup do
      clear = fn -> Repo.delete_all(from(s in Druzhok.Settings, where: s.key == "group_reading")) end
      clear.()
      on_exit(clear)
    end

    test "settings set applies the change: bumps the bot, names a typo" do
      name = "grcli#{System.unique_integer([:positive])}"
      inst = bot(name, %{active: true})

      assert {0, out} = run_cli(["settings", "set", "group_reading=#{name},nobody-here"])
      assert out =~ "settings_seq bumped for #{name}"
      assert out =~ "no bot named nobody-here"
      assert Repo.get!(Instance, inst.id).settings_seq == 1
      assert Druzhok.Settings.get("group_reading") == "#{name},nobody-here"

      # Once it runs in that mode, the same value asks for nothing.
      Repo.update_all(from(i in Instance, where: i.id == ^inst.id), set: [started_group_reading: true])
      assert {0, out} = run_cli(["settings", "set", "group_reading=#{name}"])
      assert out =~ "settings_seq bumped for no bot"
      assert Repo.get!(Instance, inst.id).settings_seq == 1
    end

    test "group-privacy-off is a dry run unless --apply" do
      tg = Bypass.open()
      Application.put_env(:druzhok, :telegram_api_base, "http://localhost:#{tg.port}")
      on_exit(fn -> Application.delete_env(:druzhok, :telegram_api_base) end)
      test = self()
      read_all = :counters.new(1, [])

      Bypass.stub(tg, "POST", "/:bot/:method", fn conn ->
        method = conn.request_path |> String.split("/") |> List.last()
        send(test, {:tg, method})

        result =
          case method do
            "setMySettings" ->
              :counters.put(read_all, 1, 1)
              true

            "getMe" ->
              %{"id" => 1, "username" => "x_bot", "can_read_all_group_messages" => :counters.get(read_all, 1) == 1}
          end

        Plug.Conn.resp(conn, 200, Jason.encode!(%{"ok" => true, "result" => result}))
      end)

      name = "grpriv#{System.unique_integer([:positive])}"
      bot(name, %{telegram_token: "TOKPRIV"})

      assert {0, out} = run_cli(["group-privacy-off", name])
      assert out =~ "privacy on: would turn it off"
      assert out =~ "dry run"
      refute_received {:tg, "setMySettings"}

      assert {0, out} = run_cli(["group-privacy-off", "--apply", name])
      assert out =~ "privacy turned off"
      assert_received {:tg, "setMySettings"}

      assert {0, out} = run_cli(["group-privacy-off", "--apply", name])
      assert out =~ "reads every group message already"
      assert {1, _} = run_cli(["group-privacy-off", "no-such-bot"])
    end
  end

  describe "bind-cabinet" do
    test "binds one bot and prints the outcome" do
      stub = RuocStub.start()

      Bypass.stub(stub.bypass, "PUT", "/partner/accounts/:id/telegram", fn conn ->
        conn = RuocStub.record(stub, "PUT /partner/accounts/:id/telegram", conn)
        RuocStub.reply(conn, 200, %{"bot_id" => 321, "mini_app_url" => "https://oldey.dev/tg/?bot=321"})
      end)

      tg = Bypass.open()
      Application.put_env(:druzhok, :telegram_api_base, "http://localhost:#{tg.port}")
      on_exit(fn -> Application.delete_env(:druzhok, :telegram_api_base) end)
      Bypass.stub(tg, "POST", "/:bot/:method", fn conn -> Plug.Conn.resp(conn, 200, ~s({"ok":true,"result":true})) end)

      name = "cab#{System.unique_integer([:positive])}"
      bot(name, %{telegram_token: "321:x", owner_telegram_id: 9, ruoc_account_id: "acct-9"})

      assert {0, out} = run_cli(["bind-cabinet", name])
      assert out =~ "привязан, кнопка поставлена"
      assert {0, out} = run_cli(["bind-cabinet", name])
      assert out =~ "без изменений"
      assert length(RuocStub.calls(stub, "PUT /partner/accounts/:id/telegram")) == 1
      assert {1, _} = run_cli(["bind-cabinet", "no-such-bot"])
    end
  end

  describe "disk limits" do
    setup do
      Druzhok.HostStub.use()
      clear = fn -> Repo.delete_all(from(s in Druzhok.Settings, where: s.key in ["bot_disk_mb", "bot_disk_files", "bot_disk_reserve_mb"])) end
      clear.()
      on_exit(clear)
      %{name: "disk#{System.unique_integer([:positive])}"}
    end

    test "set disk_mb applies at once, without a restart; empty clears it", %{name: name} do
      inst = bot(name, %{active: true})
      assert {0, out} = run_cli(["set", name, "disk_mb=2048"])
      assert out =~ "saved"
      refute out =~ "restart"
      assert Repo.get(Instance, inst.id).disk_mb == 2048
      assert {0, _} = run_cli(["set", name, "disk_mb="])
      assert Repo.get(Instance, inst.id).disk_mb == nil
      # The kernel gets the enforced limits: shown + the 256 MB reserve.
      assert Druzhok.HostStub.quota_calls() == [{name, 2304, 225_000}, {name, 1280, 125_000}]
      assert Druzhok.HostStub.calls(:start) == []
      assert {1, _} = run_cli(["set", name, "disk_mb=0"])
    end

    test "a refused limit is reported, and the row is saved", %{name: name} do
      inst = bot(name, %{})
      Druzhok.HostStub.on_quota({:error, :nope})

      assert {:error, {:disk_limit_not_applied, :nope}} =
               Druzhok.BotSettings.update(name, %{"disk_mb" => "4096"})

      assert Repo.get(Instance, inst.id).disk_mb == 4096
      assert {1, _} = run_cli(["set", name, "disk_mb=8192"])
      assert Repo.get(Instance, inst.id).disk_mb == 8192
    end

    # Its user is made at the first start, which sets the limit.
    test "a bot that never started: saved, set at first start, not an error", %{name: name} do
      inst = bot(name, %{})
      Druzhok.HostStub.on_quota(:no_user)
      assert {0, out} = run_cli(["set", name, "disk_mb=4096"])
      assert out =~ "saved"
      assert out =~ "set at first start"
      assert Repo.get(Instance, inst.id).disk_mb == 4096
    end

    test "disk-apply sets every bot not being deleted, starting none", %{name: name} do
      bot(name, %{disk_mb: 512})
      bot(name <> "x", %{delete_requested: true})
      Druzhok.HostStub.set_quotas(:on)
      assert {0, out} = run_cli(["disk-apply"])
      assert out =~ "#{name} "
      assert out =~ "512 MB, 50000 files (enforced 768 MB, 75000 files): set"
      quotas = Druzhok.HostStub.quota_calls()
      assert {name, 768, 75_000} in quotas
      refute Enum.any?(quotas, &(elem(&1, 0) == name <> "x"))
      assert Druzhok.HostStub.calls(:start) == []

      Druzhok.Settings.set("bot_disk_mb", "off")
      assert {0, out} = run_cli(["disk-apply"])
      assert out =~ "#{name} "
      assert {name, :off, 0} in Druzhok.HostStub.quota_calls()

      Druzhok.HostStub.on_quota(:no_user)
      assert {0, out} = run_cli(["disk-apply"])
      assert out =~ "set at first start"

      Druzhok.HostStub.on_quota({:error, :nope})
      assert {1, _} = run_cli(["disk-apply"])
    end

    test "disk-apply with quotas off says so once and sets nothing", %{name: name} do
      bot(name, %{})

      for {state, line} <- [off: "quotas are off on this host", unknown: "this host has no quotas"] do
        Druzhok.HostStub.set_quotas(state)
        assert {0, out} = run_cli(["disk-apply"])
        assert out =~ line
        refute out =~ name
        refute out =~ ": set"
      end

      assert Druzhok.HostStub.quota_calls() == []
    end

    test "disk-apply that cannot tell whether quotas are on fails", %{name: name} do
      bot(name, %{})
      Druzhok.HostStub.set_quotas({:error, :sudo})
      assert {1, out} = run_cli(["disk-apply"])
      refute out =~ name
      assert Druzhok.HostStub.quota_calls() == []
    end

    test "show and list read the last check from the row", %{name: name} do
      bot(name, %{
        disk_used_kb: 512 * 1024,
        disk_limit_kb: 1024 * 1024,
        disk_files: 10,
        disk_file_limit: 100_000,
        disk_checked_at: ~U[2026-11-21 10:00:00Z]
      })

      assert {0, out} = run_cli(["show", name])
      assert out =~ "512 МБ из 1 ГБ, 10 из 100000 файлов"
      assert out =~ "1024 MB, 100000 files"
      assert out =~ "2026-11-21T10:00:00Z"
      assert {0, out} = run_cli(["list"])
      assert out =~ "512 МБ/1 ГБ 50%"
    end
  end
end
