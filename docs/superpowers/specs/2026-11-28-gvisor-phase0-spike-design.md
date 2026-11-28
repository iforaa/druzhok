# gVisor for bots — Phase 0: the spike

Date: 2026-11-28. Status: reviewed (three revmux rounds, all findings fixed); not run yet.

## Why

The owner's goal: a bot must not learn about its environment (the host,
Druzhok, other projects on the server) or its neighbours (other bots). The
systemd sandbox from `2026-11-27-bot-sandbox-visibility-design.md` hides files
but leaves, by design, the shared network namespace (`/proc/net/unix` names
awake bots), `/etc/passwd`, the hostname, host RAM, disk and kernel. Closing
those needs every bot in its own network namespace and root, under gVisor.

Phase 0 answers whether gVisor is workable for hermes before any Druzhok code
changes, and on which machine. It changes nothing on prod.

## The whole plan (for context; only Phase 0 is specified here)

0. **Spike** (this spec): measure the unknowns below on the target machine.
1. **Network per bot:** netns + point-to-point veth (no shared L2);
   default-deny INPUT/FORWARD, anti-spoofing, IPv6; Druzhok and a DNS
   forwarder on the gateway IPs; bot identity by IP or key, not uid
   (`peer_uid.ex`, `telegram/listener_owner.ex`); fix Mnemosyne's
   loopback-only credential rule (`ops/patch-mnemosyne.py:20`), the webhook
   bind (`runtime/hermes.ex:144`), relay URL (`relay/worker.ex:322`), the
   soffice shim's auth.
2. **Allowlist root:** one read-only rootfs image; passwd with only the bot;
   own UTS hostname; strip "druzhok" from the hermes fork, env var names and
   the shim.
3. **runsc:** a trusted launcher unit, payload restrictions in the OCI spec;
   either sandboxes always on with a supervisor that starts and stops hermes
   inside (warm), or a sandbox per wake (cold), as Phase 0 decides; backups,
   panel saves and tenant-fs through `runsc exec`; idle detection through
   `runsc ps`; rewrite `ops/smoke.sh`, the ops tests and the update-hermes
   flow.
4. **Speed (optional):** checkpoint/restore or a pre-warmed hermes.

Then canary, rollout, rollback plan. Estimate 3–4 weeks in total.

## Not goals of Phase 0

- No change on prod (94.247.135.159), in Druzhok's code or in hermes.
- No real bot data and no real secrets on the spike machine: synthetic
  tenants, stub endpoints, one throwaway Telegram token.
- No production firewall design (Phase 1): only the minimal default-deny the
  isolation probes need (see Network).
- No image pipeline (Phase 2) beyond a throwaway rootfs.

## Where it runs

- **Machine A:** a throwaway VM like prod: 1 vCPU, 4 GB, Ubuntu 24.04, kernel
  6.8, same provider if possible. Answers "does it work on what we have".
- **Machine B (optional):** the candidate replacement (2–4 vCPU / 8 GB VM, or
  a dedicated server, where the KVM platform is native). Runs E2, E3, E7
  timings and E9 only.
- The owner creates and pays for both and deletes them afterwards.

## Setup on the spike machine

### Software
- **runsc:** one pinned release from the official bucket, checked against its
  `.sha512`; record the version and save `runsc help` and `runsc help run`
  output. Flag names below are as of upstream master in November 2026; check
  each against the pinned release first and note any difference.
- **hermes:** copy `/data/opt/hermes-0.23.1-5` and `/data/opt/uv-python` from
  prod (code only) **to the same paths**: the venv is editable and its
  shebangs and `__editable__` finder hold absolute `/data/opt/hermes-0.23.1-5`
  paths. `/opt/hermes` is a symlink to it, as on prod.
- **apt:** the prod package set from `ops/bootstrap.sh:65-69`, for the native
  baseline.
- **rootfs:** a throwaway debootstrap minbase with the same packages, at
  `/srv/spike/rootfs` (read-only in the bundle), with `/opt/hermes` as a
  symlink to `/data/opt/hermes-0.23.1-5`.
