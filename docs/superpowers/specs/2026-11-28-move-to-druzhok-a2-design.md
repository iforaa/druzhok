# Move Druzhok from cleo-demo to druzhok-a2

**Date:** 2026-11-28
**Status:** draft plan, review rounds 1–3 fixed

## Goal

Move everything that runs on **cleo-demo** (`192.168.0.145`, public
`94.247.135.159`, 1 vCPU / 4 GB, Xeon E5-2699 v4) to **druzhok-a2**
(`192.168.0.190`, ps.kz High-frequency A2, Ryzen 9 9950X host shown as
"AMD EPYC-Genoa", 4 vCPU / 23 GB / 438 GB local RAID, Ubuntu 24.04,
rented 2026-11-28), with one short downtime window and a rollback at every
step. Then retire cleo-demo. Python is ~4x faster per core on the new box
(measured: 20M-step loop 3.02 s → 0.75 s; stdlib imports 0.15 → 0.04 s).

The move changes nothing about how bots run: same code, same hermes, same
unit files as cleo-demo has live. alpha-eridanus (`195.49.213.8`,
ruoc-gateway) is not touched.

## What moves

Inventory of cleo-demo taken 2026-11-28 (read only).

| Piece | Where on cleo-demo | Notes |
|---|---|---|
| Druzhok app | `/data/druzhok-app` (123 MB), `~/druzhok` link | compiled on the new box |
| Druzhok DB | `/data/druzhok/druzhok.db` (91 MB) | final copy with everything stopped |
| Bots | `/data/tenants/*` (1.2 GB, 16 bots), `/etc/druzhok/<bot>.env` ×18 | uid-owned, quotas |
| Hermes runtime | `/data/opt/hermes-0.23.1-5`, `/data/opt/uv-python`, `/opt/hermes` link | only the live version |
| Erlang/Elixir | `/data/home-ubuntu` (asdf, hex, mix; 507 MB) | erlang 28.5.0.8, elixir 1.19.7-otp-28 |
| Fetch worker | `/opt/druzhok-fetch` (venv, 135 MB) | path-bound venv, same path |
| Root helpers | `/usr/local/sbin/{druzhok-ctl,druzhok-backup,backup-mirror}`, `/usr/local/lib/druzhok/*`, `/usr/local/bin/{soffice,libreoffice,uv,uvx}` | bootstrap installs them from `ops/` |
| Units | live `/etc/systemd/system/hermes@.service` + `hermes@.service.d/size.conf`, `hermes@igorhermes.service.d/sandbox.conf` (canary), `system-hermes.slice` + `.d/size.conf`, `druzhok.service`, `druzhok-backup{,-db}.{service,timer}`, `backup-mirror.{service,timer}` | copied from cleo-demo, not from `ops/` |
| Caddy | `/etc/caddy/{Caddyfile,env,druzhok-edge.caddy}`, `caddy.service.d/{env,restart}.conf`, `/var/lib/caddy` (certs) | Caddy with the cloudflare module |
| Firewall | nft tables `druzhok`, `host_input`, `cleo_egress`, `f2b-table`; `/etc/nftables.conf`, `/etc/nftables.d/` | `cleo_egress` was made by hand: saved to a file in A2 |
| Backups | restic to Beget S3 (`/etc/druzhok/backup-password`, `backup-s3.env`), `/etc/backup-mirror.env` (rclone), state in `/var/lib/druzhok-backup`, `/var/lib/backup-mirror` | the timers run on one box only, ever |
| Cleo Code demo | `cleocode.service` (opencode as `cleo`), `pairvend.service` (`/opt/pairvend`, `/etc/pairvend.env`, `:8090` → `demo.oldey.dev`), `/home/cleo`, `/usr/local/bin/opencode` | not Druzhok, but cleo-demo cannot be retired without it |
| Host bits | fail2ban, auditd, tuned, unattended-upgrades, rclone; other packages per the A2 lists | |

