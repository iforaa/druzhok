# Druzhok

Multi-tenant Hermes bot hosting. Elixir/Phoenix orchestrator (umbrella at the repo root) runs
one **systemd unit + Linux user per bot** on the KZ server; all LLM traffic goes
through Druzhok's OpenAI-compatible proxy (forwarding to ruoc-gateway, metering). No Docker.
New bot users get uids from 300000-499999 (`druzhok-ctl create`; older bots keep theirs below 1000). Bot ids past 999
get webhook port `20000 + rem(id, 1000)` and only in their own netns (`Telegram.Webhook.port/1`, `running_port/1`).

## Commits

Always use `/my-commit` for committing changes.

## Critical Rules

- **Never wipe a bot's data dir** (`/data/tenants/<name>`) — it holds memory/identity. Only the lifecycle controller may, carrying out a `BotManager.delete/1` request, and only on explicit user request.
- **Bot lifecycle is requests + one controller** (`Druzhok.Lifecycle`, spec `docs/superpowers/specs/2026-10-20-sleep-wake-design.md`).
  `BotManager.start/restart/stop/delete` only write the row (`active`, `start_seq`, `stop_seq`, `delete_requested`);
  one `Lifecycle.Bot` per bot in druzhok.service starts/stops/sleeps/wakes/deletes it. From `druzhok-run.sh` pass
  `wait: true` to get the outcome (`{:ok, _}` / `{:error, reason}` / `{:error, :timeout}`). An active bot whose unit
  is down is started again (backoff 10 s → 15 min), so `druzhok-ctl stop` does not last: stop through
  `BotManager.stop`. Sleep is on by default (`sleep_enabled`, opt out with `ops/druzhok set <bot> sleep_enabled=false`): a webhook bot idle for `sleep_idle_minutes`
  (Settings, default 30) is stopped and woken by its next queued update that it would answer
  (`Telegram.Addressed`: group chatter a mention-only bot skips waits, and is delivered on the next wake),
  or 3 min before its next cron run.
- **Bot starts pass one gate** (`Druzhok.Lifecycle.StartGate`): a wake, or a start of an active bot whose unit is down,
  takes a start permit held until READY (one at a time; in queue mode up to Settings `start_concurrency`, default 1, max 4)
  and, under a short admission lock, needs `MemAvailable` ≥ Settings `start_min_free_mb` (default 900;
  unreadable `/proc/meminfo` passes). Busy is not a failure: no backoff, the next tick retries, a sleeping bot stays asleep and
  its updates stay held (they expire at 24 h; a warning is logged after 1 h of waiting for memory). Not gated: restart of a
  running unit, stop, delete, sleep, `druzhok-ctl`, systemd's `Restart=always`.
- **More CPU until READY** (`Druzhok.CpuBoost`, Settings `start_cpu_boost`: `on` or a comma list of bot names, else off; gvisor bots only):
  the env file gets `BOT_START_CPU_BOOST="200"` and `druzhok-ctl create` the drop-in `cpu-boost.conf`: `cpu-boost` (`ExecStartPre=-+`) writes
  the raised quota into the unit's own cgroup `cpu.max` (a leftover raise is put back first) unless another `hermes@*` unit is starting
  (one waiting in `auto-restart` does not count; at most one start above its quota),
  `cpu-restore` (`ExecStartPost=+`, fails the start rather than leave it raised) puts it back after READY. Nothing is persisted: the cgroup
  lives for one start, so a failed start, crash or timeout ends at the unit's `CPUQuota`, and a daemon-reload writes it back too.
  Switched off, the drop-in stays while a gvisor unit is up (its cpu-restore must run) and goes with `zz-gvisor.conf`.
  A change reaches a bot at its next start; nothing restarts for it.
- **Queue mode** (Settings `bot_slots`, unset = off and everything above holds as written): at most `bot_slots` bots hold a slot
  (row active, not deleting, not sleeping, counted together with live `hermes@*` units). One `Lifecycle.Scheduler` keeps a line
  computed from live data (oldest waking update, due reminder, or first seen) and grants wakes from its head (on its 2 s tick, brought
forward by `Scheduler.hurry/0` when the webhook stores a waking update for a sleeping bot: no sooner than 200 ms after the last pass, a full tick after a dropped grant), up to
  `start_concurrency` in flight, each counted again (with the row write that makes it a holder) under StartGate's admission lock; asleep controllers never wake on their own and stop reading their unit every 30 s (a once-a-minute sweep catches hand
  starts). `BotManager.start` of a stopped bot writes `sleeping` too, so it waits in the line. When the line waits and slots are full,
  one awake bot is switched out (`switch_action`): quiet after 60 s, else at the end of its `slice_minutes` (5, +3 while chatting);
  deliveries held, drained (nothing acked in 10 s, no turn, one process, no proxy call open, `Druzhok.Inflight`), stopped; after
  30 min of drain it is stopped anyway and the last chat is told. `StartGate`'s memory check is skipped. `max_bots` and
  `min_free_disk_mb` refuse creation (operator exempt). Every bot gets `HERMES_CRON_ONESHOT_LATE_S=86400`.
- **Never set HTTP_PROXY/HTTPS_PROXY for bots** — breaks multipart uploads.
- **Bot users have no internet**: `ops/nftables-druzhok.nft` allows only the proxy, DNS (`bot-dns`, `api.telegram.org` only) and Telegram's CIDRs. Anything a bot needs from the web goes through the proxy (search, `/v2/scrape`).
- **A bot may have its own network** (`instances.net_isolated`, `Druzhok.BotNet`, gVisor phase 1): netns `/run/netns/<name>`, veth `vb<id>`,
  address `10.78.<id div 256>.<id rem 256>/32` (its identity), gateway `10.77.0.1` on the dummy `druzhok0` (and, scope link, on each
  `vb<id>`, so the host's ARP to a bot never names a host address) where druzhok (`PHX_BIND_ALL=1`,
  0.0.0.0:4000) and `bot-dns.service` answer (dnsmasq from `dnsmasq-base`, `ops/bot-net/bot-dns.conf` at `/usr/local/share/bot-net/`, system user
  `cleo-dns` (never nobody, gVisor's sandbox uid, nor a `bot-*` name, which `druzhok-ctl` would put in `bot_uids`): `api.telegram.org` alone forwarded to resolved's `127.0.0.53`, its subdomains NXDOMAIN, every
  other name REFUSED, no CHAOS answers, no query log; resolved's stubs stay druzhok's own, which needs every name, and are not in `resolvers4`;
  `bot_in` drops an isolated bot's DNS over 50 packets/s, burst 100; a host-netns bot is not metered). `BOT_NET_ADDR` in the env file makes `druzhok-ctl` write the drop-in
  `hermes@<name>.service.d/netns.conf` (`Requires=bot-netns@<name>`, `NetworkNamespacePath=`) and run `exec` in the netns; `bot-netns@` stays up across
  stops and sleeps. The switch is stored only (`ops/druzhok set <bot> net_isolated=true`: no restart, no wake): restart the bot when idle.
  What must match the running bot reads `started_net_isolated` (the relay posts to `<addr>:<port>` without `ListenerOwner`; `DocsAuth` knows the bot
  by its address). From inside, chains `bot_in`/`bot_fwd` let through only `10.77.0.1` 4000 and 53, and Telegram 443 (masqueraded); `host_input`
  allows the same two from `vb*`. `proxy_url()` is `http://10.77.0.1:4000/v1` for every bot under systemd. Every bot binds
  `/usr/local/share/bot-net/resolv.conf` (nameserver 10.77.0.1) as its stub-resolv.conf. Load `inet druzhok` only with `sudo druzhok-ctl nft-reload`
  (the table and its saved members in one `nft -f`, then the counts checked; never `nft -f druzhok.nft` alone, which empties the sets: open egress);
  a new version goes to `/etc/nftables.d/druzhok.nft.new` and `sudo druzhok-ctl nft-reload --confirm-timer`, then `sudo nft-apply-confirm confirm inet druzhok`
  within 5 minutes (the rollback puts the old table back with the members of that moment). `ops/smoke.sh` checks an isolated bot from inside.
- **A bot may run on its own minimal root** (`instances.root_image`, a date `YYYYMMDD`, `Druzhok.BotRoot`, gVisor phase 2): `/data/opt/root-<date>`,
  built by `sudo ops/build-root` (debootstrap noble minbase + an allowlist, no python3/LibreOffice/systemd/sudo/curl, self-checked, a new dir per
  day; pango and harfbuzz for WeasyPrint, and the site fonts: 21 Cyrillic Google Fonts families, `FONT_FAMILIES`, fetched by the host at
  one google/fonts commit, sha256 per file, into `/usr/share/fonts/truetype/cleo` with their OFL.txt; `--prune` removes images no row names in `root_image`/`started_root_image`, no process runs on, keeping the newest). Only on a
  `net_isolated` bot: druzhok refuses the save and the start, `druzhok-ctl` refuses `BOT_ROOT` without `BOT_NET_ADDR`. `BOT_ROOT` in the env file
  makes `druzhok-ctl` write the drop-in `root.conf` from `root_props` (`RootDirectory=`, an `InaccessiblePaths=` reset, binds of
  `/var/lib/bot-root/<name>/{passwd,group}` (root, nobody, the bot with shell bash), the soffice shim at `soffice`/`libreoffice`,
  `/usr/local/lib/bot-tools`, tmpfs on `/sys/block` and `/sys/devices/virtual/block`); `exec` passes the same lines and drops the host masks. Every
  mount target in root mode is under `/data`, `/proc`, `/sys`, `/run`, `/var` or a mount point the image has: systemd makes a missing one in the
  shared image. Unset, both go (and at destroy). Stored only (`ops/druzhok set <bot> root_image=<date>`, `root_image=` for none): restart when
  idle; rollback = the previous date or none. What runs reads `started_root_image`. HostUpdates warns when the newest image is over 14 days old:
  build, then roll one bot at a time. The image's `/opt/hermes` links to `/data/opt/hermes`, which update-hermes flips (the host's `/opt/hermes`
  links there too). Nothing a bot can read names druzhok: config comments (`sync_config` drops the old ones), the locale marker, the shim,
  panel-save, tenant-fs temp names, the fork; `ops/smoke.sh` checks a root bot. Hermes trees under `/data/opt` from before 0.23.1-6 name it, so
  they are removed before a bot gets a root. Env: `HERMES_GROUP_CHATS`/`HERMES_SITES_ENABLED` (read by the fork from 0.23.1-6; the old
  `DRUZHOK_*` names are no longer written).
- **A bot may run in its own gVisor sandbox** (`instances.runtime` = `gvisor`, `Druzhok.BotSandbox`, gVisor phase 3; default `native`, unchanged):
  runsc **release-20261123.2** (`ops/install-runsc`: `https://storage.googleapis.com/gvisor/releases/release/20261123.2/x86_64/gvisor.tar.bz2`,
  sha512 pinned there and checked against the published one) at `/usr/local/lib/runsc/runsc`, platform systrap, `--network=sandbox`, `--host-uds=open`,
  state `/run/runsc`. Needs `root_image` (an image with `tini`, `sudo druzhok-ctl root-check <date>`) and `net_isolated`: `ops/druzhok set`
  refuses `runtime=gvisor`, and a new `root_image` on a gvisor bot, unless root-check passes. `BOT_RUNTIME="gvisor"` in the env file makes
  `druzhok-ctl` write `zz-gvisor.conf` instead of `root.conf` (`+` ExecStartPre `sandbox-pre`, ExecStart `sandbox-run`, ExecStopPost
  `sandbox-post`, and a reset of every mount, namespace and filter setting of the base unit: systemd 255 applies mounts to `+` commands too);
  a gvisor bot with `hermes-new.conf` is refused. Those root helpers get the bot's env file in their environment, so `druzhok-ctl create`
  refuses any key a loader, shell or interpreter acts on at startup (`LD_*`, `BASH_*`, `PATH`, `PYTHON*`, …) and the script pins its own PATH. `sandbox-run` takes `/run/bot-sandbox/<name>.lock` (fd 9, inherited by
  runsc: held exclusively for the sandbox's life), writes `/run/bot-sandbox/<name>/config.json` (root 0700: secrets) from its own env (systemd's keys
  dropped, PATH = the tree's) with `tini -- <tree>/.venv/bin/hermes gateway run` as PID 1 (`<tree>` = `/var/lib/bot-root/<name>/hermes-tree`,
  update-hermes's, else `/opt/hermes`), hostname `bot`, tmpfs at `/data` `/run` `/var/backups` before the binds. runsc makes every missing
  mount target on the root's host dir before the sandbox starts, so the root is never the shared image: `sandbox-run` mounts a per-start
  overlay (in its own mount namespace: each Exec line has one, `PrivateMounts=yes`, so it ends with the sandbox) at `/run/bot-sandbox/<name>/rootfs` (lower = the image, upper and work on a 64m tmpfs `/run/bot-sandbox/<name>/ovl`), the
  bundle's root is that (writable), and every cleanup unmounts both before it removes the dir (never across a mount; `build-root --prune`
  keeps an image an overlay is on), only the notify socket file, and `linux.cgroupsPath` = the unit's own cgroup: runsc finds it made,
  keeps everything in it (MemoryMax bounds sentry, gofer and bot) and reports its `memory.max` as the bot's MemTotal. runsc strips the netns's
  addresses: `netns-addr` puts them back before and after every sandbox. A host job on any bot's files takes that lock shared (`host_access`;
  native bots too, as any wake may be a first sandbox): got it = no sandbox, work natively as before; refused and `runsc state` running =
  through `runsc exec` (the bundle's identity and env); else wait 60 s and fail. So `druzhok-ctl exec` (panel, pairing, smoke), `druzhok-ctl db-copy` (backups, update-hermes's snapshot: the
  copy is made inside with `/usr/local/lib/bot-tools/sqlite-copy.py` on the venv's python into `/data/sandbox-stage/<name>`, seen as
  `/var/backups/self`) and `procs` (`runsc ps` minus tini) never open a sandboxed bot's SQLite from the host. tenant-fs is unchanged (the
  tenant mount is `share=shared`). Hermes gets `HERMES_ALLOW_WAL_ON_SANDBOX_FS=1` (fork 0.23.1-7) and `agent.agent_cache.memory_high_mb: 520`
  (its cgroup tree is empty inside). Stored only: restart when idle; rollback = `runtime=native`. What runs reads `started_runtime`.
  Known leaks kept: host disk size in `df`, the panel URL. `ops/smoke.sh` checks a gvisor bot from inside.
  New bots: `NEW_BOT_ISOLATION=gvisor` in druzhok.env (`Druzhok.NewBotIsolation`, unset = native, dev/test; any other value
  stops the boot) makes `BotManager.create` give the row `net_isolated`, the newest `/data/opt/root-<date>` and `gvisor` after
  root-check passes; with no image or a failed check creation is refused before ruoc (no account, no invite spent), the operator
  is told (hourly at most), never a native bot.
