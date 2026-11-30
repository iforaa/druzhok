defmodule Druzhok.Runtime.HermesBotNetTest do
  @moduledoc """
  A private network for each bot (gVisor phase 1) in what hermes is given.
  Not async: it switches the host backend to `Host.Systemd`.
  """
  use ExUnit.Case, async: false

  alias Druzhok.BotNet
  alias Druzhok.Runtime.Hermes

  @instance %{
    name: "kot",
    workspace: "/tmp/druzhok-hermes-test/kot/workspace",
    telegram_token: "111:ABCDEF",
    tenant_key: "dk-kot",
    model: "m",
    owner_telegram_id: 42,
    timezone: "UTC",
    telegram_mode: "webhook",
    id: 5
  }

  defp on_systemd(_) do
    prev = Application.get_env(:druzhok, :host)
    Application.put_env(:druzhok, :host, Druzhok.Host.Systemd)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:druzhok, :host, prev),
        else: Application.delete_env(:druzhok, :host)
    end)
  end

  defp env(inst), do: Hermes.base_env(inst) |> Map.merge(Hermes.env_vars(inst))

  describe "under systemd" do
    setup :on_systemd

    test "every bot, isolated or not, reaches the proxy on the gateway" do
      assert Hermes.proxy_url() == "http://10.77.0.1:4000/v1"

      for flag <- [true, false] do
        env = env(Map.put(@instance, :net_isolated, flag))
        assert env["OPENAI_BASE_URL"] == "http://10.77.0.1:4000/v1"
        assert env["OPENROUTER_BASE_URL"] == "http://10.77.0.1:4000/v1"
        assert env["FIRECRAWL_API_URL"] == "http://10.77.0.1:4000"
      end

      mnemo = env(Map.merge(@instance, %{net_isolated: true, memory_provider: "mnemosyne"}))
      assert mnemo["MNEMOSYNE_EMBEDDING_API_URL"] == "http://10.77.0.1:4000/v1"
    end

    test "an isolated bot gets its address and listens there for the relay" do
      env = env(Map.put(@instance, :net_isolated, true))
      assert env["BOT_NET_ADDR"] == "10.78.0.5"
      assert env["TELEGRAM_WEBHOOK_HOST"] == "10.78.0.5"
      assert env["TELEGRAM_WEBHOOK_PORT"] == "20005"

      assert env(Map.merge(@instance, %{id: 300, net_isolated: true}))["BOT_NET_ADDR"] == "10.78.1.44"
    end

    test "a bot in the host netns gets no address and keeps loopback for the webhook" do
      for inst <- [@instance, Map.put(@instance, :net_isolated, false)] do
        env = env(inst)
        refute Map.has_key?(env, "BOT_NET_ADDR")
        assert env["TELEGRAM_WEBHOOK_HOST"] == "127.0.0.1"
      end
    end

    test "an id with no address in the range stays in the host netns" do
      inst = Map.merge(@instance, %{id: 70_000, net_isolated: true})
      refute BotNet.isolate?(inst)
      refute Map.has_key?(env(inst), "BOT_NET_ADDR")
    end

    test "a root image goes to BOT_ROOT only for an isolated bot; without the netns the start fails" do
      root = Map.merge(@instance, %{net_isolated: true, root_image: "20261201"})
      assert env(root)["BOT_ROOT"] == "20261201"
      assert Druzhok.BotRoot.image(root) == "20261201"

      refute Map.has_key?(env(Map.put(@instance, :net_isolated, true)), "BOT_ROOT")
      refute Map.has_key?(env(Map.put(root, :root_image, nil)), "BOT_ROOT")

      assert_raise RuntimeError, ~r/needs net_isolated/, fn ->
        env(Map.put(root, :net_isolated, false))
      end
    end

    test "gvisor goes to BOT_RUNTIME with the fork's WAL switch, only on a root in the netns" do
      gv = Map.merge(@instance, %{net_isolated: true, root_image: "20261201", runtime: "gvisor"})
      assert env(gv)["BOT_RUNTIME"] == "gvisor"
      assert env(gv)["HERMES_ALLOW_WAL_ON_SANDBOX_FS"] == "1"
      assert env(gv)["BOT_ROOT"] == "20261201"
      assert Druzhok.BotSandbox.runtime(gv) == "gvisor"

      for native <- [Map.put(gv, :runtime, "native"), Map.delete(gv, :runtime)] do
        refute Map.has_key?(env(native), "BOT_RUNTIME")
        refute Map.has_key?(env(native), "HERMES_ALLOW_WAL_ON_SANDBOX_FS")
        assert Druzhok.BotSandbox.runtime(native) == "native"
      end

      assert_raise RuntimeError, ~r/needs root_image/, fn -> env(Map.put(gv, :root_image, nil)) end
      assert_raise RuntimeError, ~r/needs net_isolated/, fn -> env(Map.put(gv, :net_isolated, false)) end
      assert Enum.reject(Map.keys(env(gv)), &(&1 =~ ~r/druzhok/i)) == Map.keys(env(gv))
    end

    test "new bots' config.yaml names the gateway" do
      yaml = Hermes.build_config_yaml(@instance)
      refute yaml =~ "127.0.0.1:4000"
      assert yaml =~ ~s(base_url: "http://10.77.0.1:4000/v1")
    end
  end

  describe "config.yaml of a gvisor bot" do
    @tag :tmp_dir
    test "a gvisor bot's config gets the cache budget its empty cgroup tree cannot give; native loses it",
         %{tmp_dir: tmp_dir} do
      # A host with netns (so gvisor counts) whose tenant files are the dev helper's.
      Druzhok.HostStub.use()
      Druzhok.HostStub.set_net_isolation(true)
      path = Path.join(tmp_dir, "config.yaml")
      File.write!(path, "model:\n  default: \"x\"\nagent:\n  max_turns: 30\n  agent_cache:\n    max_size: 4\n")
      gv = %{name: "b", model: "x", tenant_key: "k", id: 5, net_isolated: true, root_image: "20261201", runtime: "gvisor"}

      assert :ok = Hermes.sync_config(gv, tmp_dir)
      {:ok, cfg} = YamlElixir.read_from_string(File.read!(path))
      assert cfg["agent"]["agent_cache"] == %{"max_size" => 4, "memory_high_mb" => 520}

      assert :ok = Hermes.sync_config(%{gv | runtime: "native"}, tmp_dir)
      {:ok, cfg} = YamlElixir.read_from_string(File.read!(path))
      assert cfg["agent"]["agent_cache"] == %{"max_size" => 4}

      File.write!(path, "model:\n  default: \"x\"\n")
      assert :ok = Hermes.sync_config(%{gv | runtime: "native"}, tmp_dir)
      {:ok, cfg} = YamlElixir.read_from_string(File.read!(path))
      refute Map.has_key?(cfg["agent"], "agent_cache")
    end

  end

  describe "under Host.Process (dev)" do
    test "loopback, and no netns whatever the switch says" do
      assert Hermes.proxy_url() == "http://127.0.0.1:4000/v1"
      env = env(Map.put(@instance, :net_isolated, true))
      refute Map.has_key?(env, "BOT_NET_ADDR")
      assert env["TELEGRAM_WEBHOOK_HOST"] == "127.0.0.1"
    end

    test "no sandbox, whatever the switch says" do
      gv = Map.merge(@instance, %{net_isolated: true, root_image: "20261201", runtime: "gvisor"})
      refute Map.has_key?(env(gv), "BOT_RUNTIME")
      assert Druzhok.BotSandbox.runtime(gv) == "native"
    end

    @tag :tmp_dir
    test "sync_config leaves a loopback config.yaml as it is", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "config.yaml")
      File.write!(path, Hermes.build_config_yaml(@instance))
      assert :ok = Hermes.sync_config(@instance, tmp_dir)
      assert File.read!(path) =~ ~s(  base_url: "http://127.0.0.1:4000/v1")
    end
  end

  describe "the config.yaml proxy step" do
    @gw "http://10.77.0.1:4000/v1"

    test "moves model.base_url and tts.openai.base_url off the old loopback address" do
      old = Hermes.build_config_yaml(@instance)
      assert old =~ "127.0.0.1:4000"

      new = Hermes.repoint_proxy_urls(old, @gw)
      assert new =~ ~r/^model:\n(?:  .*\n)*?  base_url: "http:\/\/10\.77\.0\.1:4000\/v1"$/m
      assert new =~ ~r/^tts:\n(?:  .*\n)*?  openai:\n(?:    .*\n)*?    base_url: "http:\/\/10\.77\.0\.1:4000\/v1"$/m
      # The other two are rewritten by their own steps on every start.
      assert String.split(new, "\n") -- String.split(old, "\n") |> length() == 2
      # A second run changes nothing.
      assert Hermes.repoint_proxy_urls(new, @gw) == new
    end

    test "unquoted values and trailing comments are handled; any other value is left" do
      yaml = """
      model:
        default: "m"
        base_url: http://127.0.0.1:4000/v1  # druzhok
      tts:
        provider: openai
        openai:
          voice: alloy
          base_url: "https://api.openai.com/v1"
      custom_providers:
        - name: x
          base_url: "http://127.0.0.1:4000/v1"
      """

      new = Hermes.repoint_proxy_urls(yaml, @gw)
      assert new =~ ~s(  base_url: "http://10.77.0.1:4000/v1"  # druzhok\n)
      assert new =~ ~s(    base_url: "https://api.openai.com/v1"\n)
      assert new =~ ~s(  base_url: "http://127.0.0.1:4000/v1"\n)
    end

    test "only base_url at the block's own level, never a deeper one" do
      yaml = "model:\n  nested:\n    base_url: \"http://127.0.0.1:4000/v1\"\n  default: m\n"
      assert Hermes.repoint_proxy_urls(yaml, @gw) == yaml
      assert Hermes.repoint_proxy_urls("tts:\n  provider: openai\n", @gw) == "tts:\n  provider: openai\n"
      assert Hermes.repoint_proxy_urls("", @gw) == ""
    end
  end
end
