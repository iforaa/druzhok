# gVisor Phase 0 — results of the partial spike on prod (2026-11-28)

The owner chose to run a safe subset of `2026-11-28-gvisor-phase0-spike-design.md`
on prod instead of a throwaway VM, using only igorhermes (Vasya). The heavy and
fault experiments (16-sandbox fleet, OOM hog, 10k-commit stress, sentry/gofer
kills, warm mode with a supervisor, checkpoint/restore) were **not run**.

## Setup
- runsc `release-20261123.1` (tarball, sha512 checked) in
  `/usr/local/lib/druzhok-spike/`; state in `/run/druzhok-spike`; units in
  `/run/systemd/system/spike*` (gone on reboot), `spike.slice` CPUWeight=20.
- Host: 1 vCPU, 3.9 GB, kernel 6.8.0-151, systemd 255; platform systrap
  (default), directfs default.
- A copy of Vasya's dir (DBs via sqlite-copy) with fake keys and loopback stubs
  for the LLM proxy and the Telegram Bot API; `--network=none`; cold mode only
  (hermes as the container's process, no supervisor); `--ignore-cgroups`,
  `--host-uds=open`; rootfs = host `/` read-only with the canary drop-in's masks.
- Native baseline: the same copy under today's unit sandbox + PrivateNetwork.
- Real Vasya's dir: 0 files changed across all stub runs.

## Numbers
| | native | gVisor |
|---|---|---|
| start to READY, n=5 (median, range) | 15.5 s (15.1–15.7) | 18.9 s (17.8–23.4) |
| ...of which the same Telegram DoH wait | ~10 s | ~10 s |
| anon+shmem after 30 s | 245 MB | 268 MB |
| threads (unit tasks) | 21 | 44 |
| `import gateway.run` | 1.6–1.8 s | 2.7 s |
| ffmpeg opus 3 s / ffprobe | 0.14 / 0.07 s | 1.0–2.5 / 0.26 s |
| gs / pdftotext / pdftoppm | 0.10 / 0.02 / 0.04 s | 0.23 / 0.08 / 0.15 s (first pdftoppm 50 s: font cache) |
| git commit / setsid / bash | 0.02 / 0.00 / 0.01 s | 0.10 / 0.05 / 0.10 s |

Each new process costs roughly 50–100 ms more under gVisor on this host.

## Findings
1. **SQLite locks are not shared across the boundary** (E1): host held
   `BEGIN EXCLUSIVE`, the sandbox wrote at once, and vice versa; both holders'
   commits then failed with `disk I/O error`. Inside one sandbox locks work.
   All DB access of an awake bot must go through `runsc exec`.
2. **hermes thinks it is already running** on every restart: in the sandbox it
   is PID 1 with `start_time` 0, and `gateway_state.json` from the previous run
   (even after a clean stop) names pid 1. Spike workaround: remove
   `gateway.lock`/`gateway.pid`/`gateway_state.json` in ExecStartPre. Phase 3
   must fix it in hermes or the supervisor.
3. **hermes sees gVisor mounts as `9p`** and logs "existing WAL-mode database
   is on a cross-VM filesystem" for every DB; it keeps existing WAL DBs and
   would refuse WAL for new ones (`hermes_state_wal.py:184`).
4. **No init:** hermes as PID 1 warns that orphans are never reaped.
5. **`/sys/fs/cgroup` is empty** inside (default in-sandbox cgroups);
   hermes's cache sizing falls back.
6. **`--ignore-cgroups` shows host RAM** in `/proc/meminfo` (4 GB).
7. Bundle detail: `/tmp`, `/var/tmp`, `/dev/shm` tmpfs need mode 1777.
8. Files written inside are owned by the bot uid on the host; quota counts
   them.
9. READY and WATCHDOG reach systemd through `--host-uds=open` with
   `NotifyAccess=all`.

## What the bot sees (E6, inside, as the bot)
- Hidden: other bots' sockets (`/proc/net/unix` lists only its own), ARP
  (empty), host name (`bot`), host kernel (`4.19.0-gvisor`), CPU model
  (`unknown`), host uptime (sandbox uptime), other tenants, Druzhok's code,
  `/etc/druzhok`, `/var/log`.
- Still visible (Phase 2): 16 `bot-*` users in `/etc/passwd`, `/opt`
  (`cleocode`, `pairvend`), `/data/opt` build names, host RAM total, host disk
  size; dmesg is gVisor's own.

## Telegram end to end (owner-approved)
Vasya's copy with its real token and keys, gVisor, `--network=host` (outside
the per-uid egress firewall), ~10 minutes, polling mode: answered in Telegram
Web with raw command output (kernel `4.19.0-gvisor`, hostname `bot`, own tenant
only) and did a web search through the Druzhok proxy (CBR USD rate). Afterwards
real Vasya was started with `druzhok-ctl start igorhermes`, re-registered its
webhook and answered from the host kernel. The live env, live bundle and the
data copy were deleted.

## Side finding
`sudo ops/druzhok restart igorhermes` fails on prod: `_build/prod/lib/druzhok/.mix`
is owned by `ubuntu`, not writable by user `druzhok`
(`compile.app_cache: permission denied`).

## Not done
Warm mode (supervisor), checkpoint/restore, fleet memory, OOM containment,
fault kills, quota EDQUOT, KVM platform, machine B, proper netns+veth network.