- **A bot sees only its own dir** (`ops/hermes@.service`, spec `docs/superpowers/specs/2026-11-27-bot-sandbox-visibility-design.md`):
  under `/data` only `tenants/<name>` and `opt`; `/run`, `/var`, the cgroup tree, `/etc/druzhok`, `/etc/caddy`, `/etc/systemd`,
  `/usr/local/sbin` are hidden. `ops/smoke.sh` checks it. A process that runs as a bot's uid is visible to that bot, and through
  `/proc/<pid>/root` so is its filesystem, so it must be one of: inside the unit's sandbox (the unit, `druzhok-ctl exec`);
  non-dumpable with the uid dropped before it opens anything (`sqlite-copy`); or keeping root as its real uid (`tenant-fs`).
  A new host path hermes needs goes into the unit as a bind, never by dropping a hiding line.
- **One Telegram poller per token.** Stop a bot on the old host before starting it elsewhere.
- Hermes source is the fork `github.com/iforaa/druzhok-hermes` (local clone `hermes-agent/`, remote `origin`; nousresearch is remote `upstream`). Updates go through the `update-hermes` skill.
- Tenants get hermes's *user* slash tier (`/start /new /stop /voice /compress` — `/compact` is its alias — plus `/help /whoami`); the operator
  (Settings `operator_telegram_id` / `OPERATOR_TELEGRAM_ID`) is admin on every bot. Enforced via upstream
  `platforms.telegram.extra` keys written by `Runtime.Hermes.sync_config/2` on each start — no fork patch.
- **Telegram delivery is per bot** (`instances.telegram_mode`): `polling` (hermes long-polls) or `webhook`
  (Telegram → `POST /telegram/webhook/<bot>` → `telegram_updates` queue → `Druzhok.Telegram.Relay` →
  hermes's PTB server on `127.0.0.1:20000+id`). New bots start in webhook mode when a public host is set (`PHX_HOST`; `BotManager.create`). The registered URL's host is
  `BOT_WEBHOOK_HOST` when set in druzhok.env (`hooks.oldey.dev`, a Caddy block passing only `/telegram/webhook/*`; a bot can read its URL
  back), else `PHX_HOST`; bots take a change at their next start. The panel stays on `PHX_HOST`. Switch with
  `sudo ops/druzhok-run.sh 'IO.inspect(Druzhok.Telegram.Webhook.set_mode("<bot>", "webhook"))'` then
  `BotManager.restart`; leaving webhook mode is refused while rows are queued (`force: true` drops them).
  Only a bot's own uid may answer druzhok from its port (nft `bot_webhook` `uid . port`, written by
  `druzhok-ctl`), and the relay checks the listener's uid before every delivery (a bot started in its own netns is posted to on
  its own address, with no check: nothing else can bind it). No systemd bind lock:
  this box's systemd lacks BPF_FRAMEWORK, so `SocketBindAllow/Deny` are silently ignored.
  Every controller stop pauses the bot's relay first and waits out a delivery in flight; a successful start lifts
  every pause but `wrong_owner`. The relay holds updates for a bot that is stopped or asleep. Spec:
  `docs/superpowers/specs/2026-10-20-telegram-webhook-relay-design.md`.
- **Groups are approved per bot** (`Druzhok.GroupChats`, table `group_chats`, release spec PR M). `TelegramWebhookController` asks `GroupChats.gate/3` before `Inbox.enqueue`,
  for every update that carries a chat: an unapproved or blocked group gets a 200 with nothing stored, no wake and no spend, the owner's own messages included. The first update makes a
  `pending` row and a plain note to the owner (`Druzhok.Cabinet`); only the panel decides (`POST /app/api/groups/:chat_id`, init data under 10 min). `HERMES_GROUP_CHATS` carries the approved ids to
  hermes, empty on a polling bot. Approving restarts an awake bot at once (the one panel save that does); a sleeping bot needs nothing; block or remove holds at once in the gate, drops what
  that chat had queued, and reaches the env through the `settings_seq` quiet restart. Tools in a group: `group_toolsets` = web, plus `image_gen` and `group_media: [image]` when «Картинки в группах»
  (`instances.group_images_enabled`, default on, panel Настройки) and `image_gen_enabled` are both on (`Voice.group_images?/1`, which also picks the group rule of the bot's prompt; else no `group_media` key):
  the fork then sends that turn's own generated pictures and lets the bot see photos posted there; no `vision` tool, no other media.
  Redraws use only current-run `ref:` values in «Фото N» labels, issued for attached or replied-to photos and usable for refinements while that run is working; without a current label, ask for a reply to the photo and a bot mention. Limits, counted on what would be answered (`group_rate_events`, so they
  survive a restart and a sleep): Settings `group_rate_user_per_min` (5) and `group_rate_chat_per_hour` (30); over them the update is acknowledged and not stored, with one notice an hour per chat.
  `group_shared_memory` is forced off whatever the column says.
  **Polls** (fork tool `telegram_poll`, Telegram turns only: `Voice.product_rules/1` names it, `app_rules` not): votes
  (`poll`, `poll_answer` updates: `GroupChats.vote?/1`) pass the gate before any chat is looked for (`voter_chat` is who voted, never a group row
  or an owner note), are stored `wakes: false` and never wake (`Addressed`), wait 7 days like chatter but are not chatter (`drop_chatter` keeps
  them), and are capped per bot at the newest 2000 (`vote_cap`); hermes keeps them in its poll store and ignores unknown poll ids. A poll a person
  posts is a message (`message.poll`, in `@answered_payloads`), gated and rate-limited like text.
  **Privacy mode** (`Telegram.GroupPrivacy`): new managed bots get it off at provisioning (Bot API 10.5 `setMySettings`,
  `can_read_all_group_messages: true`), so the group name (`trigger_name`) works without an @mention and no admin is needed. Telegram
  holds the value, no column: `getMe` reads it, the panel switches it (`POST /app/api/group-privacy {"on": bool}`, init data under 10 min).
  A change applies at once, in groups the bot is already in too. With it off, an approved group's unaddressed chatter is stored with
  `wakes: false`: it never wakes the bot or puts it in the queue's line (`Inbox.next_waking`/`oldest_waking` read only `wakes` rows; it is
  delivered on the next real wake or expires at 7 days, the newest 500 pending per chat kept, older ones `chatter_cap`), and `Lifecycle.Idle` counts only `wakes` rows, so it never keeps a bot awake or puts off a quiet restart.
  **Group reading** (`Druzhok.GroupReading`, Settings `group_reading`: `on`, or a comma list of bot names, anything else off; off is all of the above
  exactly). On: the bot sees a whole approved group as context and answers only when called, like standard Hermes: env `HERMES_GROUP_LIMITS=off`
  (the fork then ignores `group_toolsets`/`group_media`, still written for a switch back: every tool, memory, file and session search in groups),
  `TELEGRAM_OBSERVE_UNMENTIONED_GROUP_MESSAGES=true`, `TELEGRAM_GROUP_ALLOWED_CHATS` = `HERMES_GROUP_CHATS`, `TELEGRAM_REQUIRE_MENTION=true` and
  `TELEGRAM_FREE_RESPONSE_CHATS=""` («на всё» and free-response chats no longer apply to groups); `group_user_allowed_commands` lose `new`/`stop`;
  `Addressed.wakes?` wakes on a group message only when addressed (an addressed command too, which then counts in the rate limits); the prompt's
  group rule, the help (`group-reading` markers) and the panel (no «В группах»/«Картинки в группах», `bot.settings.group_reading`) follow.
  Hermes reads env at start, so wakes and rate limits judge an awake bot by `instances.started_group_reading` (written from the env it started
  with) and an asleep or stopped one by the live setting. `ops/druzhok settings set group_reading=…` applies a change at once
  (`GroupReading.apply_change/2`): `settings_seq` bumped for every bot whose mode differs from its started one (quiet restart), and a bot going
  on → off has its pending chatter (`wakes: false` rows other than votes) dropped (`mode_switch`), which an off-mode bot answering everything would otherwise answer.
  Rollback: `group_reading=` (empty). Older bots that still have privacy mode on: `sudo ops/druzhok group-privacy-off` (dry run), then `--apply`.