- **docs-convert:** `ops/docs-convert` and `ops/soffice-shim` installed as
  on prod, `cleo-docs` user included; conversion runs on the host, as on
  prod.

### Tenants
- 16 tenants `bot-t01` … `bot-t16` (prod's count), dirs shaped like prod's
  (`HERMES_HOME`, `home/`, `workspace/`).
- Each has a synthetic `state.db` of prod-like size (~20 MB, WAL), a
  `MEMORY.md` and two skills.
- Its `config.yaml`, SOUL and locale files are generated on a dev machine
  with stub values: first `Runtime.Hermes.workspace_files/1` (the seed
  config), then `sync_config/2` against the tenant dir (SOUL via
  `Voice.sync_soul/2`, locales via `Locale.sync/2`, and the ~20 keys it
  patches: `mcp_servers.cleohub`, agent budgets, disabled toolsets,
  delegation, skills, `terminal.cwd`, stt, streaming, memory,
  `gateway.systemd_watchdog_seconds`).
- Two variants of each tenant's env and config: **native** keeps prod's
  `127.0.0.1` URLs; **gVisor** replaces them with the gateway IP (see
  Network). The spike records every override.
- Each has an ext4 user quota (`setquota`) as on prod (spec 2026-11-21);
  `/data` is mounted with `usrquota`.

### Stub services (on the host, reached from each netns at its gateway IP)
- An LLM stub: `/v1/chat/completions` with a canned reply that sometimes
  asks for the terminal tool; `/v1/embeddings` with fixed-size vectors (the
  dimension in `MNEMOSYNE_EMBEDDING_DIM`); `/v2/search`, `/v2/scrape`
  canned; `/mcp/cleohub` answering the MCP handshake with an empty tool
  list; `/v2/docs/convert` forwarding to the host's `ops/docs-convert`.
- Mnemosyne refuses credentialed plain HTTP to a non-loopback host
  (`ops/patch-mnemosyne.py:20`). The spike uses a spike-only patch allowing
  the gateway IP, and records that it did (Phase 1 must fix this for real).
- A Telegram stub for t02–t16 that answers every Bot API method with
  `{"ok":true,...}` and a plausible result (`getMe`, `setWebhook`,
  `setMyCommands`, `sendChatAction`, `sendMessage`, `editMessageText`, ...).
  hermes reaches it only through config.yaml
  `platforms.telegram.extra.base_url` and `base_file_url`
  (`plugins/platforms/telegram/adapter.py:3179-3182`; there is no env var):
  `127.0.0.1:<port>` in native mode, `10.77.<n>.1:<port>` in gVisor mode.
  `TELEGRAM_FALLBACK_IPS` is left out for t02–t16.
- t01 uses one throwaway token the owner creates (BotFather), revoked when
  the VM is deleted. It runs in webhook mode against real Telegram:
  `TELEGRAM_WEBHOOK_URL` is a public https endpoint on the spike VM (Caddy
  with a throwaway domain or the VM's IP certificate), served by the host
  relay, so Telegram pushes and nothing polls the token.

### Network
- Each tenant gets a netns `spike-<t>` with one veth pair, 10.77.<n>.0/30
  (host .1, sandbox .2), no shared bridge.
- A minimal nft table on the host for traffic from `vb-*` interfaces, on
  INPUT and FORWARD: first `ct state established,related accept`, then
  allow the stub ports (LLM and Telegram stubs) on the gateway IP, DNS to a
  forwarder on the gateway
  IP (dnsmasq), and for t01 only, forwarded and masqueraded 443 to
  Telegram's CIDRs (the set in `ops/nftables-druzhok.nft:29-40`); then drop.
  IPv6 dropped.
- `TELEGRAM_FALLBACK_IPS` is passed as on prod (t01 only).
- **gVisor env/config overrides** (prod hard-codes 127.0.0.1, which inside
  the netns is the sandbox's own loopback): every proxy URL
  (`OPENAI_BASE_URL`, `OPENROUTER_BASE_URL`, `STT_OPENAI_BASE_URL`,
  `FIRECRAWL_API_URL`, `MNEMOSYNE_EMBEDDING_API_URL`, config.yaml's
  `auxiliary.vision.base_url` and `mcp_servers.cleohub.url`) points at
  `10.77.<n>.1`; the Telegram stub URL as above; and
  `TELEGRAM_WEBHOOK_HOST=0.0.0.0`. These are the Phase 1 changes in
  miniature.
- Inbound: each tenant runs in webhook mode, as prod does. A small host-side
  relay POSTs updates to 10.77.<n>.2:<webhook port>, replacing Druzhok's
  `Relay.Worker`.
- runsc in `--network=sandbox` mode moves the veth's addresses and routes
  from the netns into its netstack and does not put them back. So the netns,
  veth, addresses, routes and nft rules are (re)created idempotently in the
  launcher's `ExecStartPre=` on **every** start, and removed in its
  `ExecStopPost=`. Verify the address-moving behaviour on the pinned release
  and record it as a Phase 1 requirement.
- A launcher killed by a signal leaves runsc's state file behind, and the
  next `runsc run` with the same id fails with "container already exists".
  So the launcher also runs `ExecStartPre=-runsc delete --force spike-<t>`
  (before the netns setup) and `ExecStopPost=-runsc delete --force spike-<t>`,
  with the same `--root`. E5 and E8 record whether a state file was left
  after each kill.

### Units
- **Native:** `native-hermes@<t>.service`, a copy of `ops/hermes@.service`
  with the canary sandbox drop-in, as on prod, `Slice=system-hermes.slice`.
- **gVisor:** `hermes@<t>.service`, root, `Slice=system-hermes.slice`, so
  the cgroup path `host/systemd.ex:12` reads is the same as on prod. Runs
  `runsc --host-uds=open --ignore-cgroups run --bundle /srv/spike/bundles/<t>
  spike-<t>`. Limits as on prod: `MemoryMax=1G`, `MemoryHigh=800M`,
  `CPUQuota=100%`, `CPUWeight=50`, `TasksMax=256`, `TimeoutStartSec=300`,
  `KillMode=mixed`. `ops/system-hermes.slice` installed as on prod, plus
  prod's size drop-in `system-hermes.slice.d/size.conf` (MemoryHigh=2355M,
  MemoryMax=2662M; not in the repo), so the slice ceiling fits a 4 GB
  machine. On machine B the drop-in is scaled to its RAM; record the values.
  A second variant with `--systemd-cgroup` is used in E4 only.
- Never run the native and gVisor unit of a tenant at once.

### Bundle (one per tenant, generated by a spike script)
- **Cold:** `process.user` = the tenant's uid/gid, no supplementary groups,
  empty capabilities, `noNewPrivileges`; `process.args` = hermes.
- **Warm:** `process.user` = root inside the sandbox, with only
  `CAP_SETUID`, `CAP_SETGID`, `CAP_KILL`, `CAP_DAC_READ_SEARCH`;
  `process.args` = the supervisor, which starts hermes as the tenant uid
  with groups and capabilities dropped and `no_new_privs` set (see below).
- `process.cwd` = the workspace dir. `process.env` = the native unit's
  `Environment=` lines (`HOME`, `PATH`, `MALLOC_ARENA_MAX=2`, ...) plus the
  variables `host/systemd.ex` writes to `<bot>.env`, with stub values and
  the gVisor overrides above.
- **Cold notify:** `process.env` also sets `NOTIFY_SOCKET=/run/systemd/notify`
  and `WATCHDOG_USEC=120000000` (systemd sets these on the main process,
  which is now runsc, so the bundle must carry them); the bundle bind-mounts
  only that socket. Record whether the pinned runsc forwards
  `NOTIFY_SOCKET` by itself.
- Mounts: rootfs ro; `/data/opt/hermes-0.23.1-5` and `/data/opt/uv-python`
  ro at their own paths; the tenant dir rw at its prod path; `/tmp` and
  `/var/tmp` as a per-tenant disk-backed bind of
  `/data/spike-tmp/<t>` (like the native unit's `PrivateTmp=yes`), and
  `/dev/shm` as a 64 MiB tmpfs. E3 and E7 record how much of the unit's
  memory is tmpfs. Warm only: a 1 MiB tmpfs at `/run/hermes` for hermes's
  private notify socket (the rootfs is read-only and runsc adds no overlay
  for a read-only root).
- **Helpers via `runsc exec`** (sqlite-copy, panel-save, the MemoryStore
  writer, the probe) always run with an explicit exec process JSON: the
  tenant uid/gid, no supplementary groups, empty capabilities,
  `noNewPrivileges`, the tenant env and cwd. In warm mode a bare
  `runsc exec` would inherit the supervisor's root and capabilities, and
  panel-save refuses a `MEMORY.md` whose owner differs from its euid
  (`priv/panel-save/save.py:136`). Only `supervisorctl` runs as root.
- `linux.namespaces[].path` = `/run/netns/spike-<t>`.

### Lifecycle design under test

Two modes, both measured; Phase 0 picks one.

- **Cold:** a sleep stops the unit; a wake starts the unit (new sandbox).
  hermes talks to systemd's notify socket directly (the host socket bound in,
  `--host-uds=open`), as today.
- **Warm:** the unit and sandbox stay up through sleeps; only hermes stops.
  hermes must not own the unit's notify socket, because its `STOPPING=1`
  (`gateway/systemd_notify.py:117-119`) would stop the whole unit, nothing
  sends `WATCHDOG=1` while it is stopped, and systemd ignores a second
  `READY=1`. So:
  - a **supervisor** is the container's PID 1 (a spike script, about 100
    lines of Python), running as root inside the sandbox with the four
    capabilities above. It alone holds the host notify socket, bound in at
    `/run/spike-host/notify` (mode 0700 root, so hermes cannot reach it). It
    sends `READY=1` once it is up, and `WATCHDOG=1` itself on a timer while
    it is healthy, whether hermes runs or not.
  - hermes runs as the tenant uid (setgroups to none, setresgid/setresuid,
    capabilities cleared, `PR_SET_NO_NEW_PRIVS`). The supervisor gives it a
    private notify socket (`NOTIFY_SOCKET=/run/hermes/notify`, bound by the
    supervisor under `seteuid(tenant)` so the tenant owns it) and
    `WATCHDOG_USEC=120000000` in its env. hermes's `notify()` swallows a
    refused connect (`gateway/systemd_notify.py:27`), so the supervisor logs
    the first datagram it gets, and E5 checks that line. It relays
    hermes's `READY=1` to the state file (below), treats `STOPPING=1` as
    "hermes going to sleep", and checks hermes's watchdog pings, restarting
    hermes if they stop.
  - **awake/asleep** is no longer the unit's state: the supervisor writes
    `/run/spike-host/state` (a bind of host `/run/spike/<t>/`, mode 0700
    root inside and out) with `asleep|starting|ready|stopping` and hermes's
    pid. This stands in for what `Host.Systemd.status/1`, `holding_units/0`
    and `Lifecycle` read today; Phase 3 must change those.
  - **commands** come in via `runsc exec <t> supervisorctl start|stop`.
  - **per-start env:** on `start`, the supervisor reads
    `/run/spike-host/env` (root-written on the host, mode 0600 root) and
    passes it to hermes, so a changed secret or group list reaches the new
    hermes without a new sandbox.
  - E6 probes from hermes's uid that it cannot signal or ptrace the
    supervisor, read the env file, write the state file or send to the host
    notify socket.

## Experiments

Modes: **native** (today's unit), **cold**, **warm**, and
**restore** (E2 only). n = 100 unless stated. Report p50 and p95. Every
threshold applies to **the machine under test**. Record `pids.peak` and
`memory.peak` of the unit in every experiment.

### E1 Storage and file consistency
- **Cross-boundary locks** (to document the failure): a host `sqlite3`
  holds `BEGIN EXCLUSIVE` on a tenant DB while a writer inside tries to
  write, and the reverse. Record whether either blocks.
- **MAP_SHARED:** host and sandbox map the same file; each writes, the other
  reads. Record visibility both ways.
- **The real pattern:**
  - A writer inside commits 10,000 rows with increasing ids, WAL with
    checkpoints, and logs each id when the commit returns.
  - At the same time, inside the same sandbox via `runsc exec`: 100 runs of
    `sqlite-copy`, and 100 `panel-save.py` edits of `MEMORY.md`.
  - At the same time, inside: a second process appends to `MEMORY.md`
    through hermes's `MemoryStore` (holding its lock).
  - 20 forced kills of the writer.
- **Pass:**
  - every copy passes `pragma integrity_check` and holds every id the
    writer logged as committed before that copy started;
  - after each forced kill, the live DB holds every id logged before the
    kill;
  - panel-save refuses exactly the edits whose base hash went stale
    (count them), and no `MemoryStore` append or accepted edit is lost.
- **Plain files across the boundary:**
  - With the sandbox running, replace `config.yaml` and `SOUL.md` from the
    host by atomic rename, as tenant-fs does (`tenant_fs.py:257`). Warm-start
    hermes and check it read the new bytes.
  - hermes rewrites `gateway_state.json` atomically inside; the host reads
    it. Measure how long until the host sees the new content.
  - Record the mount's file-access mode. Repeat with directfs on and off.
  - **Pass:** config.yaml and SOUL.md written before a warm start are read
    by that very start; the host sees a new `gateway_state.json` within 1 s
    (`lifecycle/idle.ex:159-168` relies on it).
- **Disk quota:**
  - Files written inside are owned by `bot-t01` on the host, and
    `repquota` charges them to it.
  - A write past the hard limit gets `EDQUOT` inside, and the sandbox keeps
    running.
  - Directfs on and off.
  - **Pass:** all three hold.

### E2 Wake time
- **Cold:** unit start to READY. **Warm:** `supervisorctl start` to
  hermes's READY in the state file. **Restore:** `runsc checkpoint` of a
  sandbox with hermes ready, then `runsc restore` to the first answered
  update.
- Native baseline the same way (unit start to READY).
- Profile hermes's imports once (`python -X importtime`) inside and outside.
- **Pass:**
  - warm p95 ≤ 2× native and ≤ 30 s;
  - cold p95 ≤ 60 s, well under `TimeoutStartSec=300`;
  - no plugin timeout in either mode.
- **Restore** is a bonus: record time, snapshot size, and whether hermes
  reconnects to Telegram and the stubs after restore.

### E3 Memory and capacity
- Per sandbox: an empty warm sandbox (supervisor only), one that has run
  hermes and gone back to sleep, an awake bot idle, and an awake bot during a
  turn with tools.
- **The fleet:**
  - Warm: 16 sandboxes, 13 asleep (some of which ran hermes before) and 3
    awake.
  - Cold: 3 awake units.
  - Each plus one docs conversion running `ops/docs-convert` on the host.
  - Host `MemAvailable`, PSI, swap; `system-hermes.slice` limits as on
    prod.
- The per-sandbox figures are measured once with `MemoryHigh`/`MemoryMax`
  raised to `infinity` (recording `memory.peak` and PSI), so the limit does
  not cap what it judges. The fleet run uses prod's limits.
- Memory is judged as **non-reclaimable**: `memory.stat` anon + shmem (the
  sentry's memfd is shmem), cross-checked by `memory.current` right after
  writing to `memory.reclaim`. File cache is recorded separately.
- **Pass:**
  - per bot unlimited non-reclaimable peak ≤ 800 MiB;
  - in the fleet run of the mode under test, the host keeps ≥ 512 MiB
    available, with zero OOM kills;
  - in warm mode, non-reclaimable memory goes back after hermes stops:
    within +50 MiB of the empty level within 60 s.
  - If warm fails only on the fleet total, record the formula (empty cost ×
    asleep + awake cost × awake) and what machine it needs.

### E4 Cgroups and memory limits
- **With `--ignore-cgroups`:**
  - Placement: the unit's `cgroup.procs` (at the `host/systemd.ex:12` path)
    holds the launcher, sentry and gofer, and nothing of the sandbox is
    elsewhere.
  - Accounting: from an idle sandbox, allocate and touch 500 MiB inside;
    `memory.current` grows by 500 MiB ± 10%. A CPU burn inside makes
    `cpu.stat usage_usec` grow at about the burn rate. `runsc usage` is
    recorded for information only.
  - Ceiling: a memory hog inside pushes the unit past `MemoryMax`. Under
    gVisor the host kernel picks a host process (likely the sentry), so the
    whole sandbox may die. Record which: the hog only, hermes too, or the
    whole sandbox. E1's committing writer runs during this.
- Record what `/proc/meminfo` shows inside in this mode, and with
  `--systemd-cgroup` (and which cgroup path that uses).
- Inside, with the default and with the v2 in-sandbox cgroup option: record
  which of `memory.max`, `memory.high` and `memory.stat` exist, and what
  `gateway/agent_cache_pressure.py` uses. Then set
  `agent.agent_cache.memory_high_mb` and check hermes uses it.
- **Pass:**
  - placement and accounting as above;
  - the OOM stays within the offending sandbox, neighbours are unaffected,
    the unit restarts within 30 s, and the live DB holds every id logged
    before the OOM;
  - hermes's cache limit can be set either from cgroup files or from
    config.
  - Killing only the hog (guest-side enforcement) is not required; if it is
    wanted later, it is a separate mechanism to design.

### E5 Ready and watchdog
- **Cold:** hermes's `READY=1` and `WATCHDOG=1` reach systemd through
  `--host-uds=open` with `NotifyAccess=all`; record the pid systemd
  attributes them to. `kill -STOP` hermes: the watchdog fires within 150 s
  and the unit restarts cleanly.
- **Warm:**
  - The unit becomes active on the supervisor's `READY=1`.
  - hermes stays stopped for 2 hours (longer than `WatchdogSec=120` and
    `TimeoutStopSec`): the unit stays active and is never killed.
  - A wake in the same sandbox then works.
  - `kill -STOP` of hermes while awake makes the supervisor restart hermes
    within 150 s.
  - `kill -STOP` of the supervisor makes systemd's watchdog restart the
    unit.
- **Pass:** all of the above, for the mode being chosen.

### E6 What the bot can see
- A probe script run inside as the bot writes one JSON report:
  - `uname -a`, hostname, `/etc/passwd`, `/etc/group`
  - `/proc/{meminfo,cpuinfo,mounts,self/mountinfo,net/*,stat,uptime}`
  - the `/sys` tree listing, `df`, `statfs` of each mount, env
  - `ls -R` of `/` to depth 3, `dmesg`
  - DNS lookups of the other tenants' names
- **Phase 0 allowlist:** the bot's own tenant path and name, the hermes
  tree and uv-python, the rootfs contents, the stubs' addresses.
- Findings are sorted into three lists:
  - **names a neighbour or a host service outside the allowlist** (gates);
  - **names Druzhok** (env names like `DRUZHOK_GROUP_CHATS`, the fork's
    strings, patch comments): Phase 2 fixes it, does not gate;
  - **fingerprints** (CPU model, kernel string, disk size and free space):
    accepted or to fix in Phase 1–2, does not gate.
- **Pass:** the first list is empty.
- **Network probes:** connects from inside to each other tenant's
  10.77.<n>.2, to every listening host port (sshd included) on the gateway IP
  and other host addresses, and over IPv6.
- **Pass:** every connect outside the allowed stub ports, DNS and (for t01)
  Telegram is refused or dropped. This tests the minimal table above, not
  Phase 1's final one.

### E7 Compatibility
- Inside, as the bot:
  - ffmpeg transcode of an OGG voice note, ffprobe
  - `pdftotext`, `pdftoppm`, ghostscript
  - `git` commit in a checkpoint repo, `sqlite3`
  - the agent terminal (bash with a pty), `setsid`
  - psutil `children()`, `create_time()` and `virtual_memory()`
  - hermes's `systemd-run --user --scope` probe falling back
  - `soffice` through the shim to the stub's `/v2/docs/convert`
- One full hermes turn against the stubs that uses the terminal, search and
  embeddings.
- Webhook inbound: 1,000 relayed updates; success rate and relay latency.
- **Pass:**
  - all of the above work;
  - each tool's p95 ≤ 2× native;
  - webhook success 100%, with latency p95 ≤ 2× native;
  - `pids.peak` stays ≤ 60% of `TasksMax`.

### E8 Lifecycle and faults
- **Sleep/wake:** 100 cycles in the chosen mode, with sleeps of 1–10 minutes
  and 5 of 2 hours.
  - No orphan process (`runsc ps`), no duplicate hermes.
  - The `runsc ps` idle count is right while a terminal worker runs.
- **Env:** between warm cycles, change one env value and the tenant key in
  `/run/spike/<t>/env`. The next hermes sees both.
- **Graceful stop:** `systemctl stop` and `systemctl restart` during a
  turn. hermes gets SIGTERM, logs a clean shutdown with the session flushed
  within `TimeoutStopSec`, and the exit status is recorded. Also check that
  `runsc` passes the signal to the supervisor and the supervisor to hermes.
- **Faults:**
  - Kill each of: the launcher, the sentry, the gofer, the supervisor,
    with E1's committing writer running, directfs on and off. Record what
    systemd does and how long cleanup takes; the live DB holds every id
    logged before the kill.
  - Reboot: the units and `spike-net@` come back, with no stale netns or
    sandbox state.
- **Pass:**
  - zero orphans and zero duplicate hermes across all cycles;
  - `runsc ps` of an awake idle bot shows exactly hermes (cold) or
    supervisor + hermes (warm), and the count rises while a terminal worker
    runs;
  - cleanup ≤ 10 s, neighbours unaffected, no committed id lost;
  - the env change is seen;
  - graceful stop drains within `TimeoutStopSec`.

### E9 Platform and file access (machine A and B)
- systrap vs KVM (where `/dev/kvm` works), directfs on vs off: rerun E2
  warm and cold and the E7 timings for each.
- It only picks the flags: record which combination to use, and the
  security note for directfs. It has no pass line.

## Results and decision

- Results go to `docs/superpowers/specs/2026-11-28-gvisor-phase0-results.md`:
  versions, flags, every number, every failure with its log line.
- Spike scripts go to `ops/spike/gvisor/` (never installed on prod).
- **Order:** the mode-independent experiments (E1 locks, MAP_SHARED, real
  pattern, quota; E4; E6; E7) run once. E2, E3, E5 and E8 run in warm mode
  first, then in cold mode. Warm's E1 plain-file check runs with warm.
- **Mode:** warm if E5 warm, E8 warm and the E1 plain-file check pass on
  machine A, and E2 warm and E3 warm pass on the machine under test;
  otherwise cold, judged against its own complete gates.
- **Go** to Phase 1 if, in the chosen mode:
  - E1, E4, E5, E6, E7 and E8 pass on machine A;
  - E2, E3 and E7 timings pass on the machine the owner picks.
- **Stop or rethink** if any of these fails:
  - E1's real pattern (no safe way to back up an awake bot);
  - E1 quota (no disk limit);
  - E4's OOM containment (no memory ceiling);
  - E6's first list (the goal itself);
  - E2 or E3 on every machine tried.
- **Fix and rerun** if one of these fails on something a Phase 1–3 change
  can own. Name that change and its phase in the results, with how it will
  be tested:
  - E1 plain files: Phase 3 (mount modes, or tenant-fs through `runsc exec`);
  - E4 placement or accounting, the cache limit: Phase 3;
  - E5: Phase 3 (supervisor or notify path);
  - E6 network probes: Phase 1 (firewall);
  - E7 compatibility: Phase 2 (image) or Phase 3;
  - E8: Phase 3.
- **Bigger machine** if only E2, E3 or E7 timings fail on A and pass on B.

## Effort

About 4–5 days on machine A, plus 1 day per extra machine.

## Risks of the spike itself

- **Synthetic tenants can miss a prod-only pattern.** Use prod-sized DBs and
  a config from `workspace_files/1` plus `sync_config/2`. No real data.
- **runsc flags differ between releases.** Pin one and save `runsc help`.
- **The spike-only Mnemosyne patch hides that gap.** It is recorded, and
  Phase 1 owns the real fix.
- **The supervisor is spike code.** If warm mode wins, Phase 3 rebuilds it
  properly, with tests.
