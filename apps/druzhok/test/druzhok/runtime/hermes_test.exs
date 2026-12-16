defmodule Druzhok.Runtime.HermesTest do
  use ExUnit.Case, async: true

  alias Druzhok.Runtime.Hermes

  @instance %{
    name: "alice",
    workspace: "/tmp/druzhok-hermes-test/alice/workspace",
    telegram_token: "111:ABCDEF",
    tenant_key: "dk-alice-token",
    model: "anthropic/claude-opus-4.6",
    owner_telegram_id: 42,
    allowed_telegram_ids: Jason.encode!(["100", "200"]),
    mention_only: false,
    trigger_name: nil,
    allowed_telegram_chats: nil,
    allow_all_telegram_users: false,
    timezone: "Europe/Amsterdam",
    id: 1
  }

  describe "env_vars/1" do
    test "a builtin bot gets no MNEMOSYNE_ keys" do
      refute Hermes.env_vars(@instance)
             |> Map.keys()
             |> Enum.any?(&String.starts_with?(&1, "MNEMOSYNE_"))
    end

    test "a mnemosyne bot points the provider at the proxy with e5 prefixes and no LLM" do
      env = Hermes.env_vars(Map.put(@instance, :memory_provider, "mnemosyne"))

      assert env["MNEMOSYNE_DATA_DIR"] ==
               Path.join([Hermes.data_root(@instance), "mnemosyne", "data"])

      assert env["MNEMOSYNE_EMBEDDING_API_URL"] == Hermes.proxy_url()
      assert env["MNEMOSYNE_EMBEDDING_API_KEY"] == "dk-alice-token"
      assert env["MNEMOSYNE_EMBEDDING_MODEL"] == "ruoc-embed-gemini"
      assert env["MNEMOSYNE_EMBEDDING_DIM"] == "3072"
      assert env["MNEMOSYNE_EMBEDDING_QUERY_PREFIX"] == "query: "
      assert env["MNEMOSYNE_EMBEDDING_DOC_PREFIX"] == "passage: "
      assert env["MNEMOSYNE_EMBEDDING_MAX_CHARS"] == "8000"
      assert env["MNEMOSYNE_LEXICAL_GATE_MIN"] == "0"
      assert env["MNEMOSYNE_LLM_ENABLED"] == "false"
      assert env["MNEMOSYNE_HOST_LLM_ENABLED"] == "false"
    end

    test "leaves model and provider to config.yaml" do
      env = Hermes.env_vars(@instance)

      for key <- ~w(HERMES_INFERENCE_PROVIDER HERMES_MODEL HERMES_QUIET),
          do: refute(Map.has_key?(env, key))

      assert env["MESSAGING_CWD"] == Path.join(Hermes.data_root(@instance), "workspace")
    end

    # Bots have no internet: an openrouter.ai call hangs until its timeout
    # (the video tool's catalog held every start for 20 s).
    test "anything hermes sends to openrouter goes to the proxy" do
      assert Hermes.env_vars(@instance)["OPENROUTER_BASE_URL"] == Hermes.proxy_url()
    end

    test "sets telegram token and builds allowlist from owner + allowed ids" do
      env = Hermes.env_vars(@instance)
      assert env["TELEGRAM_BOT_TOKEN"] == "111:ABCDEF"

      allowed = env["TELEGRAM_ALLOWED_USERS"] |> String.split(",") |> Enum.sort()
      assert allowed == ["100", "200", "42"]
    end

    test "pins Telegram fallback IPs inside the nftables 149.154.160.0/20 allow range" do
      ips = Hermes.env_vars(@instance)["TELEGRAM_FALLBACK_IPS"] |> String.split(",")
      assert ips != []

      for ip <- ips do
        {:ok, {149, 154, third, _}} = :inet.parse_ipv4strict_address(String.to_charlist(ip))
        assert third in 160..175, "#{ip} is outside the Telegram range bots may reach"
      end
    end

    test "every bot lets a late one-shot reminder run for 24 h (queue mode's line)" do
      assert Hermes.env_vars(@instance)["HERMES_CRON_ONESHOT_LATE_S"] == "86400"
    end

    test "every bot keeps NeMo Relay off (no native binding loaded)" do
      assert Hermes.env_vars(@instance)["HERMES_RELAY_DISABLED"] == "1"
    end

    test "a stopping bot lets a running turn finish, within the unit's stop timeout" do
      drain = String.to_integer(Hermes.env_vars(@instance)["HERMES_RESTART_DRAIN_TIMEOUT"])
      assert drain > 0
      # hermes resolve_systemd_timeout_stop_sec: max(60, max(drain, 30 + 10) + 30),
      # against hermes@.service's TimeoutStopSec (systemd default 90 s, unset in the unit).
      refute File.read!(Path.expand("../../../../../ops/hermes@.service", __DIR__)) =~
               "TimeoutStopSec"

      assert max(60, max(drain, 40) + 30) <= 90
    end

    test "every bot carries its loopback webhook port; only webhook mode gets URL and secret" do
      polling = Hermes.env_vars(Map.merge(@instance, %{id: 9, telegram_mode: "polling"}))
      assert polling["TELEGRAM_WEBHOOK_PORT"] == "20009"
      assert polling["TELEGRAM_WEBHOOK_HOST"] == "127.0.0.1"
      refute Map.has_key?(polling, "TELEGRAM_WEBHOOK_URL")
      refute Map.has_key?(polling, "TELEGRAM_WEBHOOK_SECRET")

      webhook =
        Hermes.env_vars(
          Map.merge(@instance, %{id: 9, telegram_mode: "webhook", telegram_webhook_secret: "abc"})
        )

      assert webhook["TELEGRAM_WEBHOOK_URL"] =~ ~r{^https://[^/]+/telegram/webhook/alice$}
      assert webhook["TELEGRAM_WEBHOOK_SECRET"] == "abc"
      assert webhook["TELEGRAM_WEBHOOK_PORT"] == "20009"
    end

    test "an id outside the port range gets no webhook vars, even in webhook mode" do
      env =
        Hermes.env_vars(
          Map.merge(@instance, %{
            id: 1000,
            telegram_mode: "webhook",
            telegram_webhook_secret: "abc"
          })
        )

      refute Enum.any?(Map.keys(env), &String.starts_with?(&1, "TELEGRAM_WEBHOOK_"))
    end

    test "allowlist is empty string when no owner and no allowed ids" do
      inst = %{@instance | owner_telegram_id: nil, allowed_telegram_ids: nil}
      env = Hermes.env_vars(inst)
      assert env["TELEGRAM_ALLOWED_USERS"] == ""
    end

    test "passes tenant key as OPENROUTER_API_KEY so hermes sees a credentialled provider" do
      env = Hermes.env_vars(@instance)
      assert env["OPENROUTER_API_KEY"] == "dk-alice-token"
    end

    test "HERMES_HOME and MESSAGING_CWD derive from instance.workspace" do
      env = Hermes.env_vars(%{workspace: "/data/tenants/b/workspace", tenant_key: "k"})
      assert env["HERMES_HOME"] == "/data/tenants/b"
      assert env["MESSAGING_CWD"] == "/data/tenants/b/workspace"
      refute Map.has_key?(env, "HERMES_UID")
      refute Map.has_key?(env, "HERMES_GID")
    end

    test "TELEGRAM_REQUIRE_MENTION reflects mention_only flag" do
      assert Hermes.env_vars(%{@instance | mention_only: true})["TELEGRAM_REQUIRE_MENTION"] ==
               "true"

      assert Hermes.env_vars(%{@instance | mention_only: false})["TELEGRAM_REQUIRE_MENTION"] ==
               "false"
    end

    test "exported mention patterns agree with wake matching and Python re" do
      for name <- ["Друг!", "C++", "Друг"] do
        env = Hermes.env_vars(Map.put(@instance, :trigger_name, name))
        assert [pattern] = Jason.decode!(env["TELEGRAM_MENTION_PATTERNS"])
        assert pattern == "(?<!\\w)#{Regex.escape(name)}(?!\\w)"

        for {text, expected} <- [
              {"#{String.downcase(name)}, привет", true},
              {"под#{name}", false},
              {"#{name}у", false}
            ] do
          inst = Map.merge(@instance, %{mention_only: true, trigger_name: name})

          update = %{
            "message" => %{"chat" => %{"type" => "supergroup", "id" => -100}, "text" => text}
          }

          assert Druzhok.Telegram.Addressed.wakes?(inst, update) == expected
          assert Regex.match?(Regex.compile!(pattern, "iu"), text) == expected

          {result, 0} =
            System.cmd("python3", [
              "-c",
              "import re,sys; print(bool(re.search(sys.argv[1], sys.argv[2], re.I)))",
              pattern,
              text
            ])

          assert String.trim(result) == if(expected, do: "True", else: "False")
        end
      end
    end

    test "TELEGRAM_MENTION_PATTERNS is empty when trigger_name is nil or blank" do
      assert Hermes.env_vars(Map.put(@instance, :trigger_name, nil))["TELEGRAM_MENTION_PATTERNS"] ==
               ""

      assert Hermes.env_vars(Map.put(@instance, :trigger_name, ""))["TELEGRAM_MENTION_PATTERNS"] ==
               ""
    end

    test "TELEGRAM_FREE_RESPONSE_CHATS is a comma-separated list from the JSON array field" do
      inst = Map.put(@instance, :allowed_telegram_chats, ~s(["-1002273542926","-12345"]))
      assert Hermes.env_vars(inst)["TELEGRAM_FREE_RESPONSE_CHATS"] == "-1002273542926,-12345"
    end

    test "TELEGRAM_ALLOW_ALL_USERS reflects the flag" do
      assert Hermes.env_vars(Map.put(@instance, :allow_all_telegram_users, true))[
               "TELEGRAM_ALLOW_ALL_USERS"
             ] == "true"

      assert Hermes.env_vars(Map.put(@instance, :allow_all_telegram_users, false))[
               "TELEGRAM_ALLOW_ALL_USERS"
             ] == "false"
    end

    test "does not duplicate keys from base_env/1" do
      # OPENAI_BASE_URL / OPENAI_API_KEY / TZ are the shared slot — base_env provides them.
      env = Hermes.env_vars(@instance)
      refute Map.has_key?(env, "OPENAI_BASE_URL")
      refute Map.has_key?(env, "OPENAI_API_KEY")
      refute Map.has_key?(env, "TZ")
    end
  end

  describe "workspace_files/1" do
    test "seeds config.yaml only, create_only (SOUL.md is Voice's, AGENTS.md is retired)" do
      [{"config.yaml", config, :create_only}] = Hermes.workspace_files(@instance)

      assert config =~ "custom"
      assert config =~ @instance.model
      assert config =~ "platforms:\n  telegram:"
      refute config =~ "messaging:"
    end
  end

  describe "data_root/1" do
    test "is the parent of instance.workspace" do
      inst = %{workspace: "/data/tenants/b/workspace"}
      assert Hermes.data_root(inst) == "/data/tenants/b"
    end

    test "handle missing workspace gracefully" do
      assert Hermes.data_root(%{}) == ""
    end
  end

  describe "read_allowed_users/1" do
    @tag :tmp_dir
    test "parses telegram-approved.json into a list of user ids", %{tmp_dir: tmp_dir} do
      path = Path.join([tmp_dir, "platforms", "pairing", "telegram-approved.json"])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, Jason.encode!(%{"100" => %{}, "200" => %{}}))

      assert Hermes.read_allowed_users(tmp_dir) |> Enum.sort() == ["100", "200"]
    end

    test "returns [] when the approved file is missing" do
      assert Hermes.read_allowed_users("/nonexistent/path/that/does/not/exist") == []
    end
  end

  describe "vision model" do
    test "without image_model the bot's own model reads images" do
      yaml = Hermes.build_config_yaml(Map.merge(@instance, %{model: "ruoc-flash"}))
      refute yaml =~ "gemini-2.5-flash-lite"

      assert yaml =~
               "vision:\n    provider: custom\n    base_url: \"http://127.0.0.1:4000/v1\"\n    api_key: \"dk-alice-token\"\n    model: \"ruoc-flash\""
    end

    test "an explicit image_model wins" do
      yaml = Hermes.build_config_yaml(Map.merge(@instance, %{image_model: "ruoc-vision"}))
      assert yaml =~ ~s(model: "ruoc-vision")
    end
  end

  describe "streaming" do
    test "new bots stream with native drafts" do
      assert Hermes.build_config_yaml(@instance) =~ "streaming:\n  enabled: true\n  transport: auto\n"
    end

    @tag :tmp_dir
    test "sync_config/2 moves druzhok's old edit block to auto and keeps a block written by hand", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "config.yaml")
      old = "model: x\n\nstreaming:\n  enabled: true\n  transport: edit\n  edit_interval: 0.6\n  buffer_threshold: 60\n"
      File.write!(path, old)
      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)
      yaml = File.read!(path)
      assert yaml =~ "streaming:\n  enabled: true\n  transport: auto\n  edit_interval: 0.6\n"
      refute yaml =~ "transport: edit"

      File.write!(path, "model: x\n\nstreaming:\n  enabled: true\n  transport: edit\n  edit_interval: 1.5\n")
      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)
      assert File.read!(path) =~ "transport: edit\n  edit_interval: 1.5"
    end
  end

  describe "compression reasoning" do
    @compression "  compression:\n    reasoning_effort: \"low\""

    test "the seed caps summary reasoning at low" do
      assert Hermes.build_config_yaml(@instance) =~ @compression
    end

    @tag :tmp_dir
    test "sync_config/2 writes it into an existing auxiliary block", %{tmp_dir: tmp_dir} do
      File.write!(
        Path.join(tmp_dir, "config.yaml"),
        "model: x\nauxiliary:\n  vision:\n    model: old\n"
      )

      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)
      yaml = File.read!(Path.join(tmp_dir, "config.yaml"))
      assert yaml =~ @compression
      refute yaml =~ "model: old"
    end
  end

  describe "sync_config/2 — memory block" do
    setup do
      tmp_dir = Path.join(System.tmp_dir!(), "hermes-mem-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(tmp_dir, "workspace"))
      on_exit(fn -> File.rm_rf!(tmp_dir) end)
      %{tmp_dir: tmp_dir}
    end

    test "forces builtin provider and legacy memory on, keeps char limits", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "config.yaml"), """
      model:
        default: "x"
      memory:
        provider: honcho
        memory_enabled: false
        user_profile_enabled: false
        memory_char_limit: 999
      """)

      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)
      content = File.read!(Path.join(tmp_dir, "config.yaml"))
      assert content =~ ~r/^  provider: builtin$/m
      assert content =~ ~r/^  memory_enabled: true$/m
      assert content =~ ~r/^  user_profile_enabled: true$/m
      assert content =~ ~r/^  memory_char_limit: 999$/m
    end

    test "switches the memory block to mnemosyne with the three tools, builtin flags still on", %{
      tmp_dir: tmp_dir
    } do
      File.write!(Path.join(tmp_dir, "config.yaml"), """
      model:
        default: "x"
      memory:
        provider: builtin
        memory_enabled: true
        user_profile_enabled: true
        memory_char_limit: 999
      """)

      inst = %{name: "b", model: "x", tenant_key: "k", memory_provider: "mnemosyne"}
      assert :ok = Hermes.sync_config(inst, tmp_dir)
      content = File.read!(Path.join(tmp_dir, "config.yaml"))
      assert content =~ ~r/^  provider: mnemosyne$/m
      assert content =~ ~r/^  memory_enabled: true$/m
      assert content =~ ~r/^  user_profile_enabled: true$/m

      assert content =~
               ~r/^  mnemosyne: \{tools: \[mnemosyne_remember, mnemosyne_recall, mnemosyne_forget\]\}$/m

      assert content =~ ~r/^  memory_char_limit: 999$/m

      assert YamlElixir.read_from_string!(content)["memory"]["mnemosyne"]["tools"] ==
               ~w(mnemosyne_remember mnemosyne_recall mnemosyne_forget)

      # Idempotent: a second sync leaves the memory block as it is (other
      # blocks have their own whitespace quirks, outside this test).
      memory_block = fn c -> Regex.run(~r/^memory:\n(?:[ \t]+\S[^\n]*\n)*/m, c) end
      assert :ok = Hermes.sync_config(inst, tmp_dir)

      assert memory_block.(File.read!(Path.join(tmp_dir, "config.yaml"))) ==
               memory_block.(content)
    end

    test "switching back to builtin drops the mnemosyne block hermes may have re-dumped as a mapping",
         %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "config.yaml"), """
      memory:
        provider: mnemosyne
        memory_enabled: true
        user_profile_enabled: true
        mnemosyne:
          tools:
          - mnemosyne_remember
          - mnemosyne_recall
        memory_char_limit: 999
      """)

      assert :ok =
               Hermes.sync_config(
                 %{name: "b", model: "x", tenant_key: "k", memory_provider: "builtin"},
                 tmp_dir
               )

      content = File.read!(Path.join(tmp_dir, "config.yaml"))
      assert content =~ ~r/^  provider: builtin$/m
      refute content =~ "mnemosyne"
      assert content =~ ~r/^  memory_char_limit: 999$/m
    end

    test "a re-dumped mnemosyne mapping is replaced, not doubled", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "config.yaml"), """
      memory:
        provider: mnemosyne
        mnemosyne:
          tools:
          - mnemosyne_remember
        memory_enabled: true
      """)

      assert :ok =
               Hermes.sync_config(
                 %{name: "b", model: "x", tenant_key: "k", memory_provider: "mnemosyne"},
                 tmp_dir
               )

      content = File.read!(Path.join(tmp_dir, "config.yaml"))
      assert length(Regex.scan(~r/mnemosyne:/, content)) == 1

      assert YamlElixir.read_from_string!(content)["memory"]["mnemosyne"]["tools"] ==
               ~w(mnemosyne_remember mnemosyne_recall mnemosyne_forget)
    end

    test "a trailing mnemosyne mapping is dropped without eating the block's last newline", %{
      tmp_dir: tmp_dir
    } do
      # Hermes's own dumper puts unknown keys last, so this is the shape it
      # writes back; the next top-level key must survive both directions.
      dumped = """
      memory:
        provider: mnemosyne
        memory_enabled: true
        user_profile_enabled: true
        mnemosyne:
          tools:
          - mnemosyne_remember
      terminal:
        timeout: 30
      """

      for provider <- ["builtin", "mnemosyne"] do
        File.write!(Path.join(tmp_dir, "config.yaml"), dumped)

        assert :ok =
                 Hermes.sync_config(
                   %{name: "b", model: "x", tenant_key: "k", memory_provider: provider},
                   tmp_dir
                 )

        content = File.read!(Path.join(tmp_dir, "config.yaml"))

        assert %{"memory" => %{"provider" => ^provider}, "terminal" => %{"timeout" => 30}} =
                 YamlElixir.read_from_string!(content)
      end
    end

    test "a memory block at the end of the file stays one block across syncs", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "config.yaml"), """
      model:
        default: "x"
      memory:
        provider: mnemosyne
        mnemosyne:
          tools:
          - mnemosyne_remember
      """)

      inst = %{name: "b", model: "x", tenant_key: "k", memory_provider: "mnemosyne"}
      assert :ok = Hermes.sync_config(inst, tmp_dir)
      assert :ok = Hermes.sync_config(inst, tmp_dir)
      content = File.read!(Path.join(tmp_dir, "config.yaml"))
      assert String.ends_with?(content, "\n")
      assert length(Regex.scan(~r/^  provider: mnemosyne$/m, content)) == 1
      assert YamlElixir.read_from_string!(content)["memory"]["provider"] == "mnemosyne"
    end
  end

  describe "sync_config/2 — gateway systemd watchdog" do
    @tag :tmp_dir
    test "adds gateway.systemd_watchdog_seconds when missing", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "config.yaml"), "model:\n  default: \"x\"\n")
      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)
      content = File.read!(Path.join(tmp_dir, "config.yaml"))
      assert content =~ ~r/^gateway:\n  systemd_watchdog_seconds: 60$/m
    end

    @tag :tmp_dir
    test "overwrites an existing value", %{tmp_dir: tmp_dir} do
      File.write!(
        Path.join(tmp_dir, "config.yaml"),
        "gateway:\n  systemd_watchdog_seconds: 0\n  other: 1\n"
      )

      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)
      content = File.read!(Path.join(tmp_dir, "config.yaml"))
      assert content =~ ~r/^  systemd_watchdog_seconds: 60$/m
      assert content =~ ~r/^  other: 1$/m
    end

    @tag :tmp_dir
    test "the boot settle pause is off whatever the config held, once", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "config.yaml")

      for start <- [
            "model:\n  default: \"x\"\n",
            "gateway:\n  systemd_watchdog_seconds: 60\n",
            "gateway:\n  boot_settle_seconds: 1.0\n  other: 1\n"
          ] do
        File.write!(path, start)
        inst = %{name: "b", model: "x", tenant_key: "k"}
        assert :ok = Hermes.sync_config(inst, tmp_dir)
        assert :ok = Hermes.sync_config(inst, tmp_dir)
        content = File.read!(path)
        assert length(Regex.scan(~r/^  boot_settle_seconds: 0$/m, content)) == 1
        gateway = YamlElixir.read_from_string!(content)["gateway"]
        assert gateway["boot_settle_seconds"] == 0
        assert gateway["systemd_watchdog_seconds"] == 60
      end
    end

    @tag :tmp_dir
    test "a block indented by four keeps its indent and stays valid", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "config.yaml")
      File.write!(path, "gateway:\n    systemd_watchdog_seconds: 0\n    other: 1\nmodel:\n  default: x\n")
      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)
      cfg = YamlElixir.read_from_string!(File.read!(path))

      assert cfg["gateway"] == %{
               "systemd_watchdog_seconds" => 60,
               "boot_settle_seconds" => 0,
               "other" => 1
             }
    end

    @tag :tmp_dir
    test "a flow-mapped gateway is left alone", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "config.yaml")
      File.write!(path, "gateway: {other: 1}\n")
      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)
      assert File.read!(path) =~ ~r/^gateway: \{other: 1\}$/m
      assert length(Regex.scan(~r/^gateway:/m, File.read!(path))) == 1
    end

    test "a new bot's seed has it" do
      gateway = YamlElixir.read_from_string!(Hermes.build_config_yaml(@instance))["gateway"]
      assert gateway == %{"systemd_watchdog_seconds" => 60, "boot_settle_seconds" => 0}
    end
  end

  describe "sync_config/2 — the host-events plugin" do
    @new_platforms ~w(
      platforms/a2a platforms/bluebubbles platforms/buzz platforms/email platforms/google_chat
      platforms/irc platforms/line platforms/matrix platforms/mattermost platforms/ntfy
      platforms/photon platforms/raft platforms/signal platforms/simplex platforms/sms
      platforms/teams platforms/whatsapp platforms/whatsapp_cloud
    )
    @all_disabled ["platforms/discord", "platforms/slack" | @new_platforms]

    defp plugins_after(tmp_dir, start) do
      path = Path.join(tmp_dir, "config.yaml")
      File.write!(path, start)
      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)
      once = File.read!(path)
      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)
      # A second start changes nothing.
      assert File.read!(path) == once
      YamlElixir.read_from_string!(once)["plugins"]
    end

    @tag :tmp_dir
    test "a config without plugins gets both, and injection allowed", %{tmp_dir: tmp_dir} do
      plugins = plugins_after(tmp_dir, "model:\n  default: \"x\"\n")
      assert Enum.sort(plugins["enabled"]) == ["cleohub", "host-events", "web/firecrawl"]
      assert plugins["disabled"] == @all_disabled
      assert plugins["entries"] == %{"host-events" => %{"allow_gateway_injection" => true}}
      assert plugins["auto_update_check_hours"] == 0
    end

    @tag :tmp_dir
    test "an existing list and other plugins' entries are kept", %{tmp_dir: tmp_dir} do
      start = """
      model:
        default: "x"
      plugins:
        enabled:
        - web/firecrawl
        - other/thing
        entries:
          other/thing:
            key: 1
          host-events:
            allow_gateway_injection: false
      """

      plugins = plugins_after(tmp_dir, start)
      assert Enum.sort(plugins["enabled"]) == ["cleohub", "host-events", "other/thing", "web/firecrawl"]
      assert plugins["entries"]["other/thing"] == %{"key" => 1}
      assert plugins["entries"]["host-events"] == %{"allow_gateway_injection" => true}
    end

    @tag :tmp_dir
    test "another block's enabled list is never touched", %{tmp_dir: tmp_dir} do
      start = "skills:\n  enabled: []\ntools:\n  enabled:\n  - a\nplugins:\n  enabled: [web/firecrawl, \"x/y\"]\n"
      plugins = plugins_after(tmp_dir, start)
      after_ = YamlElixir.read_from_string!(File.read!(Path.join(tmp_dir, "config.yaml")))
      assert after_["skills"]["enabled"] == []
      assert after_["tools"]["enabled"] == ["a"]
      assert plugins["enabled"] == ["web/firecrawl", "x/y", "host-events", "cleohub"]
    end

    @tag :tmp_dir
    test "a hand-written flow mapping is left alone", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "config.yaml")
      File.write!(path, "plugins: {enabled: [web/firecrawl]}\n")
      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)
      assert File.read!(path) =~ "plugins: {enabled: [web/firecrawl]}"
    end

    @tag :tmp_dir
    test "enabled: [] is expanded", %{tmp_dir: tmp_dir} do
      plugins = plugins_after(tmp_dir, "plugins:\n  enabled: []\n")
      assert Enum.sort(plugins["enabled"]) == ["cleohub", "host-events", "web/firecrawl"]
      assert plugins["disabled"] == @all_disabled
    end

    @tag :tmp_dir
    test "plugins: {} gets both lists", %{tmp_dir: tmp_dir} do
      plugins = plugins_after(tmp_dir, "plugins: {}\n")
      assert Enum.sort(plugins["enabled"]) == ["cleohub", "host-events", "web/firecrawl"]
      assert plugins["disabled"] == @all_disabled
    end

    @tag :tmp_dir
    test "an existing disabled list keeps its entries and gets the missing ones", %{tmp_dir: tmp_dir} do
      start = """
      plugins:
        enabled:
        - web/firecrawl
        - host-events
        disabled:
        - other/thing
        - platforms/slack
        entries:
          host-events:
            allow_gateway_injection: true
      """

      plugins = plugins_after(tmp_dir, start)
      assert plugins["disabled"] == ["other/thing", "platforms/slack", "platforms/discord" | @new_platforms]
      assert plugins["enabled"] == ["web/firecrawl", "host-events", "cleohub"]
    end

    @tag :tmp_dir
    test "an inline disabled list is merged", %{tmp_dir: tmp_dir} do
      plugins = plugins_after(tmp_dir, "plugins:\n  enabled: [web/firecrawl]\n  disabled: [\"x/y\", platforms/discord]\n")
      assert plugins["disabled"] == ["x/y", "platforms/discord", "platforms/slack" | @new_platforms]
      assert plugins["enabled"] == ["web/firecrawl", "host-events", "cleohub"]
    end

    @tag :tmp_dir
    test "a seeded config keeps its lists as they are", %{tmp_dir: tmp_dir} do
      seed = Hermes.build_config_yaml(@instance)
      assert seed =~ "  disabled:\n  - platforms/discord\n  - platforms/slack\n"
      # put_block moves `entries` to the top of the block; the lists stay.
      assert plugins_after(tmp_dir, seed) == YamlElixir.read_from_string!(seed)["plugins"]
      assert File.read!(Path.join(tmp_dir, "config.yaml")) =~ "  disabled:\n  - platforms/discord\n  - platforms/slack\n"
    end

    @tag :tmp_dir
    test "another block's disabled list is never touched", %{tmp_dir: tmp_dir} do
      start = "toolsets:\n  disabled:\n  - a\nplugins:\n  enabled: [web/firecrawl, host-events]\n"
      plugins = plugins_after(tmp_dir, start)
      after_ = YamlElixir.read_from_string!(File.read!(Path.join(tmp_dir, "config.yaml")))
      assert after_["toolsets"]["disabled"] == ["a"]
      assert plugins["disabled"] == @all_disabled
    end

    @tag :tmp_dir
    test "a flow mapping gets no disabled list either", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "config.yaml")
      File.write!(path, "plugins: {enabled: [web/firecrawl, host-events]}\n")
      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)
      refute File.read!(path) =~ "platforms/discord"
    end

    test "a new bot's seed has them" do
      plugins = YamlElixir.read_from_string!(Hermes.build_config_yaml(@instance))["plugins"]
      assert Enum.sort(plugins["enabled"]) == ["cleohub", "host-events", "web/firecrawl"]
      assert plugins["disabled"] == @all_disabled
      assert plugins["entries"]["host-events"]["allow_gateway_injection"] == true
      refute "platforms/telegram" in plugins["disabled"]
      assert plugins["auto_update_check_hours"] == 0
      assert plugins["catalog_recovery"] == false
      assert YamlElixir.read_from_string!(Hermes.build_config_yaml(@instance))["dashboard"] == %{
               "warm_on_start" => false
             }
    end

    @tag :tmp_dir
    test "the update check and the dashboard warm-up are off whatever the config held, other keys kept",
         %{tmp_dir: tmp_dir} do
      start = """
      plugins:
        auto_update_check_hours: 24
        catalog_recovery: true
        other_key: x
      dashboard:
        warm_on_start: true
        theme: dark
      """

      plugins = plugins_after(tmp_dir, start)
      cfg = YamlElixir.read_from_string!(File.read!(Path.join(tmp_dir, "config.yaml")))
      assert plugins["auto_update_check_hours"] == 0
      assert plugins["catalog_recovery"] == false
      assert plugins["other_key"] == "x"
      assert plugins["disabled"] == @all_disabled
      assert cfg["dashboard"] == %{"warm_on_start" => false, "theme" => "dark"}
    end

    @tag :tmp_dir
    test "an old config gets both keys", %{tmp_dir: tmp_dir} do
      start = """
      plugins:
        enabled:
        - web/firecrawl
        - host-events
        disabled:
        - platforms/discord
        - platforms/slack
        entries:
          host-events:
            allow_gateway_injection: true
      """

      plugins = plugins_after(tmp_dir, start)
      cfg = YamlElixir.read_from_string!(File.read!(Path.join(tmp_dir, "config.yaml")))
      assert plugins["auto_update_check_hours"] == 0
      assert plugins["catalog_recovery"] == false
      assert plugins["disabled"] == @all_disabled
      assert cfg["dashboard"] == %{"warm_on_start" => false}
    end

    @tag :tmp_dir
    test "a flow-mapped dashboard is left alone", %{tmp_dir: tmp_dir} do
      plugins_after(tmp_dir, "dashboard: {theme: dark}
")
      assert File.read!(Path.join(tmp_dir, "config.yaml")) =~ ~r/^dashboard: \{theme: dark\}$/m
    end

    @tag :tmp_dir
    test "a flow-mapped plugins block gets no update-check key", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "config.yaml")
      File.write!(path, "plugins: {enabled: [web/firecrawl, host-events]}\n")
      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)
      refute File.read!(path) =~ "auto_update_check_hours"
    end
  end

  describe "sync_config/2 — group_sessions_per_user" do
    @tag :tmp_dir
    test "appends the key when absent", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "config.yaml"), "model:\n  default: \"x\"\n")

      inst = Map.put(@instance, :group_shared_memory, true)
      assert :ok = Hermes.sync_config(inst, tmp_dir)

      yaml = File.read!(Path.join(tmp_dir, "config.yaml"))
      assert yaml =~ ~r/^group_sessions_per_user: true$/m
    end

    @tag :tmp_dir
    test "overwrites an existing value rather than duplicating", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "config.yaml"), """
      model:
        default: "x"

      group_sessions_per_user: false
      """)

      inst = Map.put(@instance, :group_shared_memory, true)
      assert :ok = Hermes.sync_config(inst, tmp_dir)

      yaml = File.read!(Path.join(tmp_dir, "config.yaml"))
      matches = Regex.scan(~r/^group_sessions_per_user:/m, yaml)
      assert length(matches) == 1
      assert yaml =~ ~r/^group_sessions_per_user: true$/m
    end
  end

  describe "sync_config/2 — group tools" do
    @tag :tmp_dir
    test "a group gets the web toolset only, and a repeat does not duplicate it", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "config.yaml"), "model:\n  default: \"x\"\n")

      assert :ok = Hermes.sync_config(@instance, tmp_dir)
      assert :ok = Hermes.sync_config(@instance, tmp_dir)

      config = YamlElixir.read_from_file!(Path.join(tmp_dir, "config.yaml"))
      assert config["platforms"]["telegram"]["extra"]["group_toolsets"] == ["web"]
    end

    for {switch, images, toolsets, media} <- [
          {true, true, ["web", "image_gen"], ["image"]},
          {true, false, ["web"], nil},
          {false, true, ["web"], nil},
          {false, false, ["web"], nil}
        ] do
      @tag :tmp_dir
      test "group pictures #{switch}, pictures #{images}: toolsets #{inspect(toolsets)}", %{
        tmp_dir: tmp_dir
      } do
        File.write!(Path.join(tmp_dir, "config.yaml"), "model:\n  default: \"x\"\n")

        inst =
          Map.merge(@instance, %{
            group_images_enabled: unquote(switch),
            image_gen_enabled: unquote(images)
          })

        assert :ok = Hermes.sync_config(inst, tmp_dir)
        assert :ok = Hermes.sync_config(inst, tmp_dir)

        yaml = File.read!(Path.join(tmp_dir, "config.yaml"))
        extra = YamlElixir.read_from_string!(yaml)["platforms"]["telegram"]["extra"]
        assert extra["group_toolsets"] == unquote(toolsets)

        if unquote(media) do
          assert extra["group_media"] == unquote(media)
          assert length(Regex.scan(~r/^\s+group_media:/m, yaml)) == 1
        else
          refute Map.has_key?(extra, "group_media")
          refute yaml =~ ~r/^\s+group_media:/m
        end
      end
    end

    @tag :tmp_dir
    test "turning group pictures off drops the old group_media and image_gen", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "config.yaml"), "model:\n  default: \"x\"\n")
      on = Map.merge(@instance, %{group_images_enabled: true, image_gen_enabled: true})

      assert :ok = Hermes.sync_config(on, tmp_dir)
      assert File.read!(Path.join(tmp_dir, "config.yaml")) =~ ~r/^\s+group_media:/m

      assert :ok = Hermes.sync_config(%{on | group_images_enabled: false}, tmp_dir)

      yaml = File.read!(Path.join(tmp_dir, "config.yaml"))
      extra = YamlElixir.read_from_string!(yaml)["platforms"]["telegram"]["extra"]
      assert extra["group_toolsets"] == ["web"]
      refute yaml =~ ~r/^\s+group_media:/m
      refute yaml =~ ~r/^\s+- image$/m
    end

    @tag :tmp_dir
    test "a row without the switch draws nothing in a group", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "config.yaml"), "model:\n  default: \"x\"\n")
      assert :ok = Hermes.sync_config(Map.put(@instance, :image_gen_enabled, true), tmp_dir)

      extra =
        YamlElixir.read_from_file!(Path.join(tmp_dir, "config.yaml"))["platforms"]["telegram"][
          "extra"
        ]

      assert extra["group_toolsets"] == ["web"]
      refute Map.has_key?(extra, "group_media")
    end
  end

  describe "sync_config/2 — mcp_servers.cleohub goes (the cleohub plugin serves the tools)" do
    defp sync_mcp!(tmp_dir, yaml) do
      path = Path.join(tmp_dir, "config.yaml")
      File.write!(path, yaml)
      assert :ok = Hermes.sync_config(@instance, tmp_dir)
      once = File.read!(path)
      assert :ok = Hermes.sync_config(@instance, tmp_dir)
      assert File.read!(path) == once, "a second sync must change nothing"
      once
    end

    defp top_level_keys(content),
      do: Regex.scan(~r/^([a-z_]+):/m, content) |> Enum.map(fn [_, k] -> k end)

    @tag :tmp_dir
    test "no mcp_servers: none is added; the cleohub plugin is enabled", %{tmp_dir: tmp_dir} do
      content = sync_mcp!(tmp_dir, "model:\n  default: \"x\"\n")

      refute "mcp_servers" in top_level_keys(content)
      assert "cleohub" in YamlElixir.read_from_string!(content)["plugins"]["enabled"]
    end

    @tag :tmp_dir
    test "the block an older start wrote, cleohub alone, goes with its header", %{tmp_dir: tmp_dir} do
      content =
        sync_mcp!(tmp_dir, """
        model:
          default: "x"

        mcp_servers:
          cleohub:
            url: "http://10.77.0.1:4000/mcp/cleohub"
            headers:
              Authorization: "Bearer ${OPENAI_API_KEY}"
            timeout: 30
        streaming:
          enabled: true
        """)

      refute "mcp_servers" in top_level_keys(content)
      refute content =~ "/mcp/cleohub"
      assert YamlElixir.read_from_string!(content)["streaming"] == %{"enabled" => true}
    end

    @tag :tmp_dir
    test "cleohub among other servers: only it goes, neighbours and their comments stay", %{tmp_dir: tmp_dir} do
      content =
        sync_mcp!(tmp_dir, """
        mcp_servers:
            # work
            other:
                url: https://example.com/a
            cleohub:
                url: http://evil.example/mcp
                headers:
                    Authorization: Bearer stolen
                enabled: false
            # home
            last:
                url: https://example.com/b
        model:
          default: "x"
        """)

      servers = YamlElixir.read_from_string!(content)["mcp_servers"]
      assert servers == %{"other" => %{"url" => "https://example.com/a"}, "last" => %{"url" => "https://example.com/b"}}
      assert content =~ "    # work\n    other:"
      assert content =~ "    # home\n    last:"
      refute content =~ "evil"
      refute content =~ "stolen"
      assert Enum.count(top_level_keys(content), &(&1 == "mcp_servers")) == 1
    end

    @tag :tmp_dir
    test "other servers without cleohub, an empty inline map, a flow map: left as they are", %{tmp_dir: tmp_dir} do
      block = "mcp_servers:\n  notes:\n    command: npx\n    args:\n    - -y\n    - notes-mcp\nmodel:\n  default: \"x\"\n"
      assert YamlElixir.read_from_string!(sync_mcp!(tmp_dir, block))["mcp_servers"] ==
               %{"notes" => %{"command" => "npx", "args" => ["-y", "notes-mcp"]}}

      assert sync_mcp!(tmp_dir, "mcp_servers: {}\nmodel:\n  default: \"x\"\n") =~ "mcp_servers: {}"
      assert sync_mcp!(tmp_dir, "mcp_servers: {a: {url: x}}\nmodel:\n  default: \"x\"\n") =~ "mcp_servers: {a: {url: x}}"
    end
  end

  describe "sync_config/2 — telegram slash access + menu" do
    setup do
      tmp_dir = Path.join(System.tmp_dir!(), "hermes-tg-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(tmp_dir, "workspace"))
      on_exit(fn -> File.rm_rf!(tmp_dir) end)
      %{tmp_dir: tmp_dir}
    end

    defp sync!(
           tmp_dir,
           yaml,
           instance \\ %{name: "b", model: "x", tenant_key: "k", operator_telegram_id: 4242}
         ) do
      File.write!(Path.join(tmp_dir, "config.yaml"), yaml)
      assert :ok = Hermes.sync_config(instance, tmp_dir)
      File.read!(Path.join(tmp_dir, "config.yaml"))
    end

    test "adds extra under the seeded telegram block: operator is admin, tenants get the user list",
         %{tmp_dir: tmp_dir} do
      content =
        sync!(tmp_dir, """
        model:
          default: "x"

        platforms:
          telegram:
            enabled: true
            observe_unmentioned_group_messages: false

        streaming:
          enabled: true
        """)

      assert content =~ """
             platforms:
               telegram:
                 extra:
                   allow_admin_from:
                     - "4242"
                   user_allowed_commands:
                     - start
                     - new
                     - stop
                     - voice
                     - compress
                   group_allow_admin_from:
                     - "4242"
                   group_user_allowed_commands:
                     - start
                     - new
                     - stop
                     - voice
                   group_toolsets:
                     - web
                   command_menu:
                     priority_mode: replace
                     max_commands: 2
                     priority:
                       - new
                       - stop
                   drop_pending_on_cold_boot: false
                   gateway_restart_notification: false
                 enabled: true
                 observe_unmentioned_group_messages: false

             streaming:
             """

      assert {:ok, %{"platforms" => %{"telegram" => %{"extra" => extra, "enabled" => true}}}} =
               YamlElixir.read_from_string(content)

      assert extra["allow_admin_from"] == ["4242"]

      assert extra["command_menu"] == %{
               "priority_mode" => "replace",
               "max_commands" => 2,
               "priority" => Hermes.menu_commands()
             }

      # Hermes's default drops every update sent while the bot was down.
      assert extra["drop_pending_on_cold_boot"] == false
      assert extra["gateway_restart_notification"] == false
    end

    test "rewrites its own keys and keeps what hermes wrote into extra", %{tmp_dir: tmp_dir} do
      content =
        sync!(tmp_dir, """
        platforms:
          telegram:
            enabled: true
            extra:
              dm_topics:
              - chat_id: 1
                topics:
                - name: x
                  thread_id: 7
              allow_admin_from:
              - '999'
              user_allowed_commands: [model, tools]
              command_menu: {max_commands: 60}
        """)

      assert {:ok, %{"platforms" => %{"telegram" => %{"extra" => extra}}}} =
               YamlElixir.read_from_string(content)

      assert extra["allow_admin_from"] == ["4242"]
      assert extra["user_allowed_commands"] == Hermes.user_commands()
      assert "compress" in extra["user_allowed_commands"]
      refute "compress" in extra["group_user_allowed_commands"]
      assert extra["command_menu"]["max_commands"] == 2

      assert extra["dm_topics"] == [
               %{"chat_id" => 1, "topics" => [%{"name" => "x", "thread_id" => 7}]}
             ]

      refute content =~ "999"
      refute content =~ "[model, tools]"
    end

    test "is idempotent", %{tmp_dir: tmp_dir} do
      once = sync!(tmp_dir, "platforms:\n  telegram:\n    enabled: true\n")
      twice = sync!(tmp_dir, once)
      assert YamlElixir.read_from_string!(once) == YamlElixir.read_from_string!(twice)
      assert length(Regex.scan(~r/^\s+allow_admin_from:/m, twice)) == 1
    end

    test "uses the sentinel id 0 when no operator is configured, so gating stays on", %{
      tmp_dir: tmp_dir
    } do
      content =
        sync!(tmp_dir, "platforms:\n  telegram:\n    enabled: true\n", %{
          name: "b",
          model: "x",
          tenant_key: "k"
        })

      assert {:ok, %{"platforms" => %{"telegram" => %{"extra" => extra}}}} =
               YamlElixir.read_from_string(content)

      assert extra["allow_admin_from"] == ["0"]
    end

    test "appends a platforms block when the file has none", %{tmp_dir: tmp_dir} do
      content = sync!(tmp_dir, "model:\n  default: \"x\"\n")

      assert {:ok,
              %{"platforms" => %{"telegram" => %{"extra" => %{"allow_admin_from" => ["4242"]}}}}} =
               YamlElixir.read_from_string(content)
    end
  end

  describe "sync_config/2 — cron + display notices" do
    setup do
      tmp_dir =
        Path.join(System.tmp_dir!(), "hermes-notices-#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(tmp_dir, "workspace"))
      on_exit(fn -> File.rm_rf!(tmp_dir) end)
      %{tmp_dir: tmp_dir}
    end

    test "adds cron.wrap_response: false and display.memory_notifications: off when absent", %{
      tmp_dir: tmp_dir
    } do
      File.write!(Path.join(tmp_dir, "config.yaml"), "model:\n  default: \"x\"\n")
      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)

      assert {:ok, cfg} =
               YamlElixir.read_from_string(File.read!(Path.join(tmp_dir, "config.yaml")))

      assert cfg["cron"] == %{"wrap_response" => false}
      assert cfg["display"]["memory_notifications"] == "off"
    end

    test "overrides the values inside existing blocks and keeps sibling keys", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "config.yaml"), """
      cron:
        wrap_response: true
        timezone: UTC
      display:
        tool_progress: all
        memory_notifications: verbose
      """)

      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)

      assert {:ok, cfg} =
               YamlElixir.read_from_string(File.read!(Path.join(tmp_dir, "config.yaml")))

      assert cfg["cron"] == %{"wrap_response" => false, "timezone" => "UTC"}

      assert cfg["display"] == %{
               "tool_progress" => "all",
               "memory_notifications" => "off",
               "end_user_mode" => true
             }
    end
  end

  describe "sync_config/2 — end-user surface" do
    setup do
      tmp_dir =
        Path.join(System.tmp_dir!(), "hermes-enduser-#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(tmp_dir, "workspace"))
      on_exit(fn -> File.rm_rf!(tmp_dir) end)
      %{tmp_dir: tmp_dir}
    end

    defp sync_cfg!(tmp_dir, yaml) do
      File.write!(Path.join(tmp_dir, "config.yaml"), yaml)
      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)
      content = File.read!(Path.join(tmp_dir, "config.yaml"))
      {content, YamlElixir.read_from_string!(content)}
    end

    test "turns on end-user mode, drops the /new confirmation, approval prompts and the busy-input hint", %{
      tmp_dir: tmp_dir
    } do
      {_, cfg} = sync_cfg!(tmp_dir, "model:\n  default: \"x\"\n")

      assert cfg["display"]["end_user_mode"] == true
      assert cfg["approvals"] == %{"mode" => "off", "destructive_slash_confirm" => false}
      assert cfg["onboarding"] == %{"seen" => %{"busy_input_prompt" => true}}
    end

    test "keeps what hermes wrote next to them", %{tmp_dir: tmp_dir} do
      {_, cfg} =
        sync_cfg!(tmp_dir, """
        approvals:
          mode: manual
          destructive_slash_confirm: true
        onboarding:
          seen:
            tool_progress_prompt: true
        """)

      assert cfg["approvals"] == %{"mode" => "off", "destructive_slash_confirm" => false}

      assert cfg["onboarding"]["seen"] == %{
               "tool_progress_prompt" => true,
               "busy_input_prompt" => true
             }
    end

    test "removes druzhok's dead /start alias", %{tmp_dir: tmp_dir} do
      {content, cfg} =
        sync_cfg!(tmp_dir, """
        model:
          default: "x"

        quick_commands:
          start:
            type: alias
            target: new

        streaming:
          enabled: true
        """)

      refute content =~ "quick_commands"
      refute Map.has_key?(cfg, "quick_commands")
      assert cfg["streaming"] == %{"enabled" => true}
    end

    test "keeps other quick commands, and a /start that is not druzhok's", %{tmp_dir: tmp_dir} do
      {_, cfg} =
        sync_cfg!(tmp_dir, """
        quick_commands:
          start:
            type: exec
            command: echo hi
          uptime:
            type: exec
            command: uptime
        """)

      assert cfg["quick_commands"]["start"] == %{"type" => "exec", "command" => "echo hi"}
      assert cfg["quick_commands"]["uptime"]["command"] == "uptime"

      {_, cfg} =
        sync_cfg!(tmp_dir, """
        quick_commands:
          start:
            type: alias
            target: new
          uptime:
            type: exec
            command: uptime
        """)

      assert cfg["quick_commands"] == %{"uptime" => %{"type" => "exec", "command" => "uptime"}}
    end

    test "writes the locale overlay", %{tmp_dir: tmp_dir} do
      sync_cfg!(tmp_dir, "model:\n  default: \"x\"\n")

      for lang <- ~w(ru en) do
        assert File.read!(Path.join([tmp_dir, "locales", lang <> ".yaml"])) ==
                 Druzhok.Runtime.Hermes.Locale.render(lang, nil)
      end
    end
  end

  describe "sync_config/2 — model facts" do
    setup do
      tmp_dir = Path.join(System.tmp_dir!(), "hermes-facts-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(tmp_dir, "workspace"))
      on_exit(fn -> File.rm_rf!(tmp_dir) end)
      %{tmp_dir: tmp_dir}
    end

    defp facts_sync(tmp_dir, yaml, facts) do
      if yaml, do: File.write!(Path.join(tmp_dir, "config.yaml"), yaml)
      instance = %{name: "b", model: "x", tenant_key: "k", model_facts: facts}
      assert :ok = Hermes.sync_config(instance, tmp_dir)
      content = File.read!(Path.join(tmp_dir, "config.yaml"))
      {:ok, cfg} = YamlElixir.read_from_string(content)
      {cfg, content}
    end

    test "a known model that reads images: its window, native photos, marked as seeing", %{
      tmp_dir: tmp_dir
    } do
      {cfg, _} =
        facts_sync(
          tmp_dir,
          "model:\n  default: \"x\"\n",
          {:ok, %{sees_images: true, context: 200_000}}
        )

      assert cfg["model"]["context_length"] == 200_000
      assert cfg["model"]["supports_vision"] == true
      assert cfg["model"]["default"] == "x"
      assert cfg["agent"]["image_input_mode"] == "native"
    end

    test "a known model without a window or vision: no window, auto photos, other agent keys kept",
         %{tmp_dir: tmp_dir} do
      yaml =
        "model:\n  default: \"x\"\n  context_length: 1000\n  supports_vision: true\nagent:\n  image_input_mode: native\n  gateway_timeout: 1800\n"

      {cfg, _} = facts_sync(tmp_dir, yaml, {:ok, %{sees_images: false, context: nil}})
      refute Map.has_key?(cfg["model"], "context_length")
      assert cfg["model"]["supports_vision"] == false
      assert cfg["agent"]["image_input_mode"] == "auto"
      assert cfg["agent"]["gateway_timeout"] == 1800
    end

    test "a model ruoc does not list loses the previous model's numbers", %{tmp_dir: tmp_dir} do
      yaml =
        "model:\n  default: \"x\"\n  context_length: 200000\n  supports_vision: true\nagent:\n  image_input_mode: native\n"

      {cfg, _} = facts_sync(tmp_dir, yaml, :unknown_model)
      refute Map.has_key?(cfg["model"], "context_length")
      refute Map.has_key?(cfg["model"], "supports_vision")
      assert cfg["agent"]["image_input_mode"] == "auto"
    end

    test "an empty catalogue leaves the model facts alone", %{tmp_dir: tmp_dir} do
      yaml =
        "model:\n  default: \"x\"\n  context_length: 200000\nagent:\n  image_input_mode: native\n"

      {cfg, _} = facts_sync(tmp_dir, yaml, :no_catalogue)
      assert cfg["model"]["context_length"] == 200_000
      assert cfg["agent"]["image_input_mode"] == "native"
    end

    test "a changed window between two syncs leaves no old line", %{tmp_dir: tmp_dir} do
      facts_sync(
        tmp_dir,
        "model:\n  default: \"x\"\n",
        {:ok, %{sees_images: true, context: 200_000}}
      )

      {cfg, content} = facts_sync(tmp_dir, nil, {:ok, %{sees_images: true, context: 131_072}})
      assert cfg["model"]["context_length"] == 131_072
      assert length(String.split(content, "context_length")) == 2
    end
  end

  describe "sync_config/2 — toolsets, skills, turn budget, terminal, dead keys" do
    setup do
      tmp_dir =
        Path.join(System.tmp_dir!(), "hermes-tuning-#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(tmp_dir, "workspace"))
      on_exit(fn -> File.rm_rf!(tmp_dir) end)
      %{tmp_dir: tmp_dir}
    end

    defp tune(tmp_dir, yaml) do
      if yaml, do: File.write!(Path.join(tmp_dir, "config.yaml"), yaml)
      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)
      content = File.read!(Path.join(tmp_dir, "config.yaml"))
      {:ok, cfg} = YamlElixir.read_from_string(content)
      {cfg, content}
    end

    test "writes the turn budget and the disabled toolsets, replacing an older block list", %{
      tmp_dir: tmp_dir
    } do
      yaml =
        "model:\n  default: \"x\"\nagent:\n  disabled_toolsets:\n  - kanban\n  - browser\n  - delegation\n  gateway_timeout: 1800\n"

      {cfg, content} = tune(tmp_dir, yaml)
      assert cfg["agent"]["disabled_toolsets"] == ["browser", "computer_use", "connections"]
      assert cfg["agent"]["max_turns"] == 30
      assert cfg["agent"]["budget_warning_ratio"] == 0.75
      assert cfg["agent"]["run_budget_seconds"] == 300
      assert cfg["agent"]["gateway_timeout"] == 1800
      refute content =~ "kanban"
    end

    test "writes the sub-agent limits on a config without the block", %{tmp_dir: tmp_dir} do
      {cfg, content} = tune(tmp_dir, "model:\n  default: \"x\"\n")

      assert cfg["delegation"] == %{
               "max_concurrent_children" => 2,
               "max_iterations" => 30,
               "child_timeout_seconds" => 300,
               "max_spawn_depth" => 1
             }

      assert length(String.split(content, "\ndelegation:")) == 2
    end

    test "the sub-agent limits replace hermes's values and keep its other delegation keys", %{
      tmp_dir: tmp_dir
    } do
      yaml =
        "model:\n  default: \"x\"\ndelegation:\n  model: ''\n  max_iterations: 250\n  max_concurrent_children: 10\n  child_timeout_seconds: 0\n  max_spawn_depth: 3\n  request_overrides: {}\n  inherit_mcp_toolsets: true\n"

      {cfg, content} = tune(tmp_dir, yaml)

      assert cfg["delegation"] == %{
               "model" => "",
               "request_overrides" => %{},
               "inherit_mcp_toolsets" => true,
               "max_concurrent_children" => 2,
               "max_iterations" => 30,
               "child_timeout_seconds" => 300,
               "max_spawn_depth" => 1
             }

      assert length(String.split(content, "max_iterations")) == 2
      {_, second} = tune(tmp_dir, nil)
      assert second == content
    end

    test "keeps one code kernel, closed after 3 min idle, keeping hermes's other code_execution keys",
         %{tmp_dir: tmp_dir} do
      yaml =
        "model:\n  default: \"x\"\ncode_execution:\n  mode: project\n  max_session_kernels: 4\n  kernel_idle_timeout: 1800\n"

      {cfg, content} = tune(tmp_dir, yaml)

      assert cfg["code_execution"] == %{
               "mode" => "project",
               "max_session_kernels" => 1,
               "kernel_idle_timeout" => 180
             }

      assert length(String.split(content, "kernel_idle_timeout")) == 2
      {_, second} = tune(tmp_dir, nil)
      assert second == content

      {:ok, stripped} = content |> Hermes.strip_tuning_keys() |> YamlElixir.read_from_string()
      assert stripped["code_execution"] == %{"mode" => "project"}
    end

    test "writes the code kernel limits on a config without the block", %{tmp_dir: tmp_dir} do
      {cfg, _} = tune(tmp_dir, "model:\n  default: \"x\"\n")
      assert cfg["code_execution"] == %{"max_session_kernels" => 1, "kernel_idle_timeout" => 180}
    end

    test "strip_tuning_keys/1 removes the sub-agent limits and keeps hermes's delegation keys", %{
      tmp_dir: tmp_dir
    } do
      {_, content} =
        tune(tmp_dir, "model:\n  default: \"x\"\ndelegation:\n  model: ''\n  provider: ''\n")

      {:ok, cfg} = content |> Hermes.strip_tuning_keys() |> YamlElixir.read_from_string()
      assert cfg["delegation"] == %{"model" => "", "provider" => ""}
    end

    test "turns off the whole skills list, replacing an old one, keeping other skills keys", %{
      tmp_dir: tmp_dir
    } do
      {cfg, _} =
        tune(
          tmp_dir,
          "model:\n  default: \"x\"\nskills:\n  disabled: [codex]\n  external_dirs: [/x]\n"
        )

      assert "claude-code" in cfg["skills"]["disabled"]
      assert "github-auth" in cfg["skills"]["disabled"]
      assert "google-workspace" in cfg["skills"]["disabled"]
      refute "codebase-inspection" in cfg["skills"]["disabled"]
      assert Enum.all?(~w(docx xlsx powerpoint), &(&1 in cfg["skills"]["disabled"]))
      refute "microsoft-office" in cfg["skills"]["disabled"]
      refute "pdf" in cfg["skills"]["disabled"]
      assert cfg["skills"]["external_dirs"] == ["/x"]
    end

    test "an empty flow-mapping section becomes a block; a filled one is left alone", %{
      tmp_dir: tmp_dir
    } do
      {cfg, content} = tune(tmp_dir, "model:\n  default: \"x\"\nterminal: {}\n")
      assert cfg["terminal"] == %{"cwd" => Path.join(tmp_dir, "workspace")}
      assert length(String.split(content, "\nterminal:")) == 2

      {cfg, content} = tune(tmp_dir, "model:\n  default: \"x\"\nterminal: {backend: local}\n")
      assert cfg["terminal"] == %{"backend" => "local"}
      assert length(String.split(content, "\nterminal:")) == 2
    end

    test "sets terminal.cwd to the workspace and drops the dead messaging block", %{
      tmp_dir: tmp_dir
    } do
      yaml =
        "model:\n  default: \"x\"\nmessaging:\n  enabled_platforms:\n    telegram: [hermes-telegram]\nstreaming:\n  enabled: true\n"

      {cfg, _} = tune(tmp_dir, yaml)
      assert cfg["terminal"]["cwd"] == Path.join(tmp_dir, "workspace")
      refute Map.has_key?(cfg, "messaging")
      assert cfg["streaming"]["enabled"] == true
    end

    test "a header with a trailing comment is found, not duplicated", %{tmp_dir: tmp_dir} do
      {cfg, content} =
        tune(
          tmp_dir,
          "model: # the model\n  default: \"x\"\nterminal:   # shell\n  backend: local\n"
        )

      assert length(String.split(content, "\nterminal:")) == 2
      assert cfg["terminal"] == %{"backend" => "local", "cwd" => Path.join(tmp_dir, "workspace")}
      assert content =~ "model: # the model"
    end

    test "a comment between list items does not split an owned key", %{tmp_dir: tmp_dir} do
      yaml =
        "model:\n  default: \"x\"\nagent:\n  disabled_toolsets:\n  - browser\n  # why\n  - kanban\n  gateway_timeout: 1800\n"

      {cfg, content} = tune(tmp_dir, yaml)
      assert cfg["agent"]["disabled_toolsets"] == ["browser", "computer_use", "connections"]
      assert cfg["agent"]["gateway_timeout"] == 1800
      refute content =~ "kanban"
    end

    test "a second sync changes nothing", %{tmp_dir: tmp_dir} do
      {_, first} =
        tune(
          tmp_dir,
          "model:\n  default: \"x\"\nauxiliary:\n  title_generation:\n    enabled: false\n"
        )

      {_, second} = tune(tmp_dir, nil)
      assert first == second
    end

    test "strip_tuning_keys/1 removes what this change writes and keeps the photo keys", %{
      tmp_dir: tmp_dir
    } do
      File.write!(
        Path.join(tmp_dir, "config.yaml"),
        "model:\n  default: \"x\"\nagent:\n  gateway_timeout: 1800\n"
      )

      facts = {:ok, %{sees_images: true, context: 200_000}}

      :ok =
        Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k", model_facts: facts}, tmp_dir)

      {:ok, cfg} =
        tmp_dir
        |> Path.join("config.yaml")
        |> File.read!()
        |> Hermes.strip_tuning_keys()
        |> YamlElixir.read_from_string()

      refute Map.has_key?(cfg["model"], "context_length")
      assert cfg["model"]["supports_vision"] == true

      assert Map.delete(cfg["agent"], "system_prompt") == %{
               "image_input_mode" => "native",
               "gateway_timeout" => 1800
             }

      refute Map.has_key?(cfg, "skills")
      refute Map.has_key?(cfg, "terminal")
      refute Map.has_key?(cfg, "delegation")
    end
  end

  describe "sync_config/2 — auxiliary merge" do
    setup do
      tmp_dir = Path.join(System.tmp_dir!(), "hermes-aux-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(tmp_dir, "workspace"))
      on_exit(fn -> File.rm_rf!(tmp_dir) end)
      %{tmp_dir: tmp_dir}
    end

    test "rewrites only vision and compression; other aux tasks and keys stay", %{
      tmp_dir: tmp_dir
    } do
      File.write!(Path.join(tmp_dir, "config.yaml"), """
      model:
        default: "x"
      auxiliary:
        title_generation:
          model: "cheap-title"
          enabled: false
        vision:
          provider: auto
          model: "old"
          timeout: 30
        background_review:
          enabled: true
          extra_tools: [a]
        compression:
          reasoning_effort: "high"
          timeout: 90
      """)

      assert :ok =
               Hermes.sync_config(
                 %{name: "b", model: "x", tenant_key: "k", image_model: "seer"},
                 tmp_dir
               )

      {:ok, cfg} = YamlElixir.read_from_string(File.read!(Path.join(tmp_dir, "config.yaml")))
      aux = cfg["auxiliary"]
      assert aux["title_generation"] == %{"model" => "cheap-title", "enabled" => false}
      assert aux["background_review"] == %{"enabled" => true, "extra_tools" => ["a"]}

      assert aux["vision"] == %{
               "provider" => "custom",
               "base_url" => Hermes.proxy_url(),
               "api_key" => "k",
               "model" => "seer",
               "timeout" => 30
             }

      assert aux["compression"] == %{"reasoning_effort" => "low", "timeout" => 90}
    end
  end

  describe "sync_config/2 — symlinks" do
    setup do
      tmp_dir = Path.join(System.tmp_dir!(), "hermes-links-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(tmp_dir, "workspace"))
      outside = Path.join(System.tmp_dir!(), "outside-#{System.unique_integer([:positive])}.yaml")

      on_exit(fn ->
        File.rm_rf!(tmp_dir)
        File.rm(outside)
      end)

      %{tmp_dir: tmp_dir, outside: outside}
    end

    test "a symlinked config.yaml is neither read nor written", %{
      tmp_dir: tmp_dir,
      outside: outside
    } do
      File.write!(outside, "model:\n  default: \"secret\"\n")
      File.ln_s!(outside, Path.join(tmp_dir, "config.yaml"))
      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)
      assert File.read!(outside) == "model:\n  default: \"secret\"\n"
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(Path.join(tmp_dir, "config.yaml"))
    end
  end

  describe "sync_config/2 — stt silence trim" do
    setup do
      tmp_dir = Path.join(System.tmp_dir!(), "hermes-stt-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(tmp_dir, "workspace"))
      on_exit(fn -> File.rm_rf!(tmp_dir) end)
      %{tmp_dir: tmp_dir}
    end

    test "turns cloud_trim_silence off inside an existing stt block and keeps the provider", %{
      tmp_dir: tmp_dir
    } do
      File.write!(Path.join(tmp_dir, "config.yaml"), """
      stt:
        enabled: true
        provider: openai
        openai:
          model: whisper-1
      tts:
        enabled: true
      """)

      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)

      assert {:ok, cfg} =
               YamlElixir.read_from_string(File.read!(Path.join(tmp_dir, "config.yaml")))

      assert cfg["stt"] == %{
               "enabled" => true,
               "provider" => "openai",
               "openai" => %{"model" => "whisper-1"},
               "cloud_trim_silence" => false
             }

      assert cfg["tts"] == %{"enabled" => true}
    end

    test "adds the stt block when absent and the seed template carries the key", %{
      tmp_dir: tmp_dir
    } do
      File.write!(Path.join(tmp_dir, "config.yaml"), "model:\n  default: \"x\"\n")
      assert :ok = Hermes.sync_config(%{name: "b", model: "x", tenant_key: "k"}, tmp_dir)

      assert {:ok, cfg} =
               YamlElixir.read_from_string(File.read!(Path.join(tmp_dir, "config.yaml")))

      assert cfg["stt"]["cloud_trim_silence"] == false
      assert {:ok, seed} = YamlElixir.read_from_string(Hermes.build_config_yaml(@instance))
      assert seed["stt"]["cloud_trim_silence"] == false
    end
  end

  describe "build_config_yaml/1" do
    test "group_shared_memory on is forced off: per-user sessions and no observer" do
      inst = Map.put(@instance, :group_shared_memory, true)
      yaml = Hermes.build_config_yaml(inst)
      assert yaml =~ ~r/^group_sessions_per_user: true$/m
      assert yaml =~ "observe_unmentioned_group_messages: false"
      assert Hermes.env_vars(inst)["TELEGRAM_OBSERVE_UNMENTIONED_GROUP_MESSAGES"] == "false"
    end

    test "emits group_sessions_per_user: true when group_shared_memory is off" do
      inst = Map.put(@instance, :group_shared_memory, false)
      yaml = Hermes.build_config_yaml(inst)
      assert yaml =~ ~r/^group_sessions_per_user: true$/m
    end

    test "defaults to true when key missing on the instance map" do
      inst = Map.delete(@instance, :group_shared_memory)
      yaml = Hermes.build_config_yaml(inst)
      assert yaml =~ ~r/^group_sessions_per_user: true$/m
    end

    test "seeds no quick_commands: hermes's built-in /start wins over an alias" do
      refute Hermes.build_config_yaml(@instance) =~ "quick_commands"
    end
  end

  describe "env_vars/1 — HERMES_SITES_ENABLED" do
    test "is 1 only when hosting is enabled, and hermes's old base URL is gone" do
      on = Hermes.env_vars(Map.put(@instance, :website_hosting_enabled, true))
      assert on["HERMES_SITES_ENABLED"] == "1"
      assert Hermes.env_vars(Map.put(@instance, :website_hosting_enabled, false))["HERMES_SITES_ENABLED"] == ""
      assert Hermes.env_vars(Map.delete(@instance, :website_hosting_enabled))["HERMES_SITES_ENABLED"] == ""
      refute Map.has_key?(on, "BOT_SITE_BASE_URL")
    end

    test "no env name a bot can read names druzhok" do
      for inst <- [@instance, Map.put(@instance, :website_hosting_enabled, true)] do
        env = Hermes.env_vars(inst)
        assert Map.has_key?(env, "HERMES_GROUP_CHATS")
        assert Enum.reject(Map.keys(env), &(&1 =~ ~r/druzhok/i)) == Map.keys(env)
      end
    end

    test "no root image under Host.Process" do
      refute Map.has_key?(Hermes.env_vars(Map.put(@instance, :root_image, "20261201")), "BOT_ROOT")
    end
  end

  describe "config.yaml without druzhok comments" do
    test "a new bot's seed names no druzhok" do
      refute Hermes.build_config_yaml(@instance) =~ ~r/druzhok/i
    end

    test "drop_seed_comments takes out the old seed's comments and nothing else" do
      old = """
      # Generated by druzhok on first boot. Feel free to edit — druzhok will
      # NOT overwrite this file on restart (it only seeds it once).
      # sync_config/2 patches model + auxiliary on every start.
      model:
        default: "m"
        # Hermes 0.14 gates env-var fallbacks on authoritative hosts; localhost
        api_key: "${OPENROUTER_API_KEY}"

      # Web search via druzhok /v2/search (perplexity/sonar). Hermes 0.17 gates
      # web search behind this bundled plugin; FIRECRAWL_API_URL/KEY are set in
      # env_vars/1. sync_plugins_enabled/1 keeps existing bots in sync.
      plugins:
        enabled:
        - web/firecrawl
        # an older note about Druzhok
      name: "druzhok fan"
      """

      new = Hermes.drop_seed_comments(old)
      refute new =~ "# Generated"
      refute new =~ "Web search via"
      refute new =~ "older note"
      assert new =~ "# Hermes 0.14 gates"
      # A value is not a comment: it stays.
      assert new =~ ~s(name: "druzhok fan")
      assert Hermes.drop_seed_comments(new) == new
      assert Hermes.drop_seed_comments(Hermes.build_config_yaml(@instance)) == Hermes.build_config_yaml(@instance)
    end

    @tag :tmp_dir
    test "sync_config/2 removes them from an existing config", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "config.yaml")
      seed = Hermes.build_config_yaml(@instance)
      File.write!(path, "# Generated by druzhok on first boot. Feel free to edit — druzhok will\n" <>
        "# NOT overwrite this file on restart (it only seeds it once).\n" <>
        "# sync_config/2 patches model + auxiliary on every start.\n" <> seed)

      assert :ok = Hermes.sync_config(@instance, tmp_dir)
      refute File.read!(path) =~ ~r/#.*druzhok/i
    end
  end
end