- `hermes-agent/` is a separate, gitignored git repo (the hermes fork clone) — never `git add` it into druzhok.

## Layout

```
apps/druzhok/      core: BotManager, Host (Systemd|Process), Runtime.Hermes, ManagerBot, Lifecycle, CLI
apps/druzhok_web/  Phoenix, no UI: LLM proxy (LlmProxyController), Telegram webhook, /internal/fetch, site uploads
ops/               druzhok-ctl, hermes@.service, nftables, Caddyfile, bootstrap.sh, smoke.sh
hermes-agent/      gitignored clone of the hermes fork (see update-hermes skill)
(workspace seed: config.yaml comes from Runtime.Hermes.workspace_files/1; SOUL.md from Runtime.Hermes.Voice.sync_soul/2; no AGENTS.md;
 locales/{ru,en}.yaml, druzhok's wording for hermes's fixed replies, from Runtime.Hermes.Locale, sources priv/hermes_locale)
docs/superpowers/specs|plans  design docs (see 2026-08-23-systemd-host-*)
```

`Druzhok.Host` is the process backend: `Host.Systemd` in prod (shells out to `sudo druzhok-ctl`), `Host.Process` in dev/test (spawns `hermes gateway run` as a port; `HERMES_BIN` env or `config :druzhok, :hermes_bin`). Selected by `DRUZHOK_HOST=systemd`.

Prod env (MIX_ENV, DATABASE_PATH, DRUZHOK_HOST, HEX/MIX homes, SECRET_KEY_BASE, PHX_HOST) lives only in `/etc/druzhok/druzhok.env`; `druzhok.service`, `ops/druzhok-run.sh` and `ops/smoke.sh` all source it. One-off prod `mix run` must go through `sudo ops/druzhok-run.sh '<expr>'` (as user `druzhok`, with druzhok.env).

## Proxy endpoints (all require `Authorization: Bearer <tenant_key>`)

Chat, search, transcription and image generation go to **ruoc-gateway** (`Druzhok.Ruoc`, `LlmProxy.Ruoc`),
one ruoc account per bot (`instances.ruoc_account_id` / `ruoc_api_key`); the balance there is
the only spending limit (402 when empty, 429 `usage_limit_reached` when a windowed plan's window is spent). Druzhok records tokens and previews only, `cost_cents`
is 0 on those rows. A bot without a ruoc key gets 503 from `LlmAuth`. A 402 or a 429 `usage_limit_reached` (plan limit reached;
any other 429 is relayed) on chat is answered as a normal 200 completion carrying `LlmProxy.BalanceNotice` in the bot's
language, because hermes's own 402 text tells tenants to add provider credits and switch `/model`, and it retries a 429;
hermes's auxiliary calls (`LlmProxy.AuxShapes`: no tools, and no system message or a known aux
prompt) keep the real error. Search, fetch, image generation/edits and transcription answer that 429 as a 402 with the notice. What a bot is told about itself (SOUL.md, `agent.system_prompt`
product rules, the Russian Telegram hint) is `Runtime.Hermes.Voice`, spec
`docs/superpowers/specs/2026-10-25-bot-voice-design.md`. What hermes itself prints (menu `/new /stop`, `/start`
greeting, failures; locale overlay + fork flag `display.end_user_mode`) is `Runtime.Hermes.Locale`, spec
`docs/superpowers/specs/2026-10-26-tenant-chat-surface-design.md`.
Spec: `docs/superpowers/specs/2026-09-05-ruoc-gateway-migration-design.md`.

