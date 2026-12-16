defmodule Druzhok.CpuBoostTest do
  # async: false: the `start_cpu_boost` setting is global. Bots are named one by one,
  # never `on`, so other test files' bots stay off.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  alias Druzhok.{CpuBoost, Repo, Settings}
  alias Druzhok.Runtime.Hermes

  # A gvisor runtime needs the systemd backend (BotSandbox.runtime/1), as in
  # hermes_bot_net_test.exs.
  setup do
    clear()
    prev = Application.get_env(:druzhok, :host)
    Application.put_env(:druzhok, :host, Druzhok.Host.Systemd)

    on_exit(fn ->
      clear()
      if prev, do: Application.put_env(:druzhok, :host, prev), else: Application.delete_env(:druzhok, :host)
    end)

    :ok
  end

  defp clear, do: Repo.delete_all(from(s in Settings, where: s.key == "start_cpu_boost"))

  defp bot(name, runtime) do
    %{
      name: name,
      id: 5,
      runtime: runtime,
      net_isolated: true,
      root_image: "20261201",
      tenant_key: "k",
      telegram_token: "t",
      workspace: "/tmp/druzhok-cpub/#{name}/workspace",
      telegram_mode: "webhook",
      owner_telegram_id: 42
    }
  end

  test "off by default: no env, for every bot" do
    refute CpuBoost.on?(bot("cpub_a", "gvisor"))
    refute Map.has_key?(Hermes.env_vars(bot("cpub_a", "gvisor")), "BOT_START_CPU_BOOST")
  end

  test "a list names the gvisor bots that get it; a native bot never does" do
    Settings.set("start_cpu_boost", " cpub_a , cpub_n ")
    assert Hermes.env_vars(bot("cpub_a", "gvisor"))["BOT_START_CPU_BOOST"] == "200"
    refute Map.has_key?(Hermes.env_vars(bot("cpub_b", "gvisor")), "BOT_START_CPU_BOOST")
    refute Map.has_key?(Hermes.env_vars(bot("cpub_n", "native")), "BOT_START_CPU_BOOST")
  end

  test "what a value turns on" do
    assert CpuBoost.enabled?("on", "x")
    assert CpuBoost.enabled?(" on ", "x")
    assert CpuBoost.enabled?("a,x", "x")
    refute CpuBoost.enabled?("on,", "x")
    refute CpuBoost.enabled?("", "x")
    refute CpuBoost.enabled?("off", "x")
    refute CpuBoost.enabled?(nil, "x")
  end

  test "it is a key an operator may set" do
    assert "start_cpu_boost" in Settings.keys()
  end
end
