defmodule Druzhok.Runtime.Hermes do
  @moduledoc """
  Env, config.yaml and workspace files for the Hermes agent (hermes-agent/ clone).

  One systemd unit (or dev process) per bot. `HERMES_HOME` is the tenant's
  data root on disk (`/data/tenants/<name>` in prod). All LLM traffic goes through druzhok's Elixir proxy via
  `OPENAI_BASE_URL` + `OPENAI_API_KEY`; hermes flips its inference provider
  to `"custom"` automatically when `OPENAI_BASE_URL` is set
  (see hermes_cli/main.py:915).

  The allowlist is env-var driven: druzhok writes `TELEGRAM_ALLOWED_USERS`
  at each start from `instance.owner_telegram_id +
  instance.allowed_telegram_ids`. Hermes's own pairing store under
  `<data_root>/platforms/pairing/telegram-approved.json` is left for the bot
  to manage — `ops/druzhok users` reads it, druzhok never writes it.

  What the bot is told about itself — SOUL.md, druzhok's product rules in
  `agent.system_prompt`, the Telegram formatting hint, and the retirement of
  the OpenClaw-era `workspace/AGENTS.md` — is `Runtime.Hermes.Voice`
  (spec 2026-10-25-bot-voice-design.md).
  """

  require Logger
  alias Druzhok.{BotNet, Instance, TenantFiles}
  alias Druzhok.Runtime.Hermes.{Locale, Voice}

  # ruoc catalogue entry Mnemosyne embeds through, and its vector width.
  @embedding_model "ruoc-embed-gemini"
  @embedding_dim "3072"

  # Telegram API IPs the bot connects to. Without them hermes spends ~5 s on
  # every start trying DNS-over-HTTPS, which bots can't reach (no internet),
  # and then falls back to these same seeds (hermes SEED_FALLBACK_IPS,
  # plugins/platforms/telegram/telegram_network.py). Must stay inside the
  # Telegram CIDRs in ops/nftables-druzhok.nft.
  @telegram_fallback_ips "149.154.166.110,149.154.167.220"

  # Seconds a stopping bot lets a running chat turn finish before
  # interrupting it (hermes `agent.restart_drain_timeout`, default 0: a
  # deploy or BotManager.restart cut every running reply short and the user
  # got "send it again"). Hermes needs TimeoutStopSec >= max(60, max(drain,
  # cron_drain 30 + 10) + 30) = 70 s; hermes@.service has the 90 s default.
  @restart_drain_timeout "30"

  def data_root(instance) do
    case Map.get(instance, :workspace) do
      ws when is_binary(ws) and ws != "" -> Path.dirname(ws)
      _ -> ""
    end
  end

  @doc "Hermes CLI binary (`HERMES_BIN`); bare `hermes` resolves via PATH."
  def bin, do: Application.get_env(:druzhok, :hermes_bin, "hermes")

  @memory_char_limit 2200
  @user_char_limit 1375

  @doc "The memory limits written into config.yaml, which a panel save must also keep to."
  def memory_limits, do: %{memory: @memory_char_limit, user: @user_char_limit}

  def env_vars(instance) do
    # base_env/1 already provides OPENAI_BASE_URL, OPENAI_API_KEY, TZ —
    # only add hermes-specific keys here.
    #
    # STT_OPENAI_BASE_URL routes voice transcription through the druzhok
    # proxy's /v1/audio/transcriptions endpoint instead of api.openai.com.
    # The provider choice (openai vs local/faster-whisper) lives in
    # config.yaml's `stt:` section — see build_config_yaml/1.
    #
    # The model and provider come from config.yaml's `model:` block only
    # (HERMES_MODEL / HERMES_INFERENCE_PROVIDER, and HERMES_QUIET, which the
    # gateway forces itself, are no longer set).
    tenant_key = Map.get(instance, :tenant_key, "") || ""
    proxy_url = proxy_url()

    %{
      "HERMES_HOME" => data_root(instance),
      # The bot's working directory; `terminal.cwd` in config.yaml is the
      # canonical setting since hermes 0.22 (sync_terminal_block/2). Kept with
      # the same value for one release, for rollback.
      "MESSAGING_CWD" => Path.join(data_root(instance), "workspace"),
      "TELEGRAM_BOT_TOKEN" => Map.get(instance, :telegram_token, "") || "",
      "TELEGRAM_FALLBACK_IPS" => @telegram_fallback_ips,
      "HERMES_RESTART_DRAIN_TIMEOUT" => @restart_drain_timeout,
      "TELEGRAM_ALLOWED_USERS" => build_allowlist(instance),
      "TELEGRAM_ALLOW_ALL_USERS" =>
        to_string(Map.get(instance, :allow_all_telegram_users, false)),
      # Group chat trigger gating. `require_mention` forces groups to need
      # an @mention / regex trigger / reply-to-bot. `mention_patterns` is
      # a JSON list of regexes hermes compiles with re.IGNORECASE.
      # `free_response_chats` are chat IDs where the bot always responds
      # even with require_mention on.
      # Auto-set home channel to the owner's DM so hermes doesn't nag
      # on first message. In Telegram, DM chat_id == user_id.
      "TELEGRAM_HOME_CHANNEL" => to_string(Map.get(instance, :owner_telegram_id, "") || ""),
      # Hermes native i18n (since 2026-05, commit c39168453). Catalogs
      # at locales/<lang>.yaml. Russian is supported.
      "HERMES_LANGUAGE" => Map.get(instance, :language, "ru") || "ru",
      # Off unless group reading is on (group_reading_env/1), whatever
      # `group_shared_memory` says. The env var outranks
      # platforms.telegram.observe_unmentioned_group_messages in config.yaml.
      "TELEGRAM_OBSERVE_UNMENTIONED_GROUP_MESSAGES" => "false",
      # The groups this bot may answer in; hermes refuses any other, owner included.
      "HERMES_GROUP_CHATS" => Druzhok.GroupChats.env_value(instance),
      "TELEGRAM_REQUIRE_MENTION" => to_string(Map.get(instance, :mention_only, false)),
      "TELEGRAM_MENTION_PATTERNS" => build_mention_patterns(instance),
      "TELEGRAM_FREE_RESPONSE_CHATS" => build_free_response_chats(instance),
      # Turns on hermes's `sites` tools (their check_fn is true only for "1"); the
      # publishing steps are in Voice.product_rules/1.
      "HERMES_SITES_ENABLED" => sites_enabled(instance),
      "OPENROUTER_API_KEY" => tenant_key,
      # Anything hermes sends to "openrouter" goes to the proxy too. Bots have
      # no internet, and the video tool's catalog fetch to openrouter.ai hung
      # 2 × 10 s on every start (nftables drops), holding the first reply
      # behind hermes's turn warm-up; the proxy answers it 404 at once.
      "OPENROUTER_BASE_URL" => proxy_url,
      "STT_OPENAI_BASE_URL" => proxy_url,
      # Web search: firecrawl backend → druzhok /v2/search → perplexity/sonar
      "FIRECRAWL_API_URL" => proxy_url |> String.replace_suffix("/v1", ""),
      "FIRECRAWL_API_KEY" => tenant_key,
      # How late a one-shot reminder may still run (hermes patch; absent, 120 s).
      # In queue mode a bot can wait in the line far longer than that, and its
      # reminder must run late rather than be retired. Older hermes ignores it.
      "HERMES_CRON_ONESHOT_LATE_S" => "86400",
      # Bots use no NeMo Relay plugin, exporter or shared metrics: the fork
      # (druzhok-hermes #28) then never loads the native binding, ~10 MB a
      # bot after its first turn. Older hermes ignores it.
      "HERMES_RELAY_DISABLED" => "1"
    }
    |> Map.merge(mnemosyne_env(instance))
    |> Map.merge(webhook_env(instance))
    |> Map.merge(Druzhok.AppPort.env(instance, proxy_url))
    |> Map.merge(net_env(instance))
    |> Map.merge(Druzhok.BotRoot.env(instance))
    |> Map.merge(Druzhok.BotSandbox.env(instance))
    |> Map.merge(Druzhok.CpuBoost.env(instance))
    |> Map.merge(group_reading_env(instance))
  end

  # Group reading (`Druzhok.GroupReading`): the bot keeps every message of its
  # approved groups as context (hermes's observe mode, one shared session per
  # group), answers only when addressed (no «на всё», no free-response chats in
  # groups), and `HERMES_GROUP_LIMITS=off` gives a group turn everything a private
  # one has. Off: nothing here, the values above stand. TELEGRAM_ALLOWED_CHATS
  # stays unset: the approved-groups gate is the fork's HERMES_GROUP_CHATS.
  defp group_reading_env(instance) do
    if Druzhok.GroupReading.on?(instance) do
      %{
        "HERMES_GROUP_LIMITS" => "off",
        "TELEGRAM_OBSERVE_UNMENTIONED_GROUP_MESSAGES" => "true",
        # Observe finds no chat when empty, as hermes refuses every group then.
        "TELEGRAM_GROUP_ALLOWED_CHATS" => Druzhok.GroupChats.env_value(instance),
        "TELEGRAM_REQUIRE_MENTION" => "true",
        # A free-response chat would skip observe and answer every message.
        "TELEGRAM_FREE_RESPONSE_CHATS" => ""
      }
    else
      %{}
    end
  end

  defp sites_enabled(instance),
    do: if(Map.get(instance, :website_hosting_enabled) == true, do: "1", else: "")

  # A private network for each bot (Druzhok.BotNet): druzhok-ctl builds the
  # bot's netns from BOT_NET_ADDR and joins it; absent, the host netns.
  defp net_env(instance) do
    if BotNet.isolate?(instance), do: %{"BOT_NET_ADDR" => BotNet.addr(instance)}, else: %{}
  end

  # Telegram webhook relay (docs/superpowers/specs/2026-10-20-telegram-webhook-relay-design.md).
  # Hermes reads PORT and HOST only in webhook mode; every bot carries them so
  # druzhok-ctl has the nftables `uid . port` element in place before a bot is
  # switched. URL and SECRET are what switch hermes into webhook mode. A bot
  # in its own netns listens on its own address, where the relay posts to it.
  defp webhook_env(instance) do
    alias Druzhok.Telegram.Webhook

    host = if BotNet.isolate?(instance), do: BotNet.addr(instance), else: "127.0.0.1"

    port_env =
      case Webhook.port(instance) do
        nil -> %{}
        port -> %{"TELEGRAM_WEBHOOK_PORT" => to_string(port), "TELEGRAM_WEBHOOK_HOST" => host}
      end

    if Webhook.webhook?(instance) and port_env != %{} do
      Map.merge(port_env, %{
        "TELEGRAM_WEBHOOK_URL" => Webhook.public_url(instance),
        "TELEGRAM_WEBHOOK_SECRET" => Map.get(instance, :telegram_webhook_secret) || ""
      })
    else
      port_env
    end
  end

  # Mnemosyne memory provider (docs/superpowers/specs/2026-09-06-mnemosyne-memory-design.md):
  # embeddings go to the proxy's /v1/embeddings with the tenant key, with the
  # e5-era query/passage prefixes (trailing space included; kept for gemini on
  # eval evidence, R@5 1.00 vs 0.99 without), and LLM consolidation stays
  # off. `MNEMOSYNE_DATA_DIR` keeps the SQLite bank inside the tenant dir; it
  # must be `<HERMES_HOME>/mnemosyne/data`, because the hermes plugin ignores
  # the variable and opens exactly that path, while the `mnemosyne` CLI (reindex,
  # doctor) opens `$MNEMOSYNE_DATA_DIR/mnemosyne.db` — any other value makes the
  # CLI operate on a different database than the bot.
  # Model and dimension name a ruoc catalogue entry; changing them means every
  # bot runs `mnemosyne reindex` after its next restart (until then Mnemosyne
  # falls back to keyword recall, nothing is lost). `ruoc-embed-gemini` is
  # google/gemini-embedding-001 via OpenRouter (R@5 1.00 on ops/embed-eval with
  # the prefixes, 0.99 without; since 2026-10-22, replacing e5-large, whose one
  # provider hung for tens of seconds).
  # `MNEMOSYNE_LEXICAL_GATE_MIN` 0 lets the recall tool return rows found by
  # meaning alone. Its default demands shared words, and Russian changes word
  # endings: on made-up facts the tool found 0 of 12 paraphrases and 6 of 12
  # other word forms, against 7-9 and 11 with 0. The provider's `prefetch` keeps
  # its own shared-words check, so automatic context stayed the same in that
  # test, importance 0.7 rows and short messages included.
  # `MNEMOSYNE_EMBEDDING_MAX_CHARS` 8000 matches the gateway, which refuses any
  # text over 8000 characters at /v1/embeddings; without it a long episode
  # summary (seen up to 14k) was stored with no vector and never found by
  # meaning. Only the text sent to embed is cut (prefix included), never the
  # stored memory.
  defp mnemosyne_env(instance) do
    if memory_provider(instance) == "mnemosyne" do
      %{
        "MNEMOSYNE_DATA_DIR" => Path.join([data_root(instance), "mnemosyne", "data"]),
        "MNEMOSYNE_EMBEDDING_API_URL" => proxy_url(),
        "MNEMOSYNE_EMBEDDING_API_KEY" => Map.get(instance, :tenant_key, "") || "",
        "MNEMOSYNE_EMBEDDING_MODEL" => @embedding_model,
        "MNEMOSYNE_EMBEDDING_DIM" => @embedding_dim,
        "MNEMOSYNE_EMBEDDING_QUERY_PREFIX" => "query: ",
        "MNEMOSYNE_EMBEDDING_DOC_PREFIX" => "passage: ",
        "MNEMOSYNE_EMBEDDING_MAX_CHARS" => "8000",
        "MNEMOSYNE_LEXICAL_GATE_MIN" => "0",
        "MNEMOSYNE_LLM_ENABLED" => "false",
        "MNEMOSYNE_HOST_LLM_ENABLED" => "false"
      }
    else
      %{}
    end
  end

  defp memory_provider(instance) do
    case Map.get(instance, :memory_provider) do
      "mnemosyne" -> "mnemosyne"
      _ -> "builtin"
    end
  end

  def workspace_files(instance) do
    # :create_only — write on fresh data root only. Hermes persists runtime
    # state (telegram thread IDs, etc.) back into config.yaml at runtime, so
    # we must never overwrite it on restart. sync_config/2 (below) handles
    # targeted updates on every start.
    [{"config.yaml", build_config_yaml(instance), :create_only}]
  end

  # config.yaml is read whole; anything larger is left alone.
  @config_limit 1_048_576

  def sync_config(instance, data_root) do
    instance =
      instance
      |> Voice.record(Voice.sync_soul(instance, data_root))
      |> Voice.record(Voice.migrate_agents_md(instance, data_root))

    Locale.sync(instance, data_root)

    # Patch druzhok-owned fields in config.yaml on every start so the
    # instance row stays the source of truth without clobbering hermes's
    # runtime writes (thread IDs etc). Read and written through TenantFiles:
    # the bot owns the file and could make it a symlink.
    model = Map.get(instance, :model) || Druzhok.Ruoc.default_model()
    vision_model = vision_model_for(instance, model)
    tenant_key = Map.get(instance, :tenant_key, "") || ""

    case TenantFiles.read_text(data_root, ["config.yaml"], @config_limit) do
      {:ok, %{text: content, truncated: false}} ->
        updated =
          content
          |> sync_model_default(model)
          |> sync_proxy_urls()
          |> sync_model_api_key()
          |> sync_auxiliary_block(vision_model, tenant_key)
          |> sync_group_sessions_per_user()
          |> sync_memory_block(instance)
          |> sync_image_gen_block(instance)
          |> drop_start_alias()
          |> sync_streaming_block()
          |> sync_plugins_block()
          |> sync_dashboard_block()
          |> sync_gateway_block()
          |> sync_telegram_extra(instance)
          |> drop_cleohub_mcp()
          |> sync_cron_block()
          |> sync_display_block()
          |> sync_voice_keys(instance)
          |> sync_end_user_keys()
          |> sync_stt_block()
          |> sync_model_facts(instance)
          |> sync_agent_block(instance)
          |> sync_delegation_block()
          |> sync_code_execution_block()
          |> sync_skills_block()
          |> sync_terminal_block(data_root)
          |> drop_messaging_block()
          |> drop_seed_comments()

        if updated != content, do: write_tenant_file(data_root, ["config.yaml"], updated)
        :ok

      _ ->
        :ok
    end
  end

  # The comment lines earlier seeds wrote, which named druzhok (a bot must not
  # read the word in its config, gVisor phase 2): the seed's header and the web
  # search note, whole, then any other whole-line comment that names it. Only
  # comments go, so nothing hermes reads changes.
  @seed_comment_blocks [
    """
    # Generated by druzhok on first boot. Feel free to edit — druzhok will
    # NOT overwrite this file on restart (it only seeds it once).
    # sync_config/2 patches model + auxiliary on every start.
    """,
    """
    # Web search via druzhok /v2/search (perplexity/sonar). Hermes 0.17 gates
    # web search behind this bundled plugin; FIRECRAWL_API_URL/KEY are set in
    # env_vars/1. sync_plugins_enabled/1 keeps existing bots in sync.
    """
  ]

  @doc false
  def drop_seed_comments(content) do
    content = Enum.reduce(@seed_comment_blocks, content, &String.replace(&2, &1, ""))

    if content =~ ~r/druzhok/i do
      content
      |> String.split("\n")
      |> Enum.reject(&(&1 =~ ~r/\A\s*#.*druzhok/i))
      |> Enum.join("\n")
    else
      content
    end
  end

  defp write_tenant_file(data_root, segments, content) do
    case TenantFiles.write(data_root, segments, content) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Not writing #{Path.join(segments)} in #{data_root}: #{inspect(reason)}")
    end
  end

  # systemd Type=notify + WatchdogSec in ops/hermes@.service only work when
  # hermes opts in here; 0 (the default) means it never sends READY=1 and the
  # unit times out on start. 60s heartbeats vs WatchdogSec=120.
  @systemd_watchdog_seconds 60

  # Host policy too: `boot_settle_seconds: 0` drops hermes's fixed 1 s pause
  # after the adapters connect (it helps Discord threads; bots run Telegram
  # only), so a wake is ready, and answers, a second sooner. A hermes without
  # the key (fork before wake-speed) ignores it and pauses as before.
  @boot_settle_seconds "0"

  defp sync_gateway_block(content) do
    put_block(content, "gateway", [
      {"systemd_watchdog_seconds", to_string(@systemd_watchdog_seconds)},
      {"boot_settle_seconds", @boot_settle_seconds}
    ])
  end

  # Hermes wraps cron deliveries in an English "Cronjob Response: <name>
  # (job_id: …) … To stop or manage this job…" envelope; the bot's own text
  # is all a tenant should see (hermes `cron.wrap_response`).
  defp sync_cron_block(content) do
    sync_yaml_block(content, "cron",
      upsert: &upsert_indented_line(&1, "wrap_response", "false"),
      default: "cron:\n  wrap_response: false"
    )
  end

  # No "💾 Self-improvement review: …" line in chat after the background
  # memory review (hermes `display.memory_notifications`); the review itself
  # still runs and writes.
  defp sync_display_block(content) do
    sync_yaml_block(content, "display",
      upsert: &upsert_indented_line(&1, "memory_notifications", "off"),
      default: "display:\n  memory_notifications: off"
    )
  end

  # Druzhok's product rules and the Russian Telegram hint (Runtime.Hermes.Voice).
  # Each is one double-quoted line (a JSON string is valid YAML): a block
  # scalar's blank lines would end the block bodies sync_yaml_block/3 matches.
  # put_block drops a key with its whole body, so a block form hermes re-dumped
  # is replaced too. `display.personality` would replace the rules
  # (hermes_cli/personality.py), so druzhok removes it.
  defp sync_voice_keys(content, instance) do
    content
    |> put_block("agent", [{"system_prompt", Jason.encode!(Voice.product_rules(instance))}])
    |> put_block("platform_hints", [
      {"telegram", {:merge, [{"replace", Jason.encode!(Voice.telegram_hint())}]}}
    ])
    |> put_block("display", [{"personality", :delete}])
  end

  # Hosted for end users (spec 2026-10-26-tenant-chat-surface-design.md):
  # - `display.end_user_mode` (fork flag): no session info or CLI tips after
  #   /new, a greeting on /start, /status behind the slash gate while busy, no
  #   shell commands in background-task notices;
  # - no "are you sure?" before /new: its prompt offers «always approve» and a
  #   /approve fallback that tenants may not run;
  # - no approval prompts for commands, code or file writes (`approvals.mode:
  #   off`): end users can't judge them and tap «allow always» anyway. The bot's
  #   unit (own user, own folder, no host access, egress to Telegram and druzhok
  #   only) is what protects other tenants, and hermes's hardline floor (root
  #   wipe, block-device writes, shutdown) still blocks under `off`;
  # - hermes's English busy-input hint (`/busy queue|steer`) is never shown.
  defp sync_end_user_keys(content) do
    content
    |> put_block("display", [{"end_user_mode", "true"}])
    |> put_block("approvals", [{"mode", ~s("off")}, {"destructive_slash_confirm", "false"}])
    |> put_block("onboarding", [{"seen", {:merge, [{"busy_input_prompt", "true"}]}}])
  end

  @doc false
  # The keys sync_voice_keys/2 writes, removed by Rollback.voice/0.
  def strip_voice_keys(content) do
    content
    |> put_block("agent", [{"system_prompt", :delete}])
    |> put_block("platform_hints", [{"telegram", {:merge, [{"replace", :delete}]}}])
  end

  # What the bot's model can do, from ruoc's catalogue (`model_facts`, set by
  # BotManager.prepare_start/1 from Ruoc.model_facts/1):
  #
  # - `model.context_length`: hermes cannot probe the proxy for a window and
  #   falls back to its own table, 1M for "deepseek-flash", so it compressed
  #   only at 0.5 × 1M. ruoc's real limit (200K) makes it compress at 75 %.
  # - how a photo reaches the model (`agent.image_input_mode`). In `auto` the
  #   explicit `auxiliary.vision` block makes hermes describe every photo in a
  #   separate call and hand the bot 2-4 English sentences instead
  #   (agent/image_routing.py), even when the bot's model reads images;
  #   `native` sends the photo itself. Hermes also checks right before each
  #   call whether the model sees (agent/vision_message_prep.py); models.dev
  #   does not know ruoc's ids, so without `model.supports_vision` it turns
  #   every photo in the history back into a long description.
  #
  # A model ruoc does not list loses all three numbers (hermes falls back to
  # its own detection, `auto` describes photos); while the catalogue is empty
  # (`:no_catalogue`) the file is left as it is.
  defp sync_model_facts(content, instance) do
    case Map.get(instance, :model_facts) do
      {:ok, %{sees_images: sees?, context: context}} ->
        content
        |> put_block("model", [
          {"context_length", if(context, do: to_string(context), else: :delete)},
          {"supports_vision", to_string(sees?)}
        ])
        |> put_block("agent", [{"image_input_mode", if(sees?, do: "native", else: "auto")}])

      :unknown_model ->
        content
        |> put_block("model", [{"context_length", :delete}, {"supports_vision", :delete}])
        |> put_block("agent", [{"image_input_mode", "auto"}])

      _ ->
        content
    end
  end

  # Toolsets a bot can never use: no internet and no browser binary
  # (browser), no display (computer_use), no route to Nous's connector
  # gateway (connections: hermes's `manage_connections` only; MCP servers are
  # their own `mcp-<name>` toolsets and stay on, see drop_cleohub_mcp/1). Hermes's global suppression list,
  # applied last (hermes_cli/tools_config.py:626): a block list, so toolsets
  # a later hermes adds are not lost silently. Delegation stays (operator).
  @disabled_toolsets ~w(browser computer_use connections)

  # One reply may take at most 30 tool iterations (hermes default: unlimited)
  # and 300 s; at 75 % the model is told once to wrap up, so it answers
  # instead of being cut off mid-task.
  @turn_budget [
    {"max_turns", "30"},
    {"budget_warning_ratio", "0.75"},
    {"run_budget_seconds", "300"}
  ]

  defp sync_agent_block(content, instance) do
    put_block(
      content,
      "agent",
      @turn_budget ++
        [
          {"disabled_toolsets", {:list, @disabled_toolsets}},
          {"agent_cache", {:merge, [{"memory_high_mb", agent_cache_budget(instance)}]}}
        ]
    )
  end

  # Hermes sheds cached sessions above a memory budget it reads from its cgroup
  # (65 % of memory.high). In a gVisor sandbox the cgroup tree is empty, so a
  # gvisor bot is given the budget a native one computes from the unit's
  # MemoryHigh=800M (ops/hermes@.service); a native bot keeps the automatic one.
  @gvisor_cache_budget_mb "520"

  defp agent_cache_budget(instance) do
    if Druzhok.BotSandbox.gvisor?(instance), do: @gvisor_cache_budget_mb, else: :delete
  end

  # Sub-agent limits (hermes defaults: 10 children, 250 iterations, no timeout,
  # depth 1). Not a bound on total time: child_timeout_seconds counts seconds
  # with no progress, and each child has its own 30 iterations, not a share of
  # the parent's. Depth 1: a child cannot spawn children.
  @delegation_limits [
    {"max_concurrent_children", "2"},
    {"max_iterations", "30"},
    {"child_timeout_seconds", "300"},
    {"max_spawn_depth", "1"}
  ]

  defp sync_delegation_block(content), do: put_block(content, "delegation", @delegation_limits)

  # Python kept alive between execute_code calls (hermes defaults: 4 kernels,
  # 30 min idle). One kernel with pypdf/openpyxl loaded holds 130-210 MB of the
  # bot's memory, and while it lives the bot has more than one process, so
  # Lifecycle.Idle never lets it sleep. 1 kernel, closed after 3 min idle:
  # files survive, Python variables of a call made later than that do not.
  @code_kernel_limits [
    {"max_session_kernels", "1"},
    {"kernel_idle_timeout", "180"}
  ]

  defp sync_code_execution_block(content),
    do: put_block(content, "code_execution", @code_kernel_limits)

  # Bundled skills that need a Mac, GitHub access, an external API or a
  # coding-agent CLI that is not installed; the skills index in every system
  # prompt lists them and some send the model after tools it lacks. Coding
  # itself stays (file, terminal and code-execution tools; codebase-inspection,
  # plan). google-workspace returns with a Google integration. Turned off by
  # name (hermes `skills.disabled`), never deleted, on every bot (operator,
  # 2026-10-25): a manifest check missed skills an older hermes left behind,
  # and a skill the bot made with one of these exact names is hidden too.
  # docx, xlsx and powerpoint: hermes 0.23 merged them into `microsoft-office`,
  # and skills_sync leaves the old copies on a bot made before it.
  @disabled_skills ~w(
    claude-code codex opencode computer-use merge-reconciler
    apple-notes apple-reminders findmy imessage
    github github-auth github-code-review github-issues github-issue-to-pr github-pr-workflow
    github-repo-management
    huggingface-hub serving-llms-vllm llama-cpp weights-and-biases evaluating-llms-harness
    sdlc-review openhue xurl himalaya comfyui touchdesigner-mcp
    airtable box google-workspace notion teams-meeting-pipeline
    docx xlsx powerpoint
  )

  defp sync_skills_block(content),
    do: put_block(content, "skills", [{"disabled", {:list, @disabled_skills}}])

  # The bot's working directory (`terminal.cwd`, canonical in hermes 0.22,
  # gateway/run.py:2152). MESSAGING_CWD in env_vars/1 carries the same value
  # for one more release, for rollback.
  defp sync_terminal_block(content, data_root) do
    put_block(content, "terminal", [{"cwd", ~s("#{Path.join(data_root, "workspace")}")}])
  end

  # `messaging.enabled_platforms` was written by druzhok's first seeds;
  # nothing in hermes 0.22 reads it (Telegram is on via platforms.telegram).
  defp drop_messaging_block(content),
    do: put_block(content, "messaging", [{"enabled_platforms", :delete}])

  @doc false
  # The keys `sync_config/2` writes for the config-tuning change, removed for
  # its rollback (spec 2026-10-25-hermes-config-tuning-design.md): the old
  # sync never removes them, so a plain revert would leave them in force.
  # `model.supports_vision` and `agent.image_input_mode` stay (live before it).
  def strip_tuning_keys(content) do
    content
    |> put_block("model", [{"context_length", :delete}])
    |> put_block(
      "agent",
      Enum.map(@turn_budget, fn {k, _} -> {k, :delete} end) ++ [{"disabled_toolsets", :delete}]
    )
    |> put_block("delegation", Enum.map(@delegation_limits, fn {k, _} -> {k, :delete} end))
    |> put_block("code_execution", Enum.map(@code_kernel_limits, fn {k, _} -> {k, :delete} end))
    |> put_block("skills", [{"disabled", :delete}])
    |> put_block("terminal", [{"cwd", :delete}])
  end

  # Set druzhok-owned children of the top-level `name:` block. `owned` is
  # [{key, value}], value one of: a YAML scalar (a string written as is),
  # {:list, items} (a one-line flow list), {:merge, owned} (a nested block
  # whose other children are kept), or :delete. Each
  # owned key is dropped with its whole body (blank lines, deeper lines,
  # hermes's same-indent `- item` lists) and rendered fresh at the top of the
  # block, so a changed value leaves nothing behind and a second run changes
  # nothing. A block left empty loses its header; a missing one is appended.
  defp put_block(content, name, owned) do
    case inline_block(content, name) do
      :none ->
        put_block_lines(content, name, owned)

      {:empty, header} ->
        put_block_lines(String.replace(content, header, name <> ":", global: false), name, owned)

      # A hand-written flow mapping (`terminal: {backend: local}`) is left as
      # it is: appending a second block would be a duplicate key.
      :flow ->
        content
    end
  end

  # How the top-level `name:` line carries an inline value: none (a block
  # header or no such key), an empty one (`{}`, `null`, `~`), or anything else.
  defp inline_block(content, name) do
    case Regex.run(~r/^#{Regex.escape(name)}:[ \t]+([^#\s][^\n]*?)[ \t]*(?:#[^\n]*)?$/m, content) do
      [header, value] when value in ["{}", "null", "~"] -> {:empty, header}
      [_, _] -> :flow
      nil -> :none
    end
  end

  defp put_block_lines(content, name, owned) do
    lines = String.split(content, "\n")

    case yaml_block(lines, 0, name, 0, length(lines) - 1) do
      nil ->
        case put_children([], owned, 2) do
          [] ->
            content

          body ->
            String.trim_trailing(content) <>
              "\n\n" <> Enum.join([name <> ":" | body], "\n") <> "\n"
        end

      {idx, last} ->
        case put_children(Enum.slice(lines, (idx + 1)..last//1), owned, 2) do
          [] -> splice(lines, idx, last, [])
          body -> splice(lines, idx + 1, last, body)
        end
    end
  end

  defp put_children(body, owned, default_indent) do
    indent = child_indent(body, default_indent)

    {taken, rest} =
      Enum.reduce(owned, {%{}, body}, fn {key, _}, {taken, lines} ->
        {child, lines} = take_child(lines, indent, key)
        {Map.put(taken, key, child), lines}
      end)

    rendered =
      Enum.flat_map(owned, fn {key, value} -> render_child(key, value, taken[key], indent) end)

    lines = rendered ++ rest
    if Enum.all?(lines, &(String.trim(&1) == "")), do: [], else: lines
  end

  defp render_child(_key, :delete, _old, _indent), do: []

  defp render_child(key, {:list, items}, _old, indent),
    do: [pad(indent) <> key <> ": [" <> Enum.join(items, ", ") <> "]"]

  defp render_child(key, {:merge, owned}, old, indent) do
    old_body =
      case old do
        [_header | body] -> body
        nil -> []
      end

    case put_children(old_body, owned, indent + 2) do
      [] -> []
      body -> [pad(indent) <> key <> ":" | body]
    end
  end

  defp render_child(key, value, _old, indent) when is_binary(value),
    do: [pad(indent) <> key <> ": " <> value]

  defp child_indent(body, default) do
    case Enum.find(body, fn l ->
           t = String.trim(l)
           t != "" and not String.starts_with?(t, "#")
         end) do
      nil -> default
      line -> indent_of(line)
    end
  end

  # `key:` at exactly `indent` and its body (child_body_line?/2).
  # `{nil, lines}` when absent.
  defp take_child(lines, indent, key) do
    header = ~r/^ {#{indent}}#{Regex.escape(key)}:(\s|$)/

    case Enum.find_index(lines, &Regex.match?(header, &1)) do
      nil ->
        {nil, lines}

      i ->
        {before, [h | after_header]} = Enum.split(lines, i)

        {body, rest} =
          Enum.split_while(after_header, &child_body_line?(&1, indent))

        {[h | body], before ++ rest}
    end
  end

  # Hermes trims silence from longer voice notes before a cloud STT upload
  # and re-encodes them to m4a (`stt.cloud_trim_silence`, default true). The
  # proxy's /v1/audio/transcriptions only carries wav/mp3/ogg to ruoc, so the
  # trimmed upload gets a 400 and the note is never transcribed. Telegram
  # voice notes are ogg/opus already; upload them as they are.
  defp sync_stt_block(content) do
    sync_yaml_block(content, "stt",
      upsert: &upsert_indented_line(&1, "cloud_trim_silence", "false"),
      default:
        "stt:\n  enabled: true\n  provider: \"openai\"\n  cloud_trim_silence: false\n  openai:\n    model: \"whisper-1\""
    )
  end

  # Slash-command access + Telegram command menu (upstream config keys, see
  # hermes gateway/slash_access.py and hermes_cli/commands.py — no fork patch).
  #
  # Tenants are "users" in hermes's terms: they may run @user_commands, and
  # everything else (/model, /tools, /config, /yolo, ...) replies "⛔ admin-only".
  # /help and /whoami are always allowed by hermes. The operator (Settings
  # `operator_telegram_id`) is the admin in DMs and groups; hermes only turns
  # the gate on when allow_admin_from is non-empty, so "0" stands in when no
  # operator is configured (no Telegram user has id 0).
  #
  # The menu Telegram shows on "/" is cut to exactly @menu_commands:
  # priority_mode=replace ranks them first, max_commands drops the rest.
  # `start` is hermes's built-in /start, which greets in end-user mode
  # (sync_end_user_keys/1);
  # hermes checks the typed name against the policy, so it must be listed.
  # /compress (alias /compact) is DM-only: in a group any member could spend the
  # owner's money on summaries.
  # With group reading on, a group is one shared chat with all the bot's tools:
  # a member's /new or /stop would wipe or stop it for everyone, while /compress
  # is no more than a private turn costs there.
  @user_commands ~w(start new stop voice compress)
  @group_user_commands @user_commands -- ~w(compress)
  @reading_group_user_commands @user_commands -- ~w(new stop)
  @menu_commands ~w(new stop)
  @telegram_extra_keys ~w(allow_admin_from user_allowed_commands group_allow_admin_from group_user_allowed_commands group_toolsets group_media command_menu drop_pending_on_cold_boot gateway_restart_notification)

  def user_commands, do: @user_commands
  def menu_commands, do: @menu_commands

  defp group_toolsets(true), do: ["web", "image_gen"]
  defp group_toolsets(false), do: ["web"]

  # No key at all when off: render_yaml would write `[]` as a bare (null) key, and
  # `group_media` is in @telegram_extra_keys, so an old value is dropped.
  defp group_media(true), do: [{"group_media", ["image"]}]
  defp group_media(false), do: []

  defp group_user_commands(instance) do
    if Druzhok.GroupReading.on?(instance),
      do: @reading_group_user_commands,
      else: @group_user_commands
  end

  defp sync_telegram_extra(content, instance) do
    admin = operator_telegram_id(instance)
    group_images = Voice.group_images?(instance)

    owned = [
      {"allow_admin_from", [~s("#{admin}")]},
      {"user_allowed_commands", @user_commands},
      {"group_allow_admin_from", [~s("#{admin}")]},
      {"group_user_allowed_commands", group_user_commands(instance)},
      # Anyone in an approved group can talk to the bot, so web only: no terminal,
      # files, cron, memory, sites or vision (it opens any path). «Картинки в группах»
      # with pictures on adds image_gen: new pictures or redraws from current-run
      # photo labels; group_media lets this turn's own pictures out and photos in.
      # Written with group reading on too: HERMES_GROUP_LIMITS=off has hermes ignore
      # both, and a switch back needs them in place.
      {"group_toolsets", group_toolsets(group_images)},
      {"command_menu",
       [
         {"priority_mode", "replace"},
         {"max_commands", to_string(length(@menu_commands))},
         {"priority", @menu_commands}
       ]},
      # Hermes's default (true) has Telegram discard every update sent while
      # the bot was down, on every restart. Keep them.
      {"drop_pending_on_cold_boot", "false"},
      # TELEGRAM_HOME_CHANNEL is the owner, so every stop (each sleep too)
      # sent «⚠️ Hermes завершает работу…» and the online ping to the owner.
      {"gateway_restart_notification", "false"}
    ] ++ group_media(group_images)

    lines = String.split(content, "\n")

    case yaml_block(lines, 0, "platforms", 0, length(lines) - 1) do
      nil ->
        String.trim_trailing(content) <>
          "\n\nplatforms:\n  telegram:\n    extra:\n" <> render_yaml(owned, 6, 2) <> "\n"

      {p_idx, p_end} ->
        case yaml_block(lines, nil, "telegram", p_idx + 1, p_end) do
          nil ->
            insert = ["  telegram:", "    extra:" | String.split(render_yaml(owned, 6, 2), "\n")]
            splice(lines, p_idx + 1, p_idx, insert)

          {t_idx, t_end} ->
            step = indent_of(Enum.at(lines, t_idx))

            case yaml_block(lines, nil, "extra", t_idx + 1, t_end) do
              nil ->
                insert = [
                  pad(2 * step) <> "extra:"
                  | String.split(render_yaml(owned, 3 * step, step), "\n")
                ]

                splice(lines, t_idx + 1, t_idx, insert)

              {e_idx, e_end} ->
                e_indent = indent_of(Enum.at(lines, e_idx))
                body = Enum.slice(lines, (e_idx + 1)..e_end//1)
                kept = drop_owned_keys(body, @telegram_extra_keys)
                rendered = String.split(render_yaml(owned, e_indent + step, step), "\n")
                splice(lines, e_idx + 1, e_end, rendered ++ kept)
            end
        end
    end
  end

  # CleoHub's tools (plan, plans, help, notices, invite, avatar, music, storage)
  # are served by druzhok's own `POST /mcp/cleohub` under the bot's tenant key.
  # Hermes reaches them through the fork's `cleohub` plugin (@enabled_plugins),
  # plain JSON-RPC over httpx, not through `mcp_servers`: hermes's MCP client
  # loaded the whole `mcp` package, ~17 MB in every bot. So the
  # `mcp_servers.cleohub` entry older starts wrote is taken out on every start;
  # every other server stays, and a block left with no server goes with its
  # header (an empty block would still be read as a server list). A hand-written
  # flow mapping (`mcp_servers: {a: …}`) is left as it is. The plugin's tools
  # are in the `cleohub` toolset, which a group turn never gets
  # (`group_toolsets` above).
  defp drop_cleohub_mcp(content) do
    lines = String.split(content, "\n")

    case inline_block(content, "mcp_servers") do
      # A block header (or no such key: yaml_block finds nothing).
      :none ->
        case yaml_block(lines, 0, "mcp_servers", 0, length(lines) - 1) do
          nil ->
            content

          {idx, last} ->
            body = Enum.slice(lines, (idx + 1)..last//1)
            step = child_indent(body, 2)

            case drop_child(body, step, "cleohub") do
              nil ->
                content

              kept ->
                if Enum.any?(kept, &server_line?/1),
                  do: splice(lines, idx + 1, last, kept),
                  else: splice(lines, idx, last, [])
            end
        end

      _ ->
        content
    end
  end

  # `body` without the child `key:` at `indent` and its own lines, or nil when
  # there is none. Unlike take_child/3, a comment at the child's indent or
  # shallower ends it: it belongs to the next server.
  defp drop_child(body, indent, key) do
    header = ~r/^ {#{indent}}#{Regex.escape(key)}:(\s|$)/

    case Enum.find_index(body, &Regex.match?(header, &1)) do
      nil ->
        nil

      i ->
        {before, [_ | after_header]} = Enum.split(body, i)
        rest = Enum.drop_while(after_header, &(String.trim(&1) == "" or indent_of(&1) > indent))
        before ++ rest
    end
  end

  defp server_line?(line) do
    t = String.trim(line)
    t != "" and not String.starts_with?(t, "#")
  end

  defp operator_telegram_id(instance) do
    case Map.get(instance, :operator_telegram_id) do
      id when is_integer(id) -> to_string(id)
      id when is_binary(id) and id != "" -> String.trim(id)
      _ -> "0"
    end
  end

  # {first_line_idx, last_body_idx} of `key:` at `indent` (nil = any indent > 0)
  # within lines[from..to]; the body is every following line that is blank or
  # indented deeper than the key.
  defp yaml_block(lines, indent, key, from, to) when from <= to do
    Enum.find_value(from..to, fn i ->
      line = Enum.at(lines, i)

      if yaml_key_line?(line, key, indent) do
        k = indent_of(line)

        last =
          Enum.reduce_while((i + 1)..to//1, i, fn j, acc ->
            l = Enum.at(lines, j)
            if String.trim(l) == "" or indent_of(l) > k, do: {:cont, j}, else: {:halt, acc}
          end)

        {i, trim_blank_tail(lines, i, last)}
      end
    end)
  end

  defp yaml_block(_lines, _indent, _key, _from, _to), do: nil

  # Whether `line` still belongs to the body of a key at `indent`: blank,
  # deeper, a comment, or a `- item` hermes's dumper puts at the key's own
  # indent. Shared by drop_owned_keys/2 and take_child/3.
  defp child_body_line?(line, indent) do
    trimmed = String.trim(line)

    trimmed == "" or indent_of(line) > indent or String.starts_with?(trimmed, "#") or
      (indent_of(line) == indent and String.starts_with?(trimmed, "- "))
  end

  # A header may carry a trailing comment (`terminal: # shell`).
  defp yaml_key_line?(line, key, indent) do
    case Regex.run(~r/^([ \t]*)([A-Za-z0-9_]+):[ \t]*(?:#.*)?$/, line) do
      [_, ws, ^key] -> if indent == nil, do: byte_size(ws) > 0, else: byte_size(ws) == indent
      _ -> false
    end
  end

  defp trim_blank_tail(lines, first, last) do
    Enum.reduce_while(last..first//-1, first, fn j, _ ->
      if String.trim(Enum.at(lines, j)) == "", do: {:cont, first}, else: {:halt, j}
    end)
  end

  # Remove `key:` lines (and their nested bodies) for keys we own, keep the rest
  # (e.g. dm_topics hermes writes back at runtime).
  defp drop_owned_keys(body, keys) do
    Enum.reduce(body, {[], nil}, fn line, {acc, skipping} ->
      cond do
        skipping != nil and child_body_line?(line, skipping) ->
          {acc, skipping}

        Regex.run(~r/^([ \t]*)([A-Za-z0-9_]+):/, line) |> owned_key?(keys) ->
          {acc, indent_of(line)}

        true ->
          {[line | acc], nil}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp owned_key?([_, _ws, key], keys), do: key in keys
  defp owned_key?(_, _keys), do: false

  # Replace lines[from..to] with `insert` (to < from inserts before `from`).
  defp splice(lines, from, to, insert) do
    {head, _} = Enum.split(lines, from)
    tail = Enum.drop(lines, to + 1)
    Enum.join(head ++ insert ++ tail, "\n")
  end

  # Render [{key, scalar | [scalar] | [{key, _}]}] as YAML at `indent`, `step`
  # spaces per level; list items sit one step under their key.
  defp render_yaml(pairs, indent, step) do
    pairs
    |> Enum.flat_map(fn
      {key, [{_, _} | _] = nested} ->
        [
          pad(indent) <> key <> ":"
          | render_yaml(nested, indent + step, step) |> String.split("\n")
        ]

      {key, items} when is_list(items) ->
        [pad(indent) <> key <> ":" | Enum.map(items, &(pad(indent + step) <> "- " <> &1))]

      {key, scalar} ->
        [pad(indent) <> key <> ": " <> scalar]
    end)
    |> Enum.join("\n")
  end

  defp indent_of(line), do: byte_size(line) - byte_size(String.trim_leading(line, " "))
  defp pad(n), do: String.duplicate(" ", n)

  # Enable gateway streaming. `transport: auto` streams private chats with
  # Telegram's native drafts (sendMessageDraft, smooth) and groups with message
  # edits. Existing bots were seeded before the streaming block existed, so it
  # is appended when absent, and the block druzhok seeded earlier with
  # `transport: edit` moves to auto; a block anyone wrote differently is kept.
  # New bots get the same from build_config_yaml/1.
  @old_streaming "\nstreaming:\n  enabled: true\n  transport: edit\n  edit_interval: 0.6\n  buffer_threshold: 60\n"
  @streaming "\nstreaming:\n  enabled: true\n  transport: auto\n  edit_interval: 0.6\n  buffer_threshold: 60\n"
  defp sync_streaming_block(content) do
    cond do
      String.contains?(content, @old_streaming) -> String.replace(content, @old_streaming, @streaming)
      Regex.match?(~r/^streaming:/m, content) -> content
      true -> content <> @streaming
    end
  end

  # Web search: hermes 0.17 moved web search into a bundled-but-disabled plugin
  # (`web/firecrawl`). The 0.16->0.17 config migration leaves `plugins.enabled: []`,
  # so web_search silently falls back to the browser. We ship FIRECRAWL_API_URL +
  # FIRECRAWL_API_KEY (env_vars/1) pointing at druzhok's /v2/search (perplexity),
  # so enabling the plugin is all that's needed. Idempotent; covers existing bots
  # (here) and new bots (build_config_yaml/1 seeds the same block).
  # `plugins.disabled` follows the same rules (@disabled_plugins below).
  #
  # `cleohub` (the fork's plugin): CleoHub's tools without hermes's MCP client,
  # see drop_cleohub_mcp/1.
  #
  # `host-events` (the fork's plugin, pay-flow spec): tells druzhok when a turn
  # ended (`POST /hooks/turn-complete`) and long-polls the bot's song notes
  # (`GET /hooks/events`), injecting each as a turn, which hermes allows only
  # with `plugins.entries.host-events.allow_gateway_injection: true`. A hermes
  # without the plugin ignores the name in `enabled` (nothing matches it).
  @web_search_plugin "web/firecrawl"
  @host_events_plugin "host-events"
  @cleohub_plugin "cleohub"
  @enabled_plugins [@host_events_plugin, @cleohub_plugin, @web_search_plugin]

  # Bundled platform plugins bots never use (they talk only to Telegram). Hermes
  # imports a bundled platform at gateway start unless `plugins.disabled` names it,
  # by its registry key `<category>/<dir>` (`plugin_identity.manifest_identity`;
  # the manifest names `discord-platform`/`slack-platform` would match too):
  # discord.py, nacl, davey and slack_bolt/slack_sdk are ~25 MB of every bot;
  # the others (a2a, signal, matrix, email, whatsapp, ...) ~6 MB together. Every
  # bundled platform but telegram, as of 1.0.0: compare the tree's
  # `plugins/platforms/` with this list on each upstream update.
  @disabled_plugins ~w(
    platforms/discord platforms/slack platforms/a2a platforms/bluebubbles platforms/buzz
    platforms/email platforms/google_chat platforms/irc platforms/line platforms/matrix
    platforms/mattermost platforms/ntfy platforms/photon platforms/raft platforms/signal
    platforms/simplex platforms/sms platforms/teams platforms/whatsapp platforms/whatsapp_cloud
  )

  # Both host policy, written on every start whatever the bot's config holds.
  # `auto_update_check_hours: 0` turns off the plugin-update check (bots reach no
  # plugin source anyway), and a hermes that reads it first skips importing the
  # plugin manager. `dashboard.warm_on_start: false` keeps the web dashboard
  # unbuilt until its first request (~25 MB at idle); a hermes without the key
  # ignores it. `catalog_recovery: false` skips the catalog plugin recovery a
  # gateway runs at start (installs for features that left core and catalog
  # platforms; bots download nothing) and its parse of ~3,000 catalog files,
  # 1-3 s of every wake; a hermes without the key ignores it.
  @plugin_update_check_hours "0"

  defp sync_plugins_block(content) do
    content =
      case inline_block(content, "plugins") do
        # A hand-written flow mapping (`plugins: {…}`) is left as it is.
        :flow -> content
        {:empty, header} -> content |> String.replace(header, "plugins:", global: false) |> put_plugin_lists()
        :none -> put_plugin_lists(content)
      end

    put_block(content, "plugins", [
      {"auto_update_check_hours", @plugin_update_check_hours},
      {"catalog_recovery", "false"},
      {"entries", {:merge, [{@host_events_plugin, {:merge, [{"allow_gateway_injection", "true"}]}}]}}
    ])
  end

  defp sync_dashboard_block(content),
    do: put_block(content, "dashboard", [{"warm_on_start", "false"}])

  defp put_plugin_lists(content) do
    content
    |> put_plugin_list("enabled", @enabled_plugins)
    |> put_plugin_list("disabled", @disabled_plugins)
  end

  # Adds the missing ones of `names` to `plugins.<key>`, looking only inside the
  # top-level `plugins:` block (another block's `enabled:` is never touched).
  # Whatever else is listed stays, in its order; a list already complete in
  # block form is left byte for byte.
  defp put_plugin_list(content, key, names) do
    lines = String.split(content, "\n")

    case yaml_block(lines, 0, "plugins", 0, length(lines) - 1) do
      nil ->
        String.trim_trailing(content) <>
          "\n\nplugins:\n  #{key}:\n" <> Enum.map_join(names, "\n", &("  - " <> &1)) <> "\n"

      {idx, last} ->
        body = Enum.slice(lines, (idx + 1)..last//1)
        step = child_indent(body, 2)
        {old, rest} = take_child(body, step, key)
        {have, block?, extra} = list_items(old, key)
        want = have ++ (names -- have)

        if block? and want == have do
          content
        else
          child = [pad(step) <> key <> ":" | Enum.map(want, &(pad(step) <> "- " <> &1))]
          splice(lines, idx + 1, last, child ++ extra ++ rest)
        end
    end
  end

  # {names, written as a block list?, the comment and blank lines kept}.
  defp list_items(nil, _key), do: {[], false, []}

  defp list_items([header | body], key) do
    {items, extra} = Enum.split_with(body, &String.starts_with?(String.trim(&1), "- "))
    listed = Enum.map(items, &(&1 |> String.trim() |> String.trim_leading("- ") |> unquote_scalar()))

    case Regex.run(~r/^[ \t]*#{Regex.escape(key)}:[ \t]*(.*?)[ \t]*(?:#.*)?$/, header) do
      [_, ""] ->
        {listed, true, extra}

      [_, "[" <> flow] ->
        inline =
          flow
          |> String.trim_trailing("]")
          |> String.split(",", trim: true)
          |> Enum.map(&unquote_scalar(String.trim(&1)))
          |> Enum.reject(&(&1 == ""))

        {inline ++ listed, false, extra}

      _ ->
        {listed, false, extra}
    end
  end

  defp unquote_scalar(v), do: v |> String.trim() |> String.trim("\"") |> String.trim("'")

  defp sync_model_default(content, model) do
    Regex.replace(
      ~r/^(\s*default:\s*).*$/m,
      content,
      ~s(\\1"#{model}"),
      global: false
    )
  end

  # config.yaml was seeded once (build_config_yaml/1) with the proxy on
  # loopback, which a bot in its own netns cannot reach. `model.base_url` and
  # `tts.openai.base_url` move to proxy_url/0 when they still hold exactly that
  # old address; anything else written there is left alone. (`auxiliary.vision`
  # is rewritten on every start anyway.)
  defp sync_proxy_urls(content), do: repoint_proxy_urls(content, proxy_url())

  @doc false
  def repoint_proxy_urls(content, url) do
    old = "http://127.0.0.1:#{proxy_port()}/v1"

    if url == old do
      content
    else
      lines = String.split(content, "\n")

      lines
      |> repoint(["model", "base_url"], old, url)
      |> repoint(["tts", "openai", "base_url"], old, url)
      |> Enum.join("\n")
    end
  end

  defp repoint(lines, path, old, url) do
    with i when is_integer(i) <- key_line(lines, path, 0, 0, length(lines) - 1),
         [_, head, ^old, tail] <-
           Regex.run(~r/^(\s+[A-Za-z0-9_]+:[ \t]*)["']?([^"'\s#]*)["']?([ \t]*(?:#.*)?)$/, Enum.at(lines, i)) do
      List.replace_at(lines, i, ~s(#{head}"#{url}"#{tail}))
    else
      _ -> lines
    end
  end

  # The index of the scalar line at the end of a key path, each key a child of
  # the one before; nil when any of them is missing.
  defp key_line(lines, [key], indent, from, to) when from <= to do
    Enum.find(from..to, fn i ->
      line = Enum.at(lines, i)
      indent_of(line) == indent and String.starts_with?(String.trim_leading(line), key <> ":")
    end)
  end

  defp key_line(lines, [key | rest], indent, from, to) when from <= to and rest != [] do
    case yaml_block(lines, indent, key, from, to) do
      {i, last} when last > i ->
        body = Enum.slice(lines, (i + 1)..last//1)
        key_line(lines, rest, child_indent(body, indent + 2), i + 1, last)

      _ ->
        nil
    end
  end

  defp key_line(_lines, _path, _indent, _from, _to), do: nil

  # Hermes 0.14 (#28660) gates env-var key fallbacks on authoritative hosts —
  # a `provider: custom` block pointing at our local proxy no longer auto-picks
  # up OPENROUTER_API_KEY. Explicitly set api_key with a ${VAR} template so
  # load_config()'s _expand_env_vars resolves it per-instance.
  #
  # Match only api_key WITHIN the top-level model: block (other blocks like
  # auxiliary.vision and custom_providers also have api_key lines).
  defp sync_model_api_key(content) do
    model_block_re = ~r/^model:\n((?:[ \t]+.*\n)+)/m

    case Regex.run(model_block_re, content, return: :index) do
      nil ->
        content

      [{_, _}, {body_start, body_len}] ->
        body = binary_part(content, body_start, body_len)

        if String.match?(body, ~r/^\s+api_key:\s/m) do
          content
        else
          new_body =
            Regex.replace(
              ~r/^(\s+base_url:[ \t]*.*\n)/m,
              body,
              "\\1  api_key: \"${OPENROUTER_API_KEY}\"\n",
              global: false
            )

          binary_part(content, 0, body_start) <>
            new_body <>
            binary_part(
              content,
              body_start + body_len,
              byte_size(content) - body_start - body_len
            )
        end
    end
  end

  # Since hermes 2026-04 (commit 976bad5b), config.yaml takes priority
  # over env vars for auxiliary task settings. Write the vision config
  # block so hermes routes vision calls through the druzhok proxy.
  # Images go through ruoc-gateway too; without an explicit vision model the
  # bot's own model reads them (the ruoc default has the attachment capability).
  defp vision_model_for(instance, model) do
    case Map.get(instance, :image_model) do
      v when v in [nil, ""] -> model
      vision -> vision
    end
  end

  # Compression summaries run on the bot's model. ruoc-flash (GLM) could not
  # turn reasoning off ("Reasoning is mandatory"), and at its default depth it
  # spent a whole 32k output cap thinking over a 60k-token history and returned
  # no summary, so the session could never compact. "low" kept it short; the
  # bots have since moved to DeepSeek and the value stays.
  @compression_block """
    compression:
      reasoning_effort: "low"
  """

  # Only `auxiliary.vision` and `auxiliary.compression` belong to druzhok;
  # their other keys and every other aux task (background_review,
  # title_generation, …) are kept. This used to replace the whole block.
  defp sync_auxiliary_block(content, vision_model, tenant_key) do
    put_block(content, "auxiliary", [
      {"vision",
       {:merge,
        [
          {"provider", "custom"},
          {"base_url", ~s("#{proxy_url()}")},
          {"api_key", ~s("#{tenant_key}")},
          {"model", ~s("#{vision_model}")}
        ]}},
      {"compression", {:merge, [{"reasoning_effort", ~s("low")}]}}
    ])
  end

  # Always per user, whatever `group_shared_memory` says. It matters only in a
  # group hermes does not observe: with group reading on, hermes keeps an observed
  # group (TELEGRAM_GROUP_ALLOWED_CHATS) in one shared session whatever this says.
  defp sync_group_sessions_per_user(content) do
    upsert_yaml_line(content, "group_sessions_per_user", true)
  end

  defp upsert_yaml_line(content, key, value) do
    line = "#{key}: #{value}"
    pattern = ~r/^#{Regex.escape(key)}:.*$/m

    if Regex.match?(pattern, content) do
      Regex.replace(pattern, content, line)
    else
      String.trim_trailing(content) <> "\n\n" <> line <> "\n"
    end
  end

  # Druzhok owns `memory.provider` (builtin, or mnemosyne when the bot's
  # memory_provider says so); legacy MEMORY.md/USER.md memory stays on in
  # both cases (hermes runs one external provider alongside builtin).
  # Char-limit fields are left alone so user edits survive.
  #
  # The mnemosyne sub-block is written as a flow mapping on one line. Hermes
  # re-dumps config.yaml at runtime as a block mapping, so any existing
  # `mnemosyne:` key is dropped with its body first and re-added; otherwise
  # the one-line upsert would leave the old nested lines dangling.
  @mnemosyne_tools ~w(mnemosyne_remember mnemosyne_recall mnemosyne_forget)

  defp sync_memory_block(content, instance) do
    provider = memory_provider(instance)

    sync_yaml_block(content, "memory",
      upsert: fn body ->
        # The body ends in a newline the block regex captured; split off that
        # final "" before dropping keys, or a trailing mnemosyne mapping takes
        # it along and the next top-level key lands on the block's last line.
        {lines, tail} = body |> String.split("\n") |> Enum.split(-1)

        body =
          lines
          |> drop_owned_keys(["mnemosyne"])
          |> Kernel.++(tail)
          |> Enum.join("\n")
          |> upsert_indented_line("provider", provider)
          |> upsert_indented_line("memory_enabled", "true")
          |> upsert_indented_line("user_profile_enabled", "true")

        if provider == "mnemosyne", do: mnemosyne_line() <> "\n" <> body, else: body
      end,
      default: default_memory_block(provider)
    )
  end

  defp mnemosyne_line, do: "  mnemosyne: {tools: [#{Enum.join(@mnemosyne_tools, ", ")}]}"

  # When image_gen is enabled, point hermes at the OpenAI plugin (which the
  # `openai>=2.x` SDK auto-routes through `OPENAI_BASE_URL` → druzhok proxy).
  # When disabled, blank the provider so hermes falls back to its built-in
  # FAL path (which short-circuits without `FAL_KEY` and just returns an
  # error to the agent).
  defp sync_image_gen_block(content, instance) do
    enabled? = Map.get(instance, :image_gen_enabled, false) == true
    provider = if enabled?, do: "openai", else: ""

    sync_yaml_block(content, "image_gen",
      upsert: &upsert_indented_line(&1, "provider", provider),
      default: if(enabled?, do: "image_gen:\n  provider: #{provider}", else: nil)
    )
  end

  # Splice an indented YAML block (`<name>:` + indented children) through
  # `upsert`. If the block is missing and `default` is non-nil, append it;
  # otherwise leave content untouched. Splices via offsets so `upsert`
  # returning the same body as input is a guaranteed no-op (and so the
  # `if updated != content` write-guard in sync_config/2 does the right
  # thing on every restart).
  defp sync_yaml_block(content, name, opts) do
    upsert = Keyword.fetch!(opts, :upsert)
    default = Keyword.get(opts, :default)
    block_pattern = ~r/(?m)^(#{Regex.escape(name)}:[ \t]*\n)((?:[ \t]+\S[^\n]*\n)*)/

    case Regex.run(block_pattern, content, return: :index) do
      [_, _header, {body_off, body_len}] when body_len > 0 ->
        body = binary_part(content, body_off, body_len)
        prefix = binary_part(content, 0, body_off)
        suffix_off = body_off + body_len
        suffix = binary_part(content, suffix_off, byte_size(content) - suffix_off)
        prefix <> upsert.(body) <> suffix

      _ when is_binary(default) ->
        String.trim_trailing(content) <> "\n\n" <> default <> "\n"

      _ ->
        content
    end
  end

  defp upsert_indented_line(body, key, value) do
    pattern = ~r/(?m)^([ \t]+)#{Regex.escape(key)}:[^\n]*$/

    if Regex.match?(pattern, body) do
      Regex.replace(pattern, body, "\\1#{key}: #{value}", global: false)
    else
      "  #{key}: #{value}\n" <> body
    end
  end

  defp default_memory_block(provider) do
    mnemosyne = if provider == "mnemosyne", do: "\n" <> mnemosyne_line(), else: ""

    """
    memory:
      provider: #{provider}
      memory_enabled: true
      user_profile_enabled: true#{mnemosyne}
      memory_char_limit: #{@memory_char_limit}
      user_char_limit: #{@user_char_limit}\
    """
  end

  # Druzhok used to seed a `quick_commands.start` alias to /new. Hermes's
  # built-in /start wins over quick commands, so the alias never ran; it is
  # removed when it is exactly druzhok's, and any other quick command stays.
  # Can go once every live bot has started on this code.
  defp drop_start_alias(content) do
    lines = String.split(content, "\n")

    with {idx, last} <- yaml_block(lines, 0, "quick_commands", 0, length(lines) - 1),
         body = Enum.slice(lines, (idx + 1)..last//1),
         {[_ | child], _rest} <- take_child(body, child_indent(body, 2), "start"),
         ["target: new", "type: alias"] <-
           child |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) |> Enum.sort() do
      put_block(content, "quick_commands", [{"start", :delete}])
    else
      _ -> content
    end
  end

  def read_allowed_users(data_root) do
    segments = ["platforms", "pairing", "telegram-approved.json"]

    with {:ok, %{bytes: body, truncated: false}} <- TenantFiles.read(data_root, segments, 1_048_576),
         {:ok, map} when is_map(map) <- Jason.decode(body) do
      Map.keys(map)
    else
      _ -> []
    end
  end

  @doc """
  Base URL of druzhok's OpenAI-compatible proxy, as seen by bots. Under
  systemd it is the bots' gateway (`Druzhok.BotNet.gateway/0`) for every bot:
  one in its own netns reaches it through its veth, one in the host netns has
  it as a local address. `Host.Process` (dev) keeps loopback.
  """
  def proxy_url, do: "http://#{proxy_host()}:#{proxy_port()}/v1"

  defp proxy_host do
    if Druzhok.Host.net_isolation?(), do: BotNet.gateway(), else: "127.0.0.1"
  end

  defp proxy_port, do: System.get_env("LLM_PROXY_PORT") || "4000"

  @doc "Env every bot gets: the proxy, its tenant key and its timezone."
  def base_env(instance) do
    %{
      "OPENAI_BASE_URL" => proxy_url(),
      "OPENAI_API_KEY" => Map.get(instance, :tenant_key, "") || "",
      "TZ" => Map.get(instance, :timezone, "UTC") || "UTC"
    }
  end

  # --- Helpers ---

  defp build_allowlist(instance) do
    owner =
      case Map.get(instance, :owner_telegram_id) do
        nil -> []
        "" -> []
        id -> [to_string(id)]
      end

    extra = Instance.get_allowed_ids(instance)

    (owner ++ extra)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.uniq()
    |> Enum.join(",")
  end

  defp build_mention_patterns(instance) do
    case Map.get(instance, :trigger_name) do
      nil ->
        ""

      "" ->
        ""

      name ->
        # Hermes applies re.IGNORECASE; match the Unicode lookarounds in Addressed.
        Jason.encode!(["(?<!\\w)#{Regex.escape(name)}(?!\\w)"])
    end
  end

  defp build_free_response_chats(instance) do
    case Map.get(instance, :allowed_telegram_chats) do
      nil ->
        ""

      "" ->
        ""

      json ->
        case Jason.decode(json) do
          {:ok, list} when is_list(list) ->
            list
            |> Enum.map(&to_string/1)
            |> Enum.reject(&(&1 == ""))
            |> Enum.join(",")

          _ ->
            ""
        end
    end
  end

  def build_config_yaml(instance) do
    model = Map.get(instance, :model) || Druzhok.Ruoc.default_model()
    vision_model = vision_model_for(instance, model)
    tenant_key = Map.get(instance, :tenant_key, "") || ""
    url = proxy_url()

    """
    # Seeded once on first boot and never overwritten; some keys below are
    # kept in step on every start.
    model:
      default: "#{model}"
      provider: "custom"
      base_url: "#{url}"
      # Hermes 0.14 gates env-var fallbacks on authoritative hosts; localhost
      # proxy needs an explicit api_key. ${...} is expanded by load_config().
      api_key: "${OPENROUTER_API_KEY}"

    platforms:
      telegram:
        enabled: #{Map.get(instance, :ruoc_partner) != "app"}
        observe_unmentioned_group_messages: false

    streaming:
      enabled: true
      transport: auto
      edit_interval: 0.6
      buffer_threshold: 60

    stt:
      enabled: true
      provider: "openai"
      cloud_trim_silence: false
      openai:
        # Ignored: the proxy sends audio to ruoc, which picks the model.
        model: "whisper-1"

    tts:
      enabled: true
      provider: "openai"
      openai:
        model: "gpt-4o-mini-tts"
        voice: "alloy"
        base_url: "#{url}"

    auxiliary:
      vision:
        provider: custom
        base_url: "#{url}"
        api_key: "#{tenant_key}"
        model: "#{vision_model}"
    #{@compression_block}
    memory:
      provider: builtin
      memory_enabled: true
      user_profile_enabled: true
      memory_char_limit: #{@memory_char_limit}
      user_char_limit: #{@user_char_limit}

    # Web search through the proxy. Hermes 0.17 gates web search behind this
    # bundled plugin; FIRECRAWL_API_URL/KEY are set in the environment.
    plugins:
      enabled:
      - web/firecrawl
      - host-events
      - cleohub
      disabled:
    #{Enum.map_join(@disabled_plugins, "\n", &("  - " <> &1))}
      auto_update_check_hours: #{@plugin_update_check_hours}
      catalog_recovery: false
      entries:
        host-events:
          allow_gateway_injection: true

    dashboard:
      warm_on_start: false

    group_sessions_per_user: true

    gateway:
      systemd_watchdog_seconds: #{@systemd_watchdog_seconds}
      boot_settle_seconds: #{@boot_settle_seconds}
    """
  end
end
