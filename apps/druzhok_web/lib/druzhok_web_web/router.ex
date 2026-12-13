defmodule DruzhokWebWeb.Router do
  use DruzhokWebWeb, :router

  # No browser routes: the dashboard is gone, the operator uses `ops/druzhok`
  # (docs/superpowers/specs/2026-10-21-dashboard-removal-design.md).

  # LLM Proxy API (used by bots). Every route requires a tenant key.
  pipeline :llm_api do
    plug DruzhokWebWeb.Plugs.LlmAuth
  end

  scope "/v1", DruzhokWebWeb do
    pipe_through :llm_api

    post "/chat/completions", LlmProxyController, :chat_completions
    post "/embeddings", LlmProxyController, :embeddings
    get "/images/models", LlmProxyController, :images_models
    post "/images/generations", LlmProxyController, :images_generations
    post "/images/edits", LlmProxyController, :images_edits
    post "/audio/transcriptions", LlmProxyController, :audio_transcriptions
    post "/audio/speech", LlmProxyController, :audio_speech
  end

  # Firecrawl-compatible v2 API — hermes web_search and web_extract via
  # FIRECRAWL_API_URL. Both forward to ruoc-gateway.
  scope "/v2", DruzhokWebWeb do
    pipe_through :llm_api

    post "/search", LlmProxyController, :firecrawl_search
    post "/scrape", LlmProxyController, :firecrawl_scrape

    # Not Firecrawl: hermes's site_publish and site_delete, forwarded to
    # ruoc-gateway's site API under the bot's own key.
    put "/sites/:site", SitesController, :publish
    delete "/sites/:site", SitesController, :unpublish
  end

  # Shared LibreOffice conversion (Druzhok.Docs). No key needed: a bot's
  # terminal has none, so the caller is known by the uid owning its socket
  # (Plugs.DocsAuth); a tenant key works too. The body is read by the
  # controller, after the caller is known (Endpoint skips this path).
  pipeline :docs_api do
    plug DruzhokWebWeb.Plugs.DocsAuth
  end

  scope "/v2/docs", DruzhokWebWeb do
    pipe_through :docs_api

    post "/convert", DocsController, :convert
  end

  # CleoHub's tools for the bot (the fork's `cleohub` plugin), under its tenant key.
  scope "/mcp", DruzhokWebWeb do
    pipe_through :llm_api

    post "/cleohub", CleohubMcpController, :rpc
    get "/cleohub", CleohubMcpController, :not_allowed
    delete "/cleohub", CleohubMcpController, :not_allowed
  end

  # The bot's `host-events` plugin, under its tenant key (HooksController):
  # its turns ending, its song notes as a long poll, and hermes's incoming-file
  # guard asking for space.
  scope "/hooks", DruzhokWebWeb do
    pipe_through :llm_api

    post "/app-delivery", MobileController, :delivery
    post "/turn-complete", HooksController, :turn_complete
    get "/events", HooksController, :events
    post "/events/ack", HooksController, :ack
    post "/storage/reserve", HooksController, :storage_reserve
    post "/storage/release", HooksController, :storage_release
  end

  # What ruoc-gateway calls back into, under one shared secret: the page fetcher
  # it routes POST /v1/fetch to (localhost in practice; see
  # docs/superpowers/specs/2026-09-05-web-fetch-service-design.md), and the
  # machine page's status for its CleoHub console.
  pipeline :internal_api do
    plug DruzhokWebWeb.Plugs.FetchAuth
  end

  scope "/internal", DruzhokWebWeb do
    pipe_through :internal_api

    post "/app-unlink", AppController, :unlink
    post "/fetch", FetchController, :fetch
    get "/status", StatusController, :show
  end

  # The bot panel: a Telegram Mini App for a bot's owner (spec
  # docs/superpowers/specs/2026-10-24-bot-panel-design.md). Everything under
  # /app needs Caddy's edge header: bots reach this port directly.
  pipeline :panel do
    plug DruzhokWebWeb.Plugs.Edge
  end

  pipeline :panel_api do
    plug DruzhokWebWeb.Plugs.PanelAuth
  end

  pipeline :mobile do
    plug DruzhokWebWeb.Plugs.AppAuth
  end

  scope "/m/api", DruzhokWebWeb do
    pipe_through [:panel, :mobile]
    get "/me", AppController, :me
    post "/bot", AppController, :create
    post "/link", AppController, :link
    get "/main", MobileController, :main
    get "/sessions", MobileController, :sessions
    post "/sessions", MobileController, :new_session
    patch "/sessions/:id", MobileController, :rename
    delete "/sessions/:id", MobileController, :delete
    get "/sessions/:id/messages", MobileController, :messages
    post "/sessions/:id/chat", MobileController, :chat
    get "/runs/:run_id/events", MobileController, :events
    get "/jobs", MobileController, :jobs
    post "/jobs/:id/pause", MobileController, :pause
    post "/jobs/:id/resume", MobileController, :resume
    delete "/jobs/:id", MobileController, :delete_job
    post "/consent", MobileController, :consent
    post "/push-token", MobileController, :register
    delete "/push-token", MobileController, :remove
    get "/settings", MobileController, :settings
    post "/settings", MobileController, :save_settings
    get "/storage/file", MobileController, :download
    get "/invites", MobileController, :invites
    get "/files/:kind", MobileController, :file
    get "/skills", MobileController, :skills
    get "/skills/:name", MobileController, :skill
    get "/skills/:category/:name", MobileController, :skill
    get "/site", MobileController, :site
    get "/site/published", MobileController, :published
    get "/image-models", MobileController, :image_models
    get "/voice-models", MobileController, :voice_models
    post "/files/:kind", MobileController, :save_file
    post "/skills/:name", MobileController, :save_skill
    post "/skills/:category/:name", MobileController, :save_skill
    get "/groups", MobileController, :groups
    post "/groups/:chat_id", MobileController, :group
    post "/group-privacy", MobileController, :group_privacy
    get "/storage", MobileController, :storage
    post "/storage/delete", MobileController, :storage_delete
  end

  scope "/app", DruzhokWebWeb do
    pipe_through :panel

    get "/", PanelPageController, :index
    get "/assets/:file", PanelPageController, :asset

    scope "/api" do
      pipe_through :panel_api

      post "/app-code", AppController, :code
      get "/bot", PanelController, :bot
      get "/invites", PanelController, :invites
      get "/files", PanelController, :files
      get "/files/:kind", PanelController, :file
      get "/jobs", PanelController, :jobs
      get "/skills", PanelController, :skills
      get "/skills/:name", PanelController, :skill
      get "/skills/:category/:name", PanelController, :skill
      get "/site", PanelController, :site
      get "/site/published", PanelController, :published
      get "/image-models", PanelController, :image_models
      get "/voice-models", PanelController, :voice_models
      get "/music/:token", PanelController, :music
      post "/music/:token/pay", PanelController, :music_pay
      post "/music/:token/cancel", PanelController, :music_cancel
      post "/files/:kind", PanelController, :save_file
      post "/skills/:name", PanelController, :save_skill
      post "/skills/:category/:name", PanelController, :save_skill
      post "/settings", PanelController, :settings
      post "/delete", PanelController, :delete
      get "/groups", PanelController, :groups
      post "/groups/:chat_id", PanelController, :group
      post "/group-privacy", PanelController, :group_privacy
      get "/storage", PanelController, :storage
      post "/storage/delete", PanelController, :storage_delete
      post "/storage/send", PanelController, :storage_send
      post "/new-chat", PanelController, :new_chat
    end
  end

  # Telegram pushes webhook-mode bots' updates here. No pipeline: no session,
  # no content negotiation; the controller checks the bot's own secret header
  # (docs/superpowers/specs/2026-10-20-telegram-webhook-relay-design.md).
  scope "/telegram", DruzhokWebWeb do
    post "/webhook/:bot", TelegramWebhookController, :receive
  end
end