| Endpoint | Upstream |
|---|---|
| `POST /v1/chat/completions` | ruoc-gateway `/v1/chat/completions` |
| `POST /v1/audio/transcriptions` | ruoc-gateway `/v1/transcribe` (base64 wav/mp3/ogg) |
| `POST /v2/search` | ruoc-gateway `/v1/search` (Tavily), Firecrawl-shaped reply |
| `POST /v2/scrape` | ruoc-gateway `/v1/fetch`, which routes back to druzhok `POST /internal/fetch` (shared secret `fetch_secret` / `FETCH_SECRET`); `Druzhok.Fetch` reads the page (SSRF policy, 5 MiB, 30 s) and the Python worker (`apps/druzhok/priv/fetch-worker`, venv `/opt/druzhok-fetch`, root's) turns it into markdown. Under systemd every page runs in its own unit `cleo-fetch-<id>` through `sudo -n /usr/local/lib/druzhok/fetch-extract <id>` (`ops/fetch-extract`, root's: user `cleo-fetch`, no network and no socket (`socket`, `socketpair` denied by seccomp: systemd-run 255 refuses `RestrictAddressFamilies=none`), only a 16M tmpfs `/tmp` `/var/tmp` writable, `/dev/shm` masked, `/data` and `/etc/druzhok` hidden, 400M, 45 s; root's copy `/usr/local/lib/druzhok/fetch-worker.py`, never druzhok's tree); `Fetch.Worker` frames the request itself, refuses a reply over 4 MiB, and ends every call with close, then `fetch-extract --stop <id>` before the next page (a failed stop: `worker_down` for 60 s). Never a fallback to the unsandboxed worker: `FETCH_WORKER_BIN` only switches reading on there. `sudo fetch-extract --self-check` prints the limits (`ops/smoke.sh`). Dev/test: the long-lived Python as before. Priced per page in ruoc (`ruocd fetch setup -rub 0`, free at launch) |
| `GET /v1/images/models` | ruoc-gateway `/v1/images/models`, with the bot's own ruoc key; JSON passed through unchanged, including `edits` and any optional reference-limit metadata; no plan admission or error-status remapping |
| `POST /v1/images/generations` | ruoc-gateway `/v1/images` (per-image price, model = `instances.image_gen_model`, nil = ruoc default, `size` passed on; catalogue from `GET /v1/images/models` via `Druzhok.Ruoc.image_models/0`) |
| `POST /v1/images/edits` | ruoc-gateway `/v1/images` with the pictures as `images` data URIs (multipart `image`/`image[]`, order kept, `size` passed on, mask refused). Model = `instances.image_gen_model` if its catalogue entry (`GET /v1/images/models`, bot's key) has `edits`, else the first model that does, so an edit can be charged at a different model than the one picked in 🎨; catalogue unreadable = the bot's model as is, ruoc refuses a non-editing one. Hermes calls this when `image_generate` gets a reference picture |
| `POST /v1/embeddings` | ruoc-gateway `/v1/embeddings` (kind `embedding`, per 1M input tokens, free at launch), computed upstream by ruoc. Bots send entry `ruoc-embed-gemini` (`Runtime.Hermes` `@embedding_model`/`@embedding_dim`, google/gemini-embedding-001 3072-d via OpenRouter, since 2026-10-22; `ruoc-embed-e5-large` before, whose one provider hung). ruoc hedges batches of ≤8 texts (`EMBED_HEDGE_AFTER` 2.5 s, `EMBED_ATTEMPT_TIMEOUT` 5 s). Changing the model = new ruoc entry + `@embedding_model`/`@embedding_dim` + `druzhok-ctl exec <bot> mnemosyne reindex --yes` per bot; a dimension mismatch makes Mnemosyne fall back to keyword recall, never corrupts. `MNEMOSYNE_DATA_DIR` must be `<tenant>/mnemosyne/data` (the plugin hardcodes that path, the CLI follows the variable). Used by the Mnemosyne memory provider (`instances.memory_provider`); spec `docs/superpowers/specs/2026-09-06-mnemosyne-memory-design.md`, eval `ops/embed-eval`. Mnemosyne 4 refuses a credentialed embedding call that is not https, so run `ops/patch-mnemosyne.py <install>` after every `uv sync` of a hermes install (`ops/smoke.sh` checks it); the same run makes Mnemosyne import fastembed (onnxruntime, tokenizers: ~56 MB a bot, never used in API mode) only on first use, all or nothing, and `--verify`, which fails only without the https patch, prints `lazy fastembed: yes|no` (deploy expects `yes`); it also makes `mnemosyne/__init__.py` ask `find_spec("mcp")` instead of importing the whole mcp SDK (~17 MB a bot; `lazy mcp: yes|no`, deploy expects `yes`). It also makes `mnemosyne_hermes`'s `register()` skip its tool loop when called by Hermes's memory collector (the agent gets those tools from the memory manager; registering them bumped the tool registry and rebuilt the cached agent on every message), and `--verify` loads the provider twice with the tree's python in a throwaway home: `provider tools once: yes|no`, never a failure, deploy expects `yes`. Patch 5 reads the embedding key per call (`_key()`: the import-time key in a one-bot process or without Hermes, the bound profile's `MNEMOSYNE_EMBEDDING_API_KEY`/`OPENAI_API_KEY` under multiplexing, `""` with none bound, never the host's) and keys the query cache by a hash of it; patch 1's line keeps the process key on purpose (same answer for every bot); `--verify` prints `scoped key: yes|no` from a run in a throwaway home, never a failure, deploy expects `yes`. Patch 6 stores Hermes's gateway session key with `main` as its profile part (`_fork_chat_key`: `agent:<bot>:…` → `agent:main:…`, at init and on a session switch), so a chat's session-scope memories stay found when a bot moves between a one-bot process and a multiplexed one; written with patch 4 in one write; holds only while Mnemosyne's `profile_isolation` stays off (never set it); `--verify` prints `chat key: yes|no` from the text, never a failure, deploy expects `yes`. CleoHub's tools reach hermes through the fork's `cleohub` plugin (plain JSON-RPC to `POST /mcp/cleohub`, toolset `cleohub`, in `plugins.enabled`), never `mcp_servers`: `sync_config` removes the old `mcp_servers.cleohub` entry on every start. A `mnemosyne/data/config.yaml` now outranks these env vars: a bot must not have one. `MNEMOSYNE_LEXICAL_GATE_MIN=0` lets `mnemosyne_recall` find Russian paraphrases by meaning; automatic context still needs shared words, so `Voice.product_rules/1` tells a Mnemosyne bot to call the tool |
| `PUT`, `DELETE /v2/sites/:site` | ruoc-gateway `/v1/sites/:site` under the bot's `ruoc_api_key` (`SitesController`). Body is a gzip tar, read a chunk at a time and cut at 60 MiB, the gateway's limit; the gateway's status and JSON pass through, plus 403 `sites_off` and 502 `gateway_unavailable`. Own Finch pool of 8 (`Druzhok.UploadFinch`). A gateway refusal sent before it read a body over about 256 KB can surface as 502, since Mint cannot read a reply mid-upload |
| `POST /v1/audio/speech` | ruoc-gateway audio jobs under the bot's key (`LlmProxy.Ruoc.speech`, voice-music spec `docs/superpowers/specs/2026-11-30-voice-music-design.md`): `/v1/audio/quote` → `POST /v1/audio` with `max_kopecks` = the quote (a 409 `price_changed` re-quotes once inside) → `GET /v1/videos/{id}` every 1 s up to 90 s → `content/0`, mp3 back (hermes repairs mp3 written to `.ogg`). Model/voice = the bot's `tts_model`/`tts_voice` → Settings `tts_default_model`/`tts_default_voice` → the catalogue's first speech entry and its `default_voice` (`Druzhok.Speech.pair/2`; no catalogue: the stored pair, no speed/style); hermes's `model`/`voice` are ignored, `instructions` → `style` and `speed` (clamped) only where the model has them; over `max_chars` the style goes, then the text is cut at sentences into sequential jobs and the bytes joined. `Druzhok.Speech.Jobs` keeps each request's pieces 15 min under `x-idempotency-key` (else a hash of the body) with one lock per key, so hermes's SDK retries resume and never submit twice; every error after a submit carries `x-should-retry: false`. Before a submit a spent window is 402 + notice, as transcription. Usage row `tts`, chars in `prompt_tokens`. The OpenAI path and `TtsGate` are gone; `openai_api_key` is unused |
| `POST /v2/docs/convert` | none: druzhok's own LibreOffice (`Druzhok.Docs`, below). **No key needed**: the bot is the uid owning the client socket, or the bot whose address it comes from (own netns) |

Document conversion (`Druzhok.Docs`, `DocsController`, step 2 of the office documents work): bots run `soffice`/`libreoffice`, which is
`ops/soffice-shim` (Python stdlib, `/usr/local/bin`, ahead of `/usr/bin` on a bot's PATH); it posts each file to `POST /v2/docs/convert`
(multipart `file`, `to` ∈ pdf docx xlsx pptx odt ods odp csv, optional `filter` from `Docs.filters/0`, filter options dropped) and writes `<outdir>/<name>.<to>`.
File ≤ 20 MiB (body read by the controller after auth: the endpoint's parser skips this path), extensions doc docx odt rtf txt html xls xlsx
ods csv ppt pptx odp, never PDF. Errors `{"error","message"}` (Russian): 400 `bad_request`, 401/403 (`Plugs.DocsAuth`), 413 `too_large`,
415 `unsupported_type`, 422 `convert_failed`, 429 `busy`, 503 `low_memory`/`unavailable`, 504 `timeout`. Auth: a peer in 10.78/16 is the bot started in its own
netns at that address (`BotNet.instance_for_addr`); otherwise `Druzhok.PeerUid` finds
the ESTABLISHED `/proc/net/tcp{,6}` row from the peer's address:port to druzhok's, its uid's name must be `bot-<name>` of a row not being
deleted (Caddy, druzhok, root: 403); a tenant key works too; under `Host.Process` the header `x-druzhok-docs-bot` (config
`:docs_dev_bot_header`, dev/test only). `Docs.Queue`: one job for the box, 4 waiting, one per bot (else 429; a bot's new request replaces its own waiting one), then `MemAvailable` ≥
Settings `docs_min_free_mb` (900). The request counts in `Druzhok.Inflight`. A job is `/var/lib/cleo-docs/jobs/<32 random>/{in/input.<ext>,out/}`;
`sudo -n /usr/local/lib/druzhok/docs-convert <job> <to> [filter]` (`ops/docs-convert`, root's, the same allowlists, checked by `docs_test`)
chowns it to `cleo-docs` and runs `/usr/lib/libreoffice/program/soffice` in a transient unit in `system-hermes.slice`: `PrivateNetwork`, `ProtectSystem=strict`,
only the job dir writable, `/data` and `/etc/druzhok` inaccessible, `MemoryMax=700M`, no swap, `TasksMax=64`, `LimitFSIZE=200M`, 80 s
(`RuntimeMaxSec=90`), fresh profile in the job dir. Druzhok reads only a plain `out/input.<to>` (never a link) and always deletes the job
dir; a request that dies mid-job has its unit stopped (`docs-convert --stop`, unit `cleo-docs-<id>`) before the next starts;
leftovers are swept once per boot of druzhok.service (not in one-off BEAMs). Logged per job: bot, input ext, target, bytes, ms, result (no names, no content).
Dev: `Docs.Runner.Local` uses the developer's soffice. `ops/smoke.sh` converts a Cyrillic .docx from the bot's uid.

Voice and music (`Druzhok.Speech`, `Druzhok.Music`, spec `docs/superpowers/specs/2026-11-30-voice-music-design.md`): `Druzhok.Ruoc.audio_models/0` reads ruoc's `GET /v1/audio/models` (catalogue key,
10 min, the last good list kept on error); druzhok stores no price, every amount shown is computed from it. The owner picks the voice in the panel
(Настройки → «Голос», `GET /app/api/voice-models`, saved as `tts_model` + `tts_voice` together through `POST /app/api/settings`, live: no restart;
`ops/druzhok set <bot> tts_model=… tts_voice=…` works too, checked against the catalogue). The page's CSP has `media-src https://dl.oldey.dev` for samples.
Music: CleoHub tools `cleohub_music_models` and `cleohub_make_music` (not in groups). A call normalizes the request (model → Settings
`music_default_model`, else ruoc's first; a timed model's `default_seconds`; wav/flac ≤ 240 s), quotes it, stores a `music_jobs` row
`awaiting_owner` (one unfinished row per bot, a partial unique index: the lock; 50 submitted a UTC day) and sends nothing: the owner's «Песня: …,
model, N ₽» with a `web_app` button «Оплатить» to `/app/?bot=<id>&music=<token>` (bot's token) goes below the bot's reply, when its `host-events` plugin
posts `POST /hooks/turn-complete {"chat_id"}` for the owner's chat, or from `Music.Poller`'s own 5 s tick 20 s after the request, whichever claims
`pay_sent_at` first (`Music.send_pay_message/1`; a refused send cancels the row). Only the panel decides (`GET /app/api/music/:token`, `POST …/pay` and
`…/cancel`, `PanelAuth` + init data under 10 min, the row must be this bot's); after a successful pay the panel shows a check and closes in 1.5 s.
Pay is one conditional update to `submitting`, then one background submit with
`max_kopecks` = the quote, never repeated (409 → failed «цена изменилась»; a status other than 502 `upstream_error` → failed, nothing charged; that 502, a
transport error after sending, or `submitting` without a job id after 8 min (5 before references; a slow submit can run past it, and one that comes back later is followed after all) → failed «возможно списано» with `music-<id>` for support). `Druzhok.Music.Poller`
(druzhok.service only, every 15 s, resumes at boot) expires `awaiting_owner` after 30 min, follows `pending` jobs up to 100 min and delivers to the owner:
mp3/m4a `sendAudio`, wav/flac `sendDocument`, over 50 MB a plain message.
The bot hears what became of the song (`Druzhok.Music.Notes`, pay-flow spec): one note on the row (`note_kind` paid when the gateway takes the job,
refused for money, delivered, failed with what was charged, not_sent; a newer one replaces it and bumps `note_seq`), long-polled by the plugin with
`GET /hooks/events?wait=25` (held until a note is written; `retry_after: 30` while the relay is paused; offered again 60 s after an offer until
acked, for 2 h) and acked with `POST /hooks/events/ack {"ids": ["<job>:<seq>"]}` (this bot's rows, seq ≤ `note_seq`) once the injected turn
completed. The song and turn-complete hooks take the tenant key, never enter `Druzhok.Inflight`, write no usage row and wake no bot; Telegram ids are strings
on the wire. `sync_config` keeps `plugins.enabled` with `host-events` and `plugins.entries.host-events.allow_gateway_injection: true`.
It also keeps `plugins.disabled` with `platforms/discord` and `platforms/slack` (the registry keys hermes's `manifest_identity`
matches) and every other bundled platform but telegram (`@disabled_plugins`, 20 as of hermes 1.0.0: on an upstream update, compare the tree's `plugins/platforms/` with it): hermes imports every bundled
platform at gateway start otherwise, ~25 MB of discord.py/slack_bolt and ~6 MB of the rest a bot never uses.
The same merge rules as `enabled` (missing entries added, others kept, a flow mapping left alone); new bots get it in the seed.
Host policy on every start, as `allow_gateway_injection`: `plugins.auto_update_check_hours: 0` (no plugin-update check) and
`dashboard.warm_on_start: false` (the web dashboard is built on its first request, not after READY, on a fork that reads the key; older trees ignore it),
`plugins.catalog_recovery: false` (no catalog plugin recovery at gateway start or agent build, and no parse of the in-tree catalog: 1-3 s of a wake;
`hermes plugins` by hand unchanged) and `gateway.boot_settle_seconds: 0` (no fixed 1 s pause after the adapters connect); both read by the fork from wake-speed, older trees ignore them.
An order in the owner's private Telegram chat replaces an unpaid order atomically after a successful quote.
The old token gives 409 `music_superseded` and the bot edits the old button in the background when its message id is known.
Before quoting, compare the last song that ran in the past 24 h (gateway id or failed with unknown charge).
Identical model, normalized lyrics and description or Telegram recording unique id require explicit `repeat: true`.
Recording songs use lyrics and the recording alone. Drop any description, quote with `reference: true` and submit with `reference_id`.
Only models whose catalogue entry has `reference: true` (Mureka) are listed and accepted. A song «по записи» (`reference` 1–3, lyrics
required, webhook bots only): the webhook keeps the owner's last 3 private voice/audio/audio-document messages per bot
(`Druzhok.Music.Recordings`, ETS, by `message_id`, 2 h, lost on restart); the row keeps `reference_file_id`/`reference_message_id`, the
«Оплатить» message replies to the recording, and every submit (a second «Оплатить» after a 402 too) prepares it again before the paid
JSON submit with `reference_id` (receive 150 s; `sent_at` is set just before any paid submit, so a row stale after 8 min without it
was never sent and fails «не началась», with it «возможно списано»): `getFile` + download (≤ 20 MB, 30 s), then
`sudo -n /usr/local/lib/druzhok/audio-convert <job>` (`ops/audio-convert`: docs-convert's whole sandbox as `cleo-audio`, MemoryMax 256M,
60 s, LimitFSIZE 30M; jobs in `/var/lib/cleo-audio/jobs`; format from the magic, mp3 mono 44.1 kHz, first 60 s, looped to 32 s under 31 s),
then `POST /v1/audio/references` (free). A failure there fails the row «не удалось подготовить запись: …», nothing charged.
At most 2 conversions at a time (`Convert.Slots`, 60 s wait, `MemAvailable` ≥ 400 MB, else «занята»). Without `reference: true` in the catalogue bots see no music model.
**Deploy after the gateway accepts recording quotes with `reference: true` and submits without `text`.**

Plain reminders (`Druzhok.Reminders`, spec `~/Documents/cleo/scale-bots/step3-reminders.md`): a fixed text druzhok sends to the owner's
private chat with the bot's token, no wake, no relay, not in `Inflight` or the queue's line (which still counts only Hermes cron jobs). Per bot
`instances.reminders_enabled` (default off; `ops/druzhok set <bot> reminders_enabled=true`, a `BotSettings` restart field that always goes the
quiet path, `settings_seq`, even from the CLI, and must be set alone). CleoHub `tools/list` is per bot (`Cleohub.tools/1`; `tool?/1` stays global):
`cleohub_reminder_add` with the switch on, `cleohub_reminder_list`/`_cancel` while it is on or any reminder is active; `Voice` adds its capability
line (switch on) and the "look in both lists" rule (exposed), else the prompt is unchanged. The fork's `cleohub` plugin adds `_origin`
(`platform chat_id chat_type thread_id user_id`, strings) to every call and `_turn_text` to add; `Cleohub.call/4` keeps `_origin` for music replacement and drops both for the remaining non-reminder tools.
Add, list and cancel accept only `telegram`, chat type `dm` (hermes's name for a private chat), chat id = the current owner; add then `Reminders.Gate`: code-point caps, stem and
URL pre-checks (refuse only), then ruoc-gateway `POST /partner/classify/reminder` (partner token, 5 s), stored only on `200 {"verdict":"fixed"}`.
Every refusal, and a crash, is `isError` ending «используй инструмент cronjob для этого напоминания». Add and list share the `:global` lock
`{Druzhok.Reminders, id}`; add stores nothing 20 s after the request came in; a duplicate within 10 min returns the same row; 50 active per bot.
`Druzhok.Reminders.Poller` (druzhok.service only, 15 s, at once again after a full batch of 200) claims each due row of an active, not-deleting bot (2-min lease; the claim is an optimistic lock on the row as read plus a `claim_token`
every mark must match; one pass at a time per node) and sends `⏰ <text>` after re-reading the bot (a new owner fails the row; a stopped bot releases an untried claim
as it was, while an expired claim is always counted as sent); sends use their own Finch pool (`Druzhok.Reminders.Finch`, 16) and are cut off at
30 s, left to the lease. Only certain pre-request failures retry (`Telegram.API.send_message_status/5` `{:not_sent, _}`: pool checkout
timeout or exit, no pool, this Finch's own registry or pool supervisor gone; and a connection never opened); any other error, raise or exit
is maybe delivered, never resent (a rare missed reminder, never a double). The reminder pool is HTTP/1 only.
A new owner (`BotSettings` → `Reminders.update_instance/1`) cancels the bot's active reminders in the same transaction; a send already connecting is accepted.
An add stores its row in a transaction that re-reads the bot (still on, owner still the chat) and checks the 20 s deadline right before
the insert (`timeout:` = what is left), so a mid-gate owner change or a late write refuses. Pending adds are registered per bot
(`Druzhok.Reminders.Pending`, ETS; callers are not linked) from the add's first step, numbered and entered in one call; a list takes
its number from Pending, waits for every add numbered before it and records the highest number it covered; an add whose entry was lost
(table restarted) or numbered below a list that already ran refuses. List and cancel validate the owner once and use that chat id. Once the row is committed the add always answers it (post-commit cleanup
fails quietly). List, panel (`Panel.jobs/2` with the owner PanelAuth authenticated) and cancel show only the current owner's chat. By HTTP status: 429 and a connection never opened retry (5 tries, Telegram's retry_after uncapped), another 4xx fails a one-shot
(a recurring one at 3 in a row), a 5xx, timeout or expired lease counts as sent with «не знаем, дошло ли» (never resent, resets the 4xx streak);
a one-shot 24 h late fails «пропущено», a recurring one catches up once under 1 h (an expired claim counts only its own occurrence and
leaves a newer one due); retries obey the same limits, and a recurring retry
overtaken by a newer occurrence gives way to it with a fresh tries budget.
The panel's «Задачи» lists them read only (`Panel.jobs/2`, existing job fields, no app rebuild). Operator: `ops/druzhok reminders list [<bot>]`
(no text), `reminders cancel <bot>|--all`, `reminders classify '<user words>' '<text>'`. Texts, `user_request` and turn text are never logged.

Sites (`Druzhok.Sites`, CleoHub release spec PR G): ruoc-gateway stores and serves `<slug>.oldey.dev`; hermes's `site_publish` and `site_delete` call
`/v2/sites/:site` and are on only with env `HERMES_SITES_ENABLED=1`, written when `website_hosting_enabled` is on. Clients use the `url` the API returns and never
build one. Turning hosting off (`BotSettings.update`, so the panel and `ops/druzhok set`) takes every published site down, then writes the row, then sweeps once more; if
the gateway refuses the first pass nothing is saved (sites already down stay down), and a publish still uploading takes itself down when it ends. A delete calls `DELETE /partner/accounts/{id}/sites` before the suspend,
on the same backoff. Files stay in `workspace/sites`. Deploy after the gateway has the site API and hermes has the tools.

КлеоХаб iOS uses `/m/api/*` behind the same Caddy edge secret as the cabinet. Configure
`RUOC_APP_PARTNER_TOKEN` in druzhok.env for app identities and app-made bots (partner `app`,
`external_ref` of `<name>:app:<account_id>`, Settings `app_bot_cap` defaults to 20). Linked Telegram
bots keep their main partner. The gateway calls `/internal/app-unlink` with `FETCH_SECRET`.
Before enabling links, check TCP 21000–21999 is free and install the updated druzhok-ctl. It adds
the private Hermes listener at 21000 + (bot id % 1000) to the existing nft uid/port reply set.
IDs 1000–65534 require the bot’s own netns. Outbound calls check started_net_isolated before
using a shared slot, just like the webhook relay. While linked or awaiting unlink cleanup,
`AppPort.env/2` sets the listener and `HERMES_APP_DELIVERY=1` with `HERMES_APP_DELIVERY_URL`
pointing to the proxy’s `/hooks/app-delivery`. Both variables disappear on the first start after
cleanup. Keep them out of config.yaml and bot-visible files. App-only bots sleep without a Telegram relay.
`POST /hooks/app-delivery` uses the tenant key, enters Inflight and may wake the bot to append a reminder.
For APNs set `APNS_KEY_ID` and `APNS_TEAM_ID` in druzhok.env and install the private key at
`/etc/druzhok/apns.p8` readable by the druzhok service user only and root. Topic is `ru.ruoc.mobile`.

ruoc-gateway settings: `RUOC_URL` / `RUOC_CATALOG_KEY` env (or `ops/druzhok settings set`), and
`RUOC_PARTNER_TOKEN` in `/etc/druzhok/druzhok.env` **only** (never a settings row). Druzhok is a ruoc
*partner*: account calls go to ruoc's `/partner/*` routes (no admin token, no `Host` trick), which see
only druzhok's own accounts. `BotManager.create/2` provisions a ruoc account per bot with
`external_ref` `<name>:<owner tg id or ->` (a repeat gets 409 `account_exists` and the key is reissued;
a lost reply is retried once; 429 `partner_quota` → «Сейчас создаётся слишком много ботов…», raise with
`ruocd partner limit`), under a per-name lock. The account joins the partner's default plan
(`ruocd partner plan`), else the global **default plan** on the ruoc console's Plans page (ruoc issues the
plan's credit each period, no payment gateway yet). A delete suspends the account; if that fails the row
stays (`delete_error`, `delete_failures`) and the controller retries on the start backoff.
`sudo ops/druzhok ruoc-check [--suspend-orphans]` compares ruoc's partner accounts with `instances`
(orphans, missing/suspended accounts, ref mismatches, stuck deletes; exit 1 when any). The old
`ruoc_admin_*` settings rows are unused, kept for rollback only. Spec: ruoc-gateway
`docs/superpowers/specs/2026-10-22-partner-access-design.md`. Extra funding and plan
changes happen in the ruoc console; the manager bot and `ops/druzhok show` only show plan + renewal
date from `GET /v1/balance` (`Druzhok.Ruoc.balance/1`). Bot cabinet (ruoc-gateway spec
`2026-10-24-telegram-mini-app-design.md`): ruoc serves a Telegram Mini App at `oldey.dev/tg/` where a bot's
owner sees its account and pays for Cleo's plans.
`Druzhok.Cabinet` (one GenServer, casts only) binds each bot at ruoc (`PUT /partner/accounts/{id}/telegram`)
and sets the owner's «Кабинет» menu button on every start/wake when something changed
(`instances.cabinet_binding/cabinet_url/cabinet_menu_set`); the button is retried on the owner's first private
message and once a minute by the greeting poller while a new bot waits for its owner, since Telegram refuses it
before the owner opened the bot («chat/user not found»). A chat 402, or a 429 `usage_limit_reached` on chat, search, fetch, images or transcription, also sends the owner an
«Открыть кабинет» button, at most every 6 h, whose text offers a top-up or a plan change (`Cabinet @notice`; the chatters' `BalanceNotice` keeps its plan-only text). `sudo ops/druzhok bind-cabinet [<bot>]` binds now; `--off`
restores the default button and sets `cabinet_off`, which nothing undoes but a plain `bind-cabinet`. An owner
or language change rebinds and resets the old owner's button.
A new bot's first message (`Druzhok.Greeting`, spec `docs/superpowers/specs/2026-12-14-bot-first-message-design.md`):
a /start tapped right after «Создать» can be lost on Telegram's side, and a bot cannot write first. So druzhok sends one
fixed welcome with the bot's token (no hermes turn): on the owner's first private /start, which the webhook then stores
nowhere, or, when that /start never came, from `Greeting.Poller` (druzhok.service only, 10 s) once Telegram accepted
the owner's menu button (proof Start was pressed), 45 s to 24 h after creation. Only rows `BotManager.insert/3` makes
(`greeting_state` `new`; the column default `skipped` covers every other row), webhook bots only, never after the owner
wrote anything else, never twice (a send that may have gone out is never repeated). The owner's next message reaches
hermes with a `[Сервис, не владелец: …]` note in front quoting the welcome (`greeting_reply_pending`, 24 h; a command
clears it). A code-only rollback runs `UPDATE instances SET greeting_state='skipped' WHERE greeting_state IN ('new','sending')`.
The model catalog is ruoc's
`GET /v1/models` (`Druzhok.Ruoc.models/0`, default `ruoc-deepseek-flash` for new bots since 2026-11-08; `ruoc-flash` is GLM).

Bot panel (spec `docs/superpowers/specs/2026-10-24-bot-panel-design.md`): with `PHX_HOST` set, «Кабинет» opens
druzhok's own Mini App, `https://<PHX_HOST>/app/?bot=<bot_id>` (source `apps/druzhok_web/assets/app`, built by
`ops/build-app.sh` into the committed `priv/static/app`). Tabs Бот, Счёт, Поддержка, Настройки (own dark/light palette);
the bot, files and invites (`GET /app/api/invites`, ruoc `/v1/referrals` → superbot links) are
served by druzhok (`Druzhok.Panel`, `PanelController`). Поддержка calls ruoc's `/tg/api/support/*` like Счёт, and shows attachments
from `blob:` URLs because the route needs the `tma` header. `Druzhok.Cabinet` polls `GET /partner/support/unread` once a minute and sends the
owner «Поддержка ответила» through the bot's token, which does not wake the bot (`instances.support_notified_at`, deduped on `latest_at`); a missing
route or a down gateway only logs when that changes. Owners change language, timezone, group mode, pictures and site in Настройки (`POST /app/api/settings`,
allowlist `Druzhok.Panel.Settings`; spec `docs/superpowers/specs/2026-10-26-panel-controls-design.md`): a save
never restarts or wakes the bot, it bumps `settings_seq`, and the lifecycle controller restarts an awake bot
at a quiet moment (no update/proxy call for 60 s, no turn, no child process; never forced) while a wake or any
start applies it (`settings_applied_seq`). «Удалить бота» (`POST /app/api/delete`) asks in a Telegram dialog and
deletes (`BotManager.delete`); it needs init data under 10 min old, against a replay. The superbot's old
`pdel:<token>` confirm handlers stay only for messages already sent. For a
panel-ready bot (`Onboarding.panel_ready?`) the superbot drops 🎨/🗑 and answers old buttons with an alert. Счёт shows the bot's own balance (what is left after a credit plan's period credit) and sells top-ups (`POST /tg/api/topup/checkout`, same bank flow and receipt email as a plan). Счёт calls ruoc's `/tg/api/*` cross-origin at `RUOC_SITE_URL` (default
`https://oldey.dev`; ruoc must list druzhok in `TG_PANEL_ORIGINS`). `/app` answers only with Caddy's
`X-Druzhok-Edge` header (`DRUZHOK_EDGE_SECRET`, env only; bots reach :4000 directly), and the API checks Telegram's
Ed25519 signature plus the bot-token HMAC and the owner (`Plugs.PanelAuth`). Owners edit the text pages (spec `docs/superpowers/specs/2026-10-31-panel-editable-pages-design.md`): `POST /app/api/files/:kind`
(`soul`, `memory`, `user`) and `POST /app/api/skills[/:category]/:name` (own skills; `GET /app/api/skills` lists `skills` and `system`,
and system ones stay read only), with init data under 1 hour old. `Druzhok.Panel.Editor` sends the input on stdin
to `priv/panel-save/save.py`, installed at `/usr/local/lib/bot-tools/panel-save.py` (root's, `:panel_save_script`; a root bot has that dir bound at the same path), run **as the
bot's uid** through `druzhok-ctl exec`, so a swapped directory reaches only what the bot could write, and the save holds hermes's locks.
The script holds hermes's locks, uses its checks and private names (`ops/smoke.sh` runs `--check`), compares `base_sha256` under the lock and
keeps one generation in `<file>.panel-bak`. A save neither wakes nor restarts the bot; a running chat sees it after `/new` or compaction. Tasks
and the site stay read only. Druzhok has no file capabilities: every read and write
below a tenant dir goes through `Druzhok.TenantFiles`, which asks the root-owned helper `/usr/local/lib/druzhok/tenant-fs`
(`priv/tenant-fs/tenant_fs.py`, through sudo; dev and tests run the script directly). The helper becomes the bot's user before it opens
the dir and never follows a symlink below it; several files, or several bots, go in one call (`read_many`, `read_all`), and a helper
that did not answer raises `TenantFiles.Error` rather than read as "no file". Never use `File.*` on a tenant path. Directory listings
run as the bot's uid too (`Druzhok.Panel.Lister`, `druzhok-ctl exec` + GNU find). `Druzhok.Cabinet` moves each button to the panel on
the next start, wake, owner message or `bind-cabinet`.

The superbot is invite-only: `admissions` (`Druzhok.Admissions`) records who may create a bot,
written when a bot is created with the code's first characters as the hint (or `owner` when no code
was used), and the code itself is spent by ruoc in `POST /partner/accounts`. The operator issues
referral codes to a bot's account from the ruoc console account page, and «🎁 Пригласить» reads them
via `GET /v1/referrals`. Two bots per person (`@max_bots_per_user 2`), the operator excepted. Spec:
`docs/superpowers/specs/2026-09-19-referral-invites-design.md`.


## Development (macOS, no Docker)

```bash
mix deps.get && mix compile && mix test
mix test --cover        # enforces per-app thresholds set in each mix.exs; raise them when coverage grows
# the panel's save script, against a hermes venv (its Elixir end-to-end tests use the same variable):
HERMES_PYTHON=$PWD/hermes-agent/.venv/bin/python python3 -m unittest discover -s apps/druzhok/test/panel_save
python3 -m unittest discover -s apps/druzhok/test/publish_existing_sites
python3 -m unittest discover -s apps/druzhok/test/tenant_fs   # what the tenant-fs helper refuses as root
python3 -m unittest discover -s apps/druzhok/test/sqlite_copy   # the backup's database copy helper (the privilege drop: smoke.sh)
python3 -m unittest discover -s apps/druzhok/test/soffice_shim   # ops/soffice-shim; mix test runs one real conversion when soffice exists (:soffice)
python3 -m unittest discover -s apps/druzhok/test/patch_mnemosyne   # ops/patch-mnemosyne.py
MIX_ENV=test mix ecto.migrate   # after pulling new migrations (test DB is data/druzhok_test.db)
# run with a real local hermes venv for Host.Process:
HERMES_BIN=$PWD/hermes-agent/.venv/bin/hermes DATABASE_PATH=data/druzhok.db mix phx.server
```

## Server (KZ, PS Cloud Almaty)

Host `druzhok-a2` since 2026-11-29 (spec `docs/superpowers/specs/2026-11-28-move-to-druzhok-a2-design.md`): 4 vCPU,
23 GB, local disk; public IP 94.247.135.159 (security group `ssh_www`, shared with ruoc-gateway), private 192.168.0.190.
`/data` is the ext4 image `/var/lib/druzhok-data.img` (0600 root, loop, `usrquota`). Disk limits live in that filesystem:
after copying tenants to another one, run `sudo ops/druzhok disk-apply`. fail2ban bans an address on all ports for 1 h
(an `ssh-keyscan` is enough); unban from inside through ruoc-gateway: `ssh -J ubuntu@195.49.213.8 ubuntu@192.168.0.190`.
The old host cleo-demo (192.168.0.145) is stopped with everything disabled until it is deleted.

Group redraw rollout: install the Hermes release with current-run photo references first, then deploy Druzhok.
After deploying, use managed restarts (`BotManager.restart`, through `sudo ops/druzhok restart <bot>`) for awake bots
with group pictures enabled so their system prompt agrees with the newly served FAQ; sleeping bots pick it up on wake.

```bash
# ~/druzhok on the box is an rsync target (symlink to /data/druzhok-app), not a git checkout.
# druzhok.service runs as user `druzhok` (sudo only for druzhok-ctl, tenant-fs and docs-convert) with no
# capabilities: the tree is ubuntu's, so compile here as ubuntu; the database is druzhok's and druzhok.env is
# root:druzhok 0640, so migrate with sudo. Files in tenant dirs are read and written as the bot (tenant-fs).
ops/build-app.sh   # only when apps/druzhok_web/assets/app changed; the build output is committed
rsync -az --delete --exclude=_build --exclude=deps --exclude=node_modules apps config ops mix.exs mix.lock .tool-versions ubuntu@94.247.135.159:~/druzhok/
ssh ubuntu@94.247.135.159
. ~/.asdf/asdf.sh; export HEX_HOME=/data/home-ubuntu/.hex MIX_HOME=/data/home-ubuntu/.mix TMPDIR=/data/home-ubuntu/tmp
cd ~/druzhok && MIX_ENV=prod mix compile
sudo ops/druzhok-migrate               # as druzhok; DATABASE_PATH comes from druzhok.env
sudo install -D -m 0644 -o root -g root apps/druzhok/priv/panel-save/save.py /usr/local/lib/bot-tools/panel-save.py   # every deploy
sudo install -d -m 0755 -o root -g root /var/lib/bot-root                                                         # once (root images)
sudo install -m 0755 -o root -g root ops/docs-convert /usr/local/lib/druzhok/docs-convert                       # every deploy
sudo install -m 0755 -o root -g root ops/audio-convert /usr/local/lib/druzhok/audio-convert                     # every deploy
sudo install -m 0755 -o root -g root ops/fetch-extract /usr/local/lib/druzhok/fetch-extract                     # every deploy
sudo install -m 0644 -o root -g root apps/druzhok/priv/fetch-worker/worker.py /usr/local/lib/druzhok/fetch-worker.py   # every deploy
sudo install -m 0755 -o root -g root apps/druzhok/priv/tenant-fs/tenant_fs.py /usr/local/lib/druzhok/tenant-fs   # every deploy
sudo install -m 0755 -o root -g root apps/druzhok/priv/sqlite-copy/sqlite_copy.py /usr/local/lib/druzhok/sqlite-copy   # every deploy, before druzhok-backup
sudo install -m 0644 -o root -g root apps/druzhok/priv/sqlite-copy/sqlite_copy.py /usr/local/lib/bot-tools/sqlite-copy.py   # every deploy (gvisor bots' db-copy)
sudo ops/install-runsc                                                                                          # once, and when its pin changes (no gvisor bot awake)
sudo install -m 0755 -o root -g root ops/druzhok-backup /usr/local/sbin/druzhok-backup                          # when it changed; its S3 keys live in /etc/druzhok-backup/s3.env since 2026-12 (its first run moves /etc/druzhok/backup-s3.env there; check `sudo ls /etc/druzhok-backup` after the next hourly run)
sudo install -m 0755 -o root -g root ops/druzhok-ctl /usr/local/sbin/druzhok-ctl                                # when it changed
sudo install -m 0755 -o root -g root ops/nft-apply-confirm.sh /usr/local/sbin/nft-apply-confirm                  # when it changed
sudo install -m 0644 ops/bot-netns@.service /etc/systemd/system/bot-netns@.service && sudo systemctl daemon-reload   # when it changed
sudo dnsmasq --test --conf-file=ops/bot-net/bot-dns.conf && sudo install -m 0644 ops/bot-net/bot-dns.conf /usr/local/share/bot-net/bot-dns.conf && sudo systemctl restart bot-dns   # when it changed
sudo install -m 0644 ops/bot-net/bot-dns.service /etc/systemd/system/ && sudo systemctl daemon-reload && sudo systemctl restart bot-dns   # when it changed
sudo install -m 0755 -o root -g root ops/soffice-shim /usr/local/bin/soffice && sudo ln -sfn soffice /usr/local/bin/libreoffice
# once, before the first deploy with the document converter (bootstrap.sh does the same on a new box):
#   sudo apt-get install -y --no-install-recommends libreoffice-core-nogui libreoffice-writer-nogui libreoffice-calc-nogui \
#     libreoffice-impress-nogui fonts-liberation fonts-crosextra-carlito fonts-crosextra-caladea
#   sudo useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin cleo-docs
#   sudo install -d -m 0711 -o root -g root /var/lib/cleo-docs && sudo install -d -m 0771 -o root -g druzhok /var/lib/cleo-docs/jobs
#   sudo install -m 0440 ops/sudoers-druzhok /etc/sudoers.d/druzhok && sudo visudo -cf /etc/sudoers.d/druzhok
# once, before the first deploy with the sandboxed page reader (bootstrap.sh does the same on a new box); the venv must be
# root's and not under /data (the unit hides /data): `readlink -f /opt/druzhok-fetch` and its site-packages:
#   sudo useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin cleo-fetch
#   sudo install -m 0440 ops/sudoers-druzhok /etc/sudoers.d/druzhok && sudo visudo -cf /etc/sudoers.d/druzhok
#   (the two fetch lines above, then) sudo /usr/local/lib/druzhok/fetch-extract --self-check   # before the restart
# once, before the first deploy with songs from a recording (bootstrap.sh does the same on a new box; ffmpeg is already there):
#   sudo useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin cleo-audio
#   sudo install -d -m 0711 -o root -g root /var/lib/cleo-audio && sudo install -d -m 0771 -o root -g druzhok /var/lib/cleo-audio/jobs
#   sudo install -m 0440 ops/sudoers-druzhok /etc/sudoers.d/druzhok && sudo visudo -cf /etc/sudoers.d/druzhok
# once, BEFORE the restart below, on a box whose druzhok.service still has AmbientCapabilities (cleo-demo lost them
# 2026-11-16). The new code cannot read a tenant file until sudoers allows tenant-fs:
#   sudo install -m 0440 ops/sudoers-druzhok /etc/sudoers.d/druzhok && sudo visudo -cf /etc/sudoers.d/druzhok
#   sudo install -m 0644 ops/druzhok.service /etc/systemd/system/druzhok.service && sudo systemctl daemon-reload
# and after the restart:
#   sudo rm -rf /data/tenants/.druzhok-staging && sudo find /data/tenants -maxdepth 1 -name '.panel-save-*' -delete
# once, BEFORE the first restart with bot networks (this code gives every bot 10.77.0.1:4000, which must exist and
# answer before any bot starts; keep a second ssh session open during both nft loads). Host prep, harmless to bots:
#   sudo ops/druzhok settings set bot_creation=closed
#   sudo install -m 0644 ops/systemd-network/50-druzhok0.netdev ops/systemd-network/50-druzhok0.network /etc/systemd/network/ && sudo networkctl reload
#   ip -4 addr show dev druzhok0            # 10.77.0.1/32
#   sudo apt-get install -y --no-install-recommends dnsmasq-base && sudo useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin cleo-dns
#   sudo install -D -m 0644 ops/bot-net/bot-dns.conf /usr/local/share/bot-net/bot-dns.conf
#   sudo install -m 0644 ops/bot-net/bot-dns.service /etc/systemd/system/ && sudo systemctl daemon-reload && sudo systemctl enable --now bot-dns
#   sudo install -D -m 0644 ops/bot-net/resolv.conf /usr/local/share/bot-net/resolv.conf
#   (bot-netns@.service, druzhok-ctl, nft-apply-confirm: the "when it changed" lines above)
#   sudo nft list set inet druzhok bot_uids; sudo nft list set inet druzhok bot_webhook     # note them
#   sudo install -m 0644 ops/nftables-druzhok.nft /etc/nftables.d/druzhok.nft.new && sudo druzhok-ctl nft-reload --confirm-timer
#   sudo ops/host-input-firewall.sh apply
#   dig @10.77.0.1 api.telegram.org; ssh in from a NEW session; compare the two sets; then
#   sudo nft-apply-confirm confirm inet druzhok && sudo ops/host-input-firewall.sh confirm && sudo rm /etc/nftables.d/druzhok.nft.new
#   sudo install -m 0644 ops/sysctl/60-bot-net.conf /etc/sysctl.d/ && sudo sysctl -p /etc/sysctl.d/60-bot-net.conf
#   sudo ops/druzhok settings set bot_creation=open
# then, in this order: ops/patch-mnemosyne.py on the live install (it allows 127.0.0.1 and 10.77.0.1) and --verify;
#   sudo install -m 0644 ops/hermes@.service /etc/systemd/system/ && sudo systemctl daemon-reload;
#   sudo install -m 0644 ops/druzhok.service /etc/systemd/system/ && sudo systemctl daemon-reload (PHX_BIND_ALL=1);
#   the restart below, `ss -ltn` shows 0.0.0.0:4000; only then the soffice-shim line above.
# once, the move from resolved's extra stub on 10.77.0.1 (it recursed every name: a tunnel out) to bot-dns, independent of
# the druzhok restart (keep a second ssh session open). First check: `sqlite3 <db> 'select name from instances where active and not started_net_isolated'`
# (host-netns bots lose 127.0.0.53/54 too, which their resolv.conf never names) and resolved's upstream (`resolvectl status`).
#   sudo apt-get install -y --no-install-recommends dnsmasq-base        # the base package only: no distro dnsmasq.service
#   sudo useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin cleo-dns   # its own uid: not nobody (gVisor's), not bot-* (bot_uids)
#   sudo install -D -m 0644 ops/bot-net/bot-dns.conf /usr/local/share/bot-net/bot-dns.conf && sudo dnsmasq --test --conf-file=/usr/local/share/bot-net/bot-dns.conf
#   sudo install -m 0644 ops/bot-net/bot-dns.service /etc/systemd/system/ && sudo systemctl daemon-reload && sudo systemd-analyze verify bot-dns.service
#   a trial of the same unit on port 5354 (resolved still holds 53):
#   sudo systemd-run --unit=bot-dns-trial -p CapabilityBoundingSet="CAP_NET_BIND_SERVICE CAP_SETUID CAP_SETGID" -p NoNewPrivileges=yes \
#     -p ProtectSystem=strict -p ProtectHome=yes -p PrivateTmp=yes -p MemoryMax=64M -p TasksMax=8 \
#     /usr/sbin/dnsmasq --keep-in-foreground --conf-file=/usr/local/share/bot-net/bot-dns.conf --port=5354
#   dig @10.77.0.1 -p 5354 api.telegram.org (an A record); dig @10.77.0.1 -p 5354 example.com (REFUSED); sudo systemctl stop bot-dns-trial
#   sudo install -m 0644 ops/nftables-druzhok.nft /etc/nftables.d/druzhok.nft.new && sudo druzhok-ctl nft-reload --confirm-timer
#   sudo rm /etc/systemd/resolved.conf.d/bot-net.conf && sudo systemctl restart systemd-resolved && sudo systemctl enable --now bot-dns
#   (a few seconds without bot DNS: hermes falls back to Telegram's fixed addresses); `sudo ss -lnup 'sport = :53'` shows dnsmasq on 10.77.0.1
#   sudo ops/smoke.sh <operator's bot> (and a host-netns bot if any); a Telegram message and a file download by hand; then
#   sudo nft-apply-confirm confirm inet druzhok && sudo rm /etc/nftables.d/druzhok.nft.new
# Rollback: sudo systemctl disable --now bot-dns; printf '[Resolve]\nDNSStubListenerExtra=10.77.0.1\n' | sudo tee /etc/systemd/resolved.conf.d/bot-net.conf;
#   sudo systemctl restart systemd-resolved; the nft table rolls back by itself unless confirmed (else nft-reload the previous file).
sudo systemctl restart druzhok
# once, on a box that still runs druzhok as ubuntu (cleo-demo was switched 2026-11-16). Until this is done the new
# ops/druzhok, druzhok-run.sh and druzhok-migrate fail there with "setpriv: invalid user":
#   sudo useradd --system --home-dir /data/druzhok-home --shell /usr/sbin/nologin druzhok
#   sudo install -d -m 0700 -o druzhok -g druzhok /data/druzhok-home && sudo -u druzhok mkdir -m 0700 /data/druzhok-home/tmp
#   sudo install -d -m 0755 -o ubuntu -g ubuntu /data/druzhok-app && rsync -a ~/druzhok/ /data/druzhok-app/
#   cd /data/druzhok-app && MIX_ENV=prod mix compile           # as ubuntu, env as above
#   sudo install -m 0440 ops/sudoers-druzhok /etc/sudoers.d/druzhok && sudo visudo -cf /etc/sudoers.d/druzhok
#   sudo systemctl stop druzhok
#   sudo chown -R druzhok:druzhok /data/druzhok
#   sudo chown root:druzhok /etc/druzhok/druzhok.env && sudo chmod 0640 /etc/druzhok/druzhok.env
#   sudo chgrp druzhok /var/lib/cleo-docs/jobs
#   sudo install -m 0644 ops/druzhok.service /etc/systemd/system/druzhok.service && sudo systemctl daemon-reload
#   sudo systemctl start druzhok && mv ~/druzhok ~/druzhok.old && ln -s /data/druzhok-app ~/druzhok
```

Machine page: `GET /internal/status` (`Druzhok.Status`, `FetchAuth` secret, cached 10 s) gives ruoc-gateway's CleoHub console the host, disks, hermes install, Telegram updates waiting, queue mode (`queue`: null when off, else `slots`, `holding`, `waiting` = the scheduler's line, null when `Scheduler.line/1` misses its 500 ms) and bots (`created_at`, `memory_max_mb`, `last_error_at`, null exactly when `last_error` is). Read only, no `sudo`, never wakes a bot: `/proc`, `df -Pk` per disk, the rows, Settings, and `memory.current`/`memory.max` under `system-hermes.slice`; a failed reading is null for that field (a bot's memory reads 0 and its unit counts as down), a failed database read is 503. No owner ids, tokens or message text; `last_error` is scrubbed.

Disk limit per bot (spec `docs/superpowers/specs/2026-11-21-bot-disk-limit-design.md`): an ext4 user quota on `bot-<name>`, hard limits only.
Settings `bot_disk_mb` (1024; the exact word `off` means no limit, a typo is 1024) and `bot_disk_files` (100000), override `instances.disk_mb`
(`ops/druzhok set <bot> disk_mb=<n>`, applied at once; the file cap scales with it). `druzhok-ctl quota|disk|disk-all` do nothing (`-`) unless
`quotas_on` holds: tools installed, `usrquota` on the mount, ext4 `quota` feature. `Host.Systemd.prepare` sets the limit after `create` on every
start (a failure is logged, never fails the start); `sudo ops/druzhok disk-apply` sets it for every bot without a start (a never-started bot has
no user yet: "set at first start"). A settings change reaches the host only through `disk-apply` or each bot's next start: turning limits
off is `sudo ops/druzhok settings set bot_disk_mb=off` **and then** `sudo ops/druzhok disk-apply`. `Druzhok.DiskCheck`
(druzhok.service only, every 10 min) writes the readings to the row and tells the owner at 80% and when full (bot's token, no wake, a «Открыть
кабинет» button) and the operator when full (superbot token, with how much reserve is left); the cabinet («Место для файлов»), `ops/druzhok list/show`
and `/internal/status` read the row. Never `quotaon`/`quotaoff` `/data` by hand.
Reserve (bot storage spec `~/Documents/cleo/bot-storage/spec.md`, D1): the kernel enforces Settings `bot_disk_reserve_mb` (256; `0` = none) more than
the shown limit, files scaled the same way (`DiskLimit.enforced/1`: 1024 MB → 1280 MB, 100000 → 125000), so chat history stays writable a while after
files fill the shown limit; owners never see it. Rows keep the kernel's raw reading; every percentage, state and text uses `DiskLimit.shown/2`
(kernel − reserve when the kernel holds the enforced limits, else the smaller of the kernel's and the shown limit, and the check reports "не совпадает с настройками" hourly until
`disk-apply`). A deploy that changes the reserve runs `sudo ops/druzhok disk-apply` right after the restart. `DiskCheck.live/1` takes a live reading
(`Host.disk/1`, `druzhok-ctl disk <name>`, which only reads) and writes the row: `/hooks/turn-complete` checks the bot from it (`DiskCheck.check_soon/1`, once a minute per bot at most),
`cleohub_storage` (bot tool: used/limit/free MB, state) and the incoming-file guard use it. Guard: hermes asks `POST /hooks/storage/reserve
{"bytes"}` (2 × the file) before it downloads an incoming file and `POST /hooks/storage/release {"id"}` after; `Druzhok.StorageReservations` (one
GenServer, in memory) grants while used + this bot's unreleased reservations (5 min expiry) + bytes ≤ the shown limit, refuses past it (hermes
tells the user `gateway.storage_file_refused`), always grants with no limit, 503 when the live reading failed (hermes allows). Tenant key, no wake, not in `Inflight`.
Temporary files (D2): after the controller put a bot to sleep (idle sleep only, not a switch-out) and its unit is down, `Lifecycle.Bot` runs
`Host.storage_gc/1` = `sudo druzhok-ctl storage-gc <name>`: the host-access lock `flock -x -n` (held, the unit not inactive/failed, or a sandbox
up: exit 4), the tree `hermes_tree` names (a gvisor bot's pointer, else `/opt/hermes`, also for a native bot on `hermes-new.conf`), no
`hermes_cli/storage_gc.py` in it: exit 5, else `<tree>/.venv/bin/hermes storage gc` as `exec` runs a job (same sandbox, env file with `HERMES_HOME`)
plus `RuntimeMaxSec=30`. The lock (exclusive: other host jobs on that bot wait meanwhile) is held by the `systemd-run --wait` client, so a sandboxed
start waits for it; a native start is kept out only by the controller, which runs the gc synchronously, and by hermes's own gateway-lock check
(exit 3 `gateway_running`). Every outcome is only logged; never on an awake bot, before a start, or from the panel. Файлы (panel, `Druzhok.Panel.Storage`,
`GET /app/api/storage?path=`, `POST /app/api/storage/delete|send {"path"}`): a live check, then one `druzhok-ctl exec` as the bot under a 5 s
`timeout` runs `du -sk` on each entry of one workspace folder (names starting `.`/`_`, links and non-files left out; 200 largest, `partial` when cut)
and on the kinds (files = workspace, temporary = `cache/`, history = `state.db*` + `sessions/`, memory = `mnemosyne/` + `memories/`, other = the
quota reading minus those). Delete needs init data under 10 min, a Telegram confirm, and refuses the workspace itself, `sites` and below, links;
tenant-fs `delete`/`rmtree` as the bot, then the folder's view again. Send: a regular file ≤ 16 MB through tenant-fs, `sendDocument` to the owner
through the bot's token, no wake. Owner notices carry «Открыть Файлы» → `/app/?bot=<id>&page=files` and say «Кабинет → Файлы», as do the guard's
locale text, the full-state rule and `cleohub_storage`'s `where_to_free`.
«Новый разговор» (Бот, `POST /app/api/new-chat`, `Panel.new_chat/1`): the bot sends its owner «Чтобы начать новый разговор, нажмите /new» with an explicit
`bot_command` entity, so one tap sends a real `/new`; one per bot per 10 s from a sent message, held while it sends, the send bounded at 30 s (`Panel.Limiter.take/2`, else 429 `new_chat_recent`), no wake, no usage row. A `t.me/<bot>?text=` draft works only on desktop.

Operator CLI (replaces the dashboard, spec `docs/superpowers/specs/2026-10-21-dashboard-removal-design.md`):
`sudo ops/druzhok help` — `list`, `show <bot>`, `set <bot> key=value…` (restarts a running bot when the field
needs it, `Druzhok.BotSettings`; `value=-` reads stdin for secrets), `start|stop|restart <bot>` (waits),
`users|allow|disallow|approve`, `ruoc-check`, `reminders list|cancel|classify`, `settings [set key=value…]`. Dev: `mix druzhok …`.
`clear-history <bot>` writes `sessions-reset.request` (Unix seconds) into the bot's data root as the bot; Hermes ends every conversation started before then at its next start and deletes the file; an awake bot is restarted now, an asleep or stopped one is left alone.
Units: `sudo druzhok-ctl status|logs <name>`; `journalctl -u hermes@<name> -f`.
All bots share `system-hermes.slice` (`ops/system-hermes.slice`: MemoryHigh 4.5G, MemoryMax 5G; per-bot 800M/1G in `hermes@.service`). Changing it applies live on `daemon-reload`. A smaller host sets its own ceiling in a drop-in, `/etc/systemd/system/system-hermes.slice.d/size.conf` (`[Slice]`, `MemoryHigh=`, `MemoryMax=`), which reinstalling the slice file does not touch.
Inbound firewall: `ops/nftables-host-input.nft` (own table `inet host_input`: loopback, established, 22, 80, 443, DHCP, neighbour discovery, `vb*` to 10.77.0.1 4000 and 53), loaded only through `sudo ops/host-input-firewall.sh apply` (a wrapper of `ops/nft-apply-confirm.sh`), which rolls back after 5 minutes unless `confirm`ed; rules are saved to `/etc/nftables.d` on confirm. `/etc/nftables.conf` starts with `flush ruleset`; the bot sets survive a reload because `druzhok-ctl` saves their members to `/etc/nftables.d/druzhok.zz-members.nft` (on create, start, destroy, and `druzhok-ctl sync-nft`), which the include loads after `druzhok.nft` in the same transaction. A reload still drops fail2ban's table until its next ban. `ops/audit.sh` on a dev machine: known CVEs in mix, hermes's `uv.lock` (`HERMES_DIR`), the fetch worker and the panel; `ops/audit.sh apt` on the host: pending security updates.
Hermes install: `/opt/hermes` is a symlink to `/data/opt/hermes`, itself a symlink to `/data/opt/hermes-<version>` (the one update-hermes flips; root images link `/opt/hermes` there too) (one dir per version, rsynced from `hermes-agent/`, not a git checkout; Python 3.14 from uv under `/data/opt/uv-python` since 0.22; recipe in the `update-hermes` skill). Bots move onto a new dir one at a time through druzhok (`sudo ops/druzhok restart <bot>`, not `druzhok-ctl restart`, which skips config sync) — operator's bot first, `ops/smoke.sh`.
Every install syncs `--extra documents --extra documents-pdf --extra docs-convert` (`druzhok-docs` before 0.23.1-6) (deps of the bundled microsoft-office and pdf skills; bots have no internet to pip them), and the box needs apt `ghostscript poppler-utils` (PDF compression, `read_file`'s scanned-page hints); `ops/smoke.sh` checks both, and `Voice.product_rules/1` sends scanned pages to `vision_analyze`.
A root-image bot (`root_image` set) is told to print a site's PDF from its own `index.html` with WeasyPrint (`python -m weasyprint -q --allowed-protocols file,data`: nothing remote; `file:` has no folder limit, so only its own site or HTML it wrote, never a user's; docs-convert
extra since 0.23.1-10; pango and the site fonts come from the image, `ops/build-root` `FONT_FAMILIES`), never to redraw it, and with hosting on
to build sites only with those fonts (`fc-list … | grep /truetype/cleo/`), linked from Google Fonts; a native bot hears neither.
**Deploy this rule only after** every bot runs hermes 0.23.1-10+ on a root image from an `ops/build-root` with `FONT_FAMILIES` (its `smoke.sh` imports
weasyprint): the rule checks only that `root_image` is set, so a rollback to an older image brings it back without pango or the fonts.

Legacy Yandex VM (`ssh -l igor 10.129.0.19`, Docker-based) is kept only as a fallback during migration.

## Debugging

```bash
journalctl -u druzhok --since '5 min ago' | grep -i error | tail -20
sudo druzhok-ctl logs <name> 100
sudo nft list table inet druzhok      # per-bot egress counters: tg_per_bot (by uid, host netns), tg_per_veth (by vb<id>, own netns), drops in bot_egress/bot_in/bot_fwd
sudo ip -n <name> addr; sudo ip netns exec <name> ss -ltn   # an isolated bot's netns
curl -s -H "Authorization: Bearer <tenant_key>" http://127.0.0.1:4000/v1/chat/completions \
  -d '{"model":"x","messages":[{"role":"user","content":"ping"}],"max_tokens":1}'
```
