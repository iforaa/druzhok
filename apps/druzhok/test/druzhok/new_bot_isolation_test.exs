defmodule Druzhok.NewBotIsolationTest do
  # async: false — switches the host backend and app env.
  use ExUnit.Case, async: false

  alias Druzhok.{BotManager, HostStub, Instance, NewBotIsolation, Repo}
  alias Druzhok.Runtime.Hermes

  setup do
    Druzhok.BotFixtures.with_tmp_data_root()
    HostStub.use()
    NewBotIsolation.reset_alert()

    roots = Path.join(System.tmp_dir!(), "druzhok-roots-#{System.unique_integer([:positive])}")
    File.mkdir_p!(roots)

    prev = for k <- [:new_bot_isolation, :roots_dir], do: {k, Application.fetch_env(:druzhok, k)}
    Application.put_env(:druzhok, :roots_dir, roots)

    on_exit(fn ->
      for {k, v} <- prev do
        case v do
          {:ok, v} -> Application.put_env(:druzhok, k, v)
          :error -> Application.delete_env(:druzhok, k)
        end
      end

      File.rm_rf!(roots)
    end)

    %{roots: roots}
  end

  defp create do
    name = "iso#{System.unique_integer([:positive])}"
    Druzhok.BotFixtures.cleanup_instance(name)
    {BotManager.create(name, %{telegram_token: "1:test", ruoc_api_key: "test"}), name}
  end

  defp on, do: Application.put_env(:druzhok, :new_bot_isolation, true)

  test "off (dev, test): a new bot is native and the host is not asked" do
    assert {{:ok, _}, name} = create()
    row = Repo.get_by!(Instance, name: name)
    assert {row.net_isolated, row.root_image, row.runtime} == {false, nil, "native"}
    assert HostStub.calls(:sandbox_check) == []
  end

  test "on: own netns, the newest root image and gvisor from the first start", %{roots: roots} do
    on()
    for d <- ~w(root-20261101 root-20261201 root-2026120 hermes-0.23.1 root-20261301x), do: File.mkdir_p!(Path.join(roots, d))

    assert {{:ok, _}, name} = create()
    row = Repo.get_by!(Instance, name: name)
    assert {row.net_isolated, row.root_image, row.runtime} == {true, "20261201", "gvisor"}
    assert HostStub.calls(:sandbox_check) == ["20261201"]
    # Nothing has run yet: what is running stays unset until a start.
    assert {row.started_net_isolated, row.started_root_image, row.started_runtime} == {false, nil, nil}

    # The webhook out-of-range fixture advances SQLite's sequence past 1,000,000.
    # Exercise the first shared slot with a valid netns ID for the env projection.
    HostStub.set_net_isolation(true)
    env = Hermes.env_vars(%{row | id: 1000})
    assert env["BOT_NET_ADDR"] == "10.78.3.232"
    assert env["TELEGRAM_WEBHOOK_PORT"] == "20000"
    assert env["BOT_ROOT"] == "20261201"
    assert env["BOT_RUNTIME"] == "gvisor"
  end

  test "on, no root image: refused, no row", %{roots: _} do
    on()
    assert {{:error, :isolation_unavailable}, name} = create()
    refute Repo.get_by(Instance, name: name)
    assert HostStub.calls(:sandbox_check) == []
  end

  test "on, roots dir missing: refused" do
    on()
    Application.put_env(:druzhok, :roots_dir, "/nonexistent/druzhok-roots")
    assert {{:error, :isolation_unavailable}, name} = create()
    refute Repo.get_by(Instance, name: name)
  end

  test "on, image fails the host check: refused, no row", %{roots: roots} do
    on()
    File.mkdir_p!(Path.join(roots, "root-20261201"))
    HostStub.on_sandbox_check({:error, "root-20261201 has no /usr/bin/tini"})

    assert {{:error, :isolation_unavailable}, name} = create()
    refute Repo.get_by(Instance, name: name)
    assert HostStub.calls(:sandbox_check) == ["20261201"]
  end

  test "the attrs pass the changeset rules (root needs netns, gvisor needs both)", %{roots: roots} do
    on()
    File.mkdir_p!(Path.join(roots, "root-20261201"))
    assert {:ok, attrs} = NewBotIsolation.attrs()

    cs = Instance.changeset(%Instance{}, Map.merge(%{name: "x", model: "m", workspace: "/w"}, attrs))
    assert cs.valid?

    for drop <- [:net_isolated, :root_image] do
      cs = Instance.changeset(%Instance{}, Map.merge(%{name: "x", model: "m", workspace: "/w"}, Map.delete(attrs, drop)))
      refute cs.valid?
    end
  end
end