Not moved: `/data/backups` (1.9 GB of older local copies: stays on cleo-demo
until the owner decides), old hermes trees, `/data/opt/uv-cache`, the gVisor
spike (`/usr/local/lib/druzhok-spike`, `/data/spike`).

## Decisions (defaults; the owner can change them)

1. **Keep the public IP.** Move the floating IP `94.247.135.159` from
   cleo-demo to druzhok-a2 in the ps.kz console. DNS on Cloudflare, Telegram
   webhooks (`druzhok.oldey.dev`), ruoc-gateway's view of Druzhok and the
   deploy recipe in `CLAUDE.md` all stay as they are. Fallback if ps.kz cannot
   move it: a new floating IP plus new A records for `druzhok.oldey.dev` and
   `demo.oldey.dev` (TTL lowered a day ahead).
2. **`/data` is an ext4 image file with the `quota` feature**, mounted with
   `usrquota`: `druzhok-ctl`'s `quotas_on` needs both, and the new root
   filesystem has neither (one 438 GB partition, no second disk). A sparse
   300 GB file on the local RAID costs nothing and can grow with `resize2fs`.
   Alternative: a ps.kz network disk as `/dev/sdb` (extra cost, slower).
3. **Same numeric uids and gids for every account that owns files**, created
   before any package is installed. Bot uids 976–996 overlap the range Ubuntu
   gives to new system accounts; the fresh box already holds 989, 991, 992,
   997, 998 for the same system accounts as cleo-demo, so the bot numbers
   are free there today.
4. **The Cleo Code demo moves too**, in the same window.
5. **No sandbox change rides along.** cleo-demo's live `hermes@.service` and
   the igorhermes canary drop-in are copied as they are, over what bootstrap
   installs from `ops/`. Rollout step 5 of the sandbox (all bots) stays a
   separate change, before or after the move.
6. **The hostname** becomes `druzhok-a2`. restic snapshots then carry a new
   host; the old host's snapshots are pruned once by hand (`restic forget
   --host cleo-demo …`) after the old box is gone.
7. **Freeze from A4 until cleo-demo is deleted (D3):** no Druzhok deploy, no
   hermes update, no `/etc` edit and no bot creation or deletion, on
   whichever box is live. Up to C this keeps the copy in step; after C it
   keeps the rollback to cleo-demo valid. C3 still re-copies the pieces a
   freeze could miss, and C2 checks. If the freeze must end early, the
   rollback window ends with it. Creation is switched off for real: `sudo
   ops/druzhok settings set bot_creation=closed` in A4 (the setting travels
   with the DB through C3 and a rollback; reopened in D3). Deletion has no
   switch: owners can still delete a bot from the panel, and the C2 account
   diff on whichever box is left is the guard.

## A. Prepare druzhok-a2 (no downtime)

1. Accounts first, before anything installs a package: `groupadd -g` /
   `useradd -r -u -g -M -d -s` for every `bot-*`, `druzhok` (979/973),
   `cleo-docs` (982/976), `caddy` (999/988) and `cleo` (1001/1002), copied
   from cleo-demo's `/etc/passwd` and `/etc/group` (each id checked free
   right before). Check: `getent passwd` and `getent group` match line by
   line for those names. Then `apt full-upgrade` to cleo-demo's kernel line
   (6.8.0-151), reboot, re-check the accounts. Set the hostname. The box has
   no floating IP and only SSH through cleo-demo.
2. Lists from cleo-demo, read only:
   - `/etc` hand edits: `dpkg --verify` plus `/etc` files no package owns;
     decide per file (copy, regenerate from `ops/`, or drop);
   - packages: `apt-mark showmanual` on both boxes, diff; and `ls
     /usr/local/bin /usr/local/sbin /usr/local/lib`;
   - nft: `nft list tables`; save any table not in `/etc/nftables.d/`
     except fail2ban's `f2b-table` (fail2ban recreates it) — at least
     `cleo_egress` — with `nft list table inet <t>` to a file there, on
     cleo-demo first, so both boxes load it the same way;
   - scheduled work and state outside `/etc`: user crontabs (none on
     2026-11-28), `/root` and `/home/ubuntu` (`.ssh`, `.step`, `.hermes`,
     `~/backups`, `~/druzhok.old-ubuntu-20261116`); decide per item;
   - cleo-demo's ps.kz security-group rules (for C4).
3. `/data`: sparse file `/var/lib/druzhok-data.img`, made under `umask 077`
   (`install -m 0600 -o root -g root /dev/null …` then `truncate -s 300G`),
   `mkfs.ext4 -O quota -L druzhok-data`, fstab `loop,usrquota,nofail`,
   mount. Checks: `stat -c '%a %U %G'` is `600 root root` (**a readable image
   gives any bot every tenant's data and every token via `debugfs`**: on
   cleo-demo `/data` is a root:disk 0660 block device, and the live
   `hermes@.service` does not hide `/var`); `tune2fs -l` shows `quota`;
   `findmnt` shows `usrquota`.
4. Secrets, root to root, never printed, **with modes and owners kept**:
   `sudo tar -cpf - --numeric-owner …` on cleo-demo piped to `sudo tar -xpf -
   --numeric-owner` on druzhok-a2 (the same method in C3): `/etc/druzhok/`
   **except `backup-s3.env` and `backup-password`** (those come in C3, so
   bootstrap cannot start the backup timers), `/etc/caddy/env`,
   `/etc/caddy/druzhok-edge.caddy`, `/etc/pairvend.env`. `/etc/backup-mirror.env`
   also waits for C3. **`druzhok.env` must be in place before bootstrap**, or
   bootstrap mints a new `SECRET_KEY_BASE`. Check: `stat -c '%a %U %G %n'`
   of every copied file equals cleo-demo's (`<bot>.env` 0600 root:root,
   `druzhok.env` 0640 root:druzhok, `/etc/caddy/env` 0600,
   `druzhok-edge.caddy` 0640 root:caddy): the live `hermes@.service` does not
   hide `/etc/druzhok` or `/etc/caddy`, so a loose mode hands every bot all
   tokens. Then `sudo ops/druzhok settings set bot_creation=closed` on
   cleo-demo (Decision 7).
5. Trees: rsync `--numeric-ids` of `/data/opt/hermes-0.23.1-5`,
   `/data/opt/uv-python`, `/data/home-ubuntu`, `/data/druzhok-app`,
   `/opt/druzhok-fetch`, `/opt/pairvend`, `/home/cleo`,
   `/usr/local/bin/opencode`. Links: `/opt/hermes` →
   `/data/opt/hermes-0.23.1-5` **and `/data/opt/hermes` →
   `hermes-0.23.1-5`**: bootstrap looks only at `/data/opt/hermes` and would
   otherwise clone and build a second hermes.
6. Packages bootstrap does not install, from the A2 list: at least
   `rclone`, `fail2ban`, `auditd`, `tuned`.
7. `sudo bash /data/druzhok-app/ops/bootstrap.sh`. Check afterwards: it
   reached "bootstrap done"; no `git clone` ran (`/data/opt/hermes` is still
   the link); `SECRET_KEY_BASE` is the copied one (compare a hash, not the
   value); `systemctl is-enabled druzhok-backup.timer
   druzhok-backup-db.timer` says disabled.
8. Over what bootstrap installed, copy cleo-demo's live files: `hermes@.service`
   and all drop-ins listed above, `system-hermes.slice`,
   `druzhok-backup{,-db}.{service,timer}`, `druzhok.service`, the Caddyfile and caddy
   drop-ins, `/var/lib/caddy`, `cleocode.service`, `pairvend.service`,
   `backup-mirror` (from `ops/`) and its units, `/etc/nftables.conf` and
   `/etc/nftables.d/*` (with `cleo_egress` from A2), the fail2ban/auditd/tuned
   files from the A2 diff. Load nftables; check that `druzhok`, `host_input`
   and `cleo_egress` exist and match cleo-demo (`f2b-table` appears only
   after fail2ban's first ban; check fail2ban with `fail2ban-client status
   sshd` instead). `daemon-reload`.
9. **Everything stays disabled**: `druzhok`, `caddy`, `cleocode`,
    `pairvend`, `druzhok-backup*.timer`, `backup-mirror.timer`. Only
    nftables (and fail2ban, auditd, tuned) run. Check with `systemctl
    is-enabled` for each.
10. `MIX_ENV=prod mix compile` as ubuntu (deploy recipe, `CLAUDE.md`).

## B. Rehearsal on druzhok-a2 (no downtime)

The danger is a second live Druzhok: the superbot and the bots' real tokens
are on the box (A4), and Druzhok starts active bots on its own. Two guards,
both needed:

- **No egress except loopback** for uids `druzhok`, `caddy`, `cleo` and
  every `bot-*` (a temporary nft table, `oif != lo drop`, keyed on a uid set
  filled from `getent passwd`), checked by a `curl` to `api.telegram.org`
  as one bot uid and as `druzhok` that must fail.
- **No bot can start:** in the rehearsal DB copy, `UPDATE instances SET
  active = 0` for every row and clear the `manager_bot_token` setting, then
  check `select count(*) from instances where active` is 0. (Sleeping rows
  still wake on queued updates or crons, and `bot_slots=0` turns queue mode
  off; neither is a guard.) A minute after druzhok starts, `systemctl
  list-units 'hermes@*' --state=active` must be empty.

1. Copy a live snapshot: `/data/tenants` (rsync) and the DB through
   `sqlite-copy`, as the nightly backup does. Apply the "no bot can start"
   change to the copy.
2. Start `druzhok` and `caddy`. Checks:
   - migrations are a no-op;
   - `http://127.0.0.1:4000/internal/status` with the FetchAuth secret
     answers, with the new host's disks;
   - through Caddy (`curl --resolve druzhok.oldey.dev:443:127.0.0.1`): `/app/`
     returns the Mini App shell, and `/internal/status` returns 404, which
     proves the allow-list.
3. One stub bot as in the gVisor spike (fake token, loopback stubs): start
   with `druzhok-ctl`, READY within the usual time, `druzhok-ctl quota`
   applied, `repquota` shows it, nft sets have all uids. Record the wake
   time. Then the host checks of `ops/smoke.sh` that need no Telegram, run
   one by one (smoke.sh itself stops at getMe on a fake token): the helpers'
   `cmp`/`stat` against `ops/` and `apps/druzhok/priv`, `panel-save
   --check`, a Cyrillic .docx through docs-convert via `druzhok-ctl exec`
   **as a real, inactive bot from the rehearsal DB** (the conversion needs
   an instances row; no start needed), a tenant-fs job, sqlite-copy on the stub's DB, `patch-mnemosyne.py
   --verify`, and the sandbox probe. Each passes as it does in smoke.sh;
   any failure is fixed before C.
4. Time the copy: `rsync --dry-run --stats` of `/data/tenants` and the DB.
5. Clean up, in this order:
   - stop `druzhok`, `caddy`, and every `hermes@*` with `druzhok-ctl stop`;
   - `druzhok-ctl destroy <stub>` and `purge`, delete its env file,
     `druzhok-ctl sync-nft`;
   - check: `systemctl list-units 'hermes@*' --state=active` is empty,
     `:4000` and `:443` are closed, `getent passwd | grep ^bot-` lists exactly
     cleo-demo's 16 bots with the same uids;
   - only then remove the egress block.
   The rehearsal data is overwritten in C3.

### B results (2026-11-28, passed)
- Snapshot: druzhok.db + 98 tenant DBs through sqlite-copy in 15 s, tenant
  tree 21 s, DBs 3 s: 39 s in all. A dry-run re-sync of an unchanged tree
  takes 1.8 s. Tenant tree owners/modes hash the same on both boxes.
- DB copy: 19 instances, 16 active before; 0 after, superbot token cleared,
  integrity ok. No `hermes@*` started on its own.
- druzhok: migrations already up; `/internal/status` answers (401 without
  the secret) with `druzhok-a2`, 4 CPUs, both disks, 19 bots, queue slots 3.
  Caddy: `/app/` 200 "Кабинет бота", `/internal/status` 404, certificate
  valid to 2027-01-29.
- **Disk limits do not move with the data**: they live in the old disk's
  quota file. DiskCheck flagged all 16 bots; `sudo ops/druzhok disk-apply`
  set them (1024 MB / 100000 files), and they stay in druzhok-a2's quota
  file. C5 runs `disk-apply` again for any change since.
- Stub bot `rstub` (copy of igorhermes, fake token, Telegram stub on
  127.0.0.1:18999, reached through a temporary accept rule in
  `inet druzhok bot_egress` for its uid only): READY in 7.1 s (prod 11–15 s),
  of which ~4 s is the blocked DoH lookup.
- smoke.sh minus its Telegram steps passed as `rstub` (awake: unit, nft,
  webhook port, listener owner, panel-save, documents, tenant-fs, view probe,
  sqlite-copy, mnemosyne patch) and as `igorhermes` (inactive: the same plus
  the Cyrillic .docx → PDF conversion). The unit view probe says "old unit"
  for the stub: only igorhermes has the sandbox drop-in, as on prod.
- Cleanup: stub destroyed and purged, rule removed, no unit active, 4000/443
  closed, `bot-*` users and the `bot_uids` set hash the same as cleo-demo,
  then the egress block was removed. `quotaon.service` fails the same
  harmless way on both boxes.

## C. Cutover window (~15 minutes, a quiet hour)

Before: confirm in the ps.kz console that the floating IP can be detached
and attached (no change made); lower the Cloudflare TTL only if the fallback
in Decision 1 is needed.

1. **cleo-demo, drain, stop and disable.** Drain first, so no reply in
   progress is cut off:
   - stop `caddy`: no new Telegram update (Telegram retries them later) and
     no new panel or `/v2/scrape` call arrives;
   - through `ops/druzhok-run.sh`, `Webhook.pause(id, :cutover, 1800)` for
     every bot, so the relay delivers nothing already queued;
   - loop over the awake bots until `Druzhok.Lifecycle.Idle.check(inst,
     only: [:acked, :turns, :proxy, :processes])` is `:idle` for each (these
     checks read the DB and the bots' own state, so they answer from a
     separate BEAM; `Druzhok.Inflight` does not). A bot that woke in the
     meantime has lifted its pause on start: pause it again and keep
     looping.
   Then stop `druzhok` (no new wakes), every `hermes@*` through
   `druzhok-ctl stop`, then `cleocode`, `pairvend`; `systemctl disable
   --now` those, `caddy`, the backup timers and
   `backup-mirror.timer`, and wait for `/run/druzhok-backup.lock` to be free
   and no `backup-mirror`/`druzhok-backup` service to be active. Disabled,
   not only stopped, so a reboot of cleo-demo brings nothing back.
2. Checks on cleo-demo: `systemctl list-units 'hermes@*' --state=active` is
   empty, `:4000` and `:443` are closed. Diff against druzhok-a2: `bot-*`
   lines of `getent passwd` / `getent group`; the **names** of the
   `<bot>.env` files and each file's `TELEGRAM_WEBHOOK_PORT` (contents
   differ legitimately: druzhok rewrites a bot's env from the DB on every
   start, and does so again on druzhok-a2); `stat` of the secrets as in A4;
   `readlink /opt/hermes`, and a hash of `/data/druzhok-app`
   minus `_build`/`deps`. Any difference: fix it on druzhok-a2 first
   (accounts with their numeric ids), or stop and roll back.
3. **Final copy**, old → new over the private network, `--numeric-ids
   --delete -aHAX`: `/data/tenants`, `/data/druzhok`, `/home/cleo`,
   `/var/lib/caddy`, `/var/lib/druzhok-backup`, `/var/lib/backup-mirror`,
   and, with the A4 `tar` method, `/etc/druzhok/*.env` again plus the backup
   secrets held back in A4: `backup-s3.env`, `backup-password`,
   `/etc/backup-mirror.env`. On druzhok-a2, clear the copied cutover pauses
   (`Webhook.resume/1` per bot) before C5.
   Checks: file count and size per tenant match; `PRAGMA integrity_check`
   on `druzhok.db`.
4. **IP**: in the ps.kz console, detach `94.247.135.159` from cleo-demo and
   attach it to druzhok-a2. Give druzhok-a2 the same security-group rules
   as cleo-demo (A2), at least TCP 22/80/443 and **UDP 443** (Caddy serves
   HTTP/3; a dropped QUIC packet stalls clients).
5. **druzhok-a2, enable and start**: `caddy`, `druzhok`, `cleocode`,
   `pairvend`; `sudo ops/druzhok disk-apply`; enable the backup timers and
   `backup-mirror.timer`.
6. Checks:
   - `https://druzhok.oldey.dev/app/` and `https://demo.oldey.dev` answer with
     valid certificates;
   - `sudo ops/smoke.sh igorhermes` (with a chat id for the delivery nudge),
     **at least 10 minutes after C5**: smoke fails on a webhook delivery
     error younger than 600 s, and the window itself makes one. Re-run once
     if the only failure is an error dated before C5;
   - `stat -c '%a %U %G' /var/lib/druzhok-data.img` is `600 root root`;
   - Telegram Web: Vasya wakes on a message and answers; the superbot
     answers; one other sleeping bot wakes through the webhook relay (with
     its owner's OK);
   - CleoHub's machine page (ruoc-gateway → `/internal/status`) shows the
     new host;
   - `repquota /data` lists the bot uids with limits; `druzhok`,
     `host_input` and `cleo_egress` exist and match cleo-demo's; the druzhok
     sets have all 16 uids; `fail2ban-client status sshd` answers;
   - `systemctl start druzhok-backup.service` and `backup-mirror.service`
     finish, and both `last-ok` files are updated;
   - no new errors in `journalctl -u druzhok` for 30 minutes.

Telegram keeps undelivered webhook updates and retries them, so messages
sent during the window arrive afterwards.

### C results (2026-11-29, done)
- Outage 10:07–10:23 UTC (Caddy stopped to services up). The drain ran its
  10 minutes without reaching idle: sokrat and stiven reported
  `active_agents=1` with no model call for 19 min and 4 h, dzharvis had a
  background process; nothing unanswered was queued, so the stop went ahead.
- Final copy 8 s; tenants, `/data/druzhok`, `/home/cleo`, caddy, backup
  state and secrets hash the same on both boxes; DB integrity ok.
- druzhok-a2 joined security group `ssh_www` (TCP 22/80/443, shared with
  alpha-eridanus, rules unchanged: no UDP 443, as before). IP moved.
- Checks: `/app/` 200 with valid cert, `/internal/status` 404 outside;
  dzharvis woke and acked 8 updates; disk limits, nft tables and bot sets as
  on cleo-demo; fail2ban on; image 600 root; backup snapshot saved and
  backup-mirror ok; `smoke.sh igorhermes` SMOKE OK (getMe, webhook, scrape).
- The Sunday prune failed on a stale restic lock left by a manual
  `restic snapshots` on cleo-demo (2026-11-25); `restic unlock` removed it.
- An ssh-keyscan from the operator's IP got it banned by fail2ban (1 h, all
  ports); it was lifted from inside through alpha-eridanus as a jump host.

## Rollback

- **Before C4:** on cleo-demo, `systemctl enable --now` `druzhok`, `caddy`,
  `cleocode`, `pairvend`, the backup timers and `backup-mirror.timer`.
- **After C4**, the mirror of C1, C3 and C5:
  1. on druzhok-a2: the C1 drain (stop caddy, pause, the `Idle.check`
     loop), then `systemctl disable --now` `druzhok`, `caddy`,
     `cleocode`, `pairvend`, the backup timers and `backup-mirror.timer`;
     stop every `hermes@*` with `druzhok-ctl stop`; wait for the backup
     lock; run the C2 checks, with any difference fixed on **cleo-demo**
     (under the freeze there should be none);
  2. copy back, new → old, the same rsync: `/data/tenants`, `/data/druzhok`,
     `/home/cleo`, `/var/lib/caddy`, `/var/lib/druzhok-backup`,
     `/var/lib/backup-mirror`;
  3. move the IP back (or the DNS records, if the fallback was used);
  4. on cleo-demo: clear the cutover pauses, then the "before C4" step.

## D. After

1. cleo-demo stays shut down, not deleted, for 7 days. (Check whether ps.kz
   still bills a stopped server; if it does, the 7 days still stand.)
2. Update `CLAUDE.md` (server section: name, size, `/data` image file),
   `ops/bootstrap.sh` (the image-file `/data`, the fixed-uid accounts,
   `HERMES_DIR` from `/opt/hermes`, backup timers left off until asked), memory.
3. With the owner's OK: delete cleo-demo and its 30 GB disk; decide on
   `/data/backups`; prune the old host's restic snapshots. Reopen bot
   creation (`bot_creation` back to its earlier value) and end the freeze.

## Risks

| Risk | Guard |
|---|---|
| Two Druzhoks live at once, Telegram updates split | B: egress block + every row inactive + no superbot token + checked cleanup before the block goes; C1 disables before C5 starts; rollback disables on the side it leaves |
| The `/data` image readable by bots | A3 makes it 0600 root; A3 and C6 check |
| A reply in progress lost at cutover or rollback | C1 stops Caddy, pauses for 30 min, and loops `Idle.check` until idle; the rollback runs the same drain |
| Secrets copied with loose modes | A4 `tar -p --numeric-owner`; A4 and C2 compare `stat` |
| A bot created or deleted during the freeze | `bot_creation=closed`; C2 account diff |
| Two hosts write the restic repo | backup secrets reach druzhok-a2 only in C3; A7 and A9 check the timers are disabled; C1 waits for running backups |
| uid mismatch: files, quotas or nft sets point at the wrong bot | A1 fixed numbers before packages; freeze; C2 diffs accounts; B5 removes the stub |
| New `SECRET_KEY_BASE` logs everyone out, breaks signed links | A4 copies `druzhok.env` before bootstrap; A7 compares |
| bootstrap builds a second hermes or stops half way | A5 `/data/opt/hermes` link; A7 checks it finished |
| Quotas silently off on the new `/data` | A3 checks; B3 sees `repquota` |
| Off-site mirror silently stops | A6 installs rclone; C3 copies its state; C6 runs it |
| Host firewall or demo egress rules missing | A2 saves hand-made tables; A8 copies them; C6 compares `nft list tables` |
| Code, hermes or settings drift after A, or after C during the rollback window | freeze until D3; C2 compares versions and the app tree; C3 re-copies `druzhok.env` |
| A host-level piece broken but HTTPS fine | smoke.sh's offline checks in B3, full smoke.sh in C6 |
| HTTP/3 blocked at the cloud edge | C4 copies cleo-demo's security-group rules, UDP 443 included |
| ps.kz cannot move the floating IP | checked before the window; DNS fallback in Decision 1 |
| SSH host key for `94.247.135.159` changes | expected: remove the old `known_hosts` line once |
