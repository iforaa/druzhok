#!/usr/bin/env bash
# One-shot, idempotent server setup for Druzhok on Ubuntu 24.04. Run as root:
#   sudo bash ops/bootstrap.sh
set -euo pipefail
OPS=$(cd "$(dirname "$0")" && pwd)
HERMES_REPO=https://github.com/iforaa/druzhok-hermes.git
DATA_DEV=${DATA_DEV:-/dev/sdb}
ASDF_VERSION=v0.14.1
# Big trees live on /data behind symlinks.
# /opt/hermes -> /data/opt/hermes -> /data/opt/hermes-<version>: the second
# link is the one update-hermes flips, and a bot on its own root image (whose
# /opt/hermes links to /data/opt/hermes, ops/build-root) resolves it too.
HERMES_DIR=/data/opt/hermes-bootstrap
# A box that already has a hermes install keeps it: no second clone.
if [ -L /data/opt/hermes ] || [ -d /data/opt/hermes ]; then HERMES_DIR=$(readlink -f /data/opt/hermes)
elif [ -L /opt/hermes ]; then HERMES_DIR=$(readlink -f /opt/hermes); fi
# No data disk: DATA_IMG_GB=<n> puts /data on a root-only ext4 image file
# (druzhok-a2, 2026-11-28). Moving to a new box: create the accounts with the
# old box's uids and gids before this runs (move plan, step A1).
DATA_IMG=/var/lib/druzhok-data.img
ASDF_DIR=/data/home-ubuntu/.asdf     # /home/ubuntu/.asdf -> here

step() { echo; echo "==> $*"; }

step "data disk → /data"
# Per-bot disk limits are ext4 user quotas (docs/superpowers/specs/2026-11-21-bot-disk-limit-design.md):
# the `quota` feature counts and the `usrquota` mount option enforces; neither
# works without the other. A /data that already exists is not changed here: it
# gets the feature in a maintenance window (the spec's Rollout).
if mountpoint -q /data; then
  echo "/data is already mounted; left as it is"
elif [ -b "$DATA_DEV" ]; then
  if ! blkid "$DATA_DEV" >/dev/null 2>&1; then mkfs.ext4 -q -O quota -L druzhok-data "$DATA_DEV"; fi
  mkdir -p /data
  grep -q " /data " /etc/fstab || echo "LABEL=druzhok-data /data ext4 defaults,nofail,usrquota 0 2" >> /etc/fstab
  mountpoint -q /data || mount /data
elif [ -n "${DATA_IMG_GB:-}" ]; then
  # Sparse, and readable by root only: it holds every tenant's files.
  if [ ! -f "$DATA_IMG" ]; then
    install -m 0600 -o root -g root /dev/null "$DATA_IMG"
    truncate -s "${DATA_IMG_GB}G" "$DATA_IMG"
    mkfs.ext4 -q -F -O quota -L druzhok-data "$DATA_IMG"
  fi
  chown root:root "$DATA_IMG"; chmod 0600 "$DATA_IMG"
  mkdir -p /data
  grep -q " /data " /etc/fstab || echo "$DATA_IMG /data ext4 loop,defaults,nofail,usrquota 0 2" >> /etc/fstab
  mountpoint -q /data || mount /data
else
  echo "!! $DATA_DEV not found and no DATA_IMG_GB; using root filesystem for /data"
  mkdir -p /data
fi
install -d -m 0755 /data/tenants /data/opt
# druzhok.service runs as its own user: the database and its home are its own,
# the code tree is ubuntu's, not the service's (ops/druzhok.service).
id -u druzhok >/dev/null 2>&1 || useradd --system --home-dir /data/druzhok-home --shell /usr/sbin/nologin druzhok
# /data is root's, so these two names cannot be swapped for a link by anyone
# else. Below them is druzhok's: `install -d` follows a symlink it planted
# there and would hand it the target, so its tmp is only ever made by mkdir.
install -d -m 0750 -o druzhok -g druzhok /data/druzhok
install -d -m 0700 -o druzhok -g druzhok /data/druzhok-home
[ -L /data/druzhok-home/tmp ] && { echo "!! /data/druzhok-home/tmp is a symlink; remove it and re-run"; exit 1; }
[ -d /data/druzhok-home/tmp ] || sudo -u druzhok mkdir -m 0700 /data/druzhok-home/tmp
chown -R druzhok:druzhok /data/druzhok

# The tree lives in /data/druzhok-app, where druzhok can read it: ubuntu's home
# is closed to it. ~/druzhok is a link to it, so a deploy's rsync lands there.
# A tree cloned or synced somewhere else (this script runs from it) is copied
# in once and its old place kept aside.
APP=/data/druzhok-app
install -d -m 0755 -o ubuntu -g ubuntu "$APP"
SRC=$(cd "$OPS/.." && pwd -P)
if [ "$SRC" != "$APP" ]; then
  [ -f "$APP/mix.exs" ] || sudo -u ubuntu cp -a "$SRC/." "$APP/"
  if [ -e /home/ubuntu/druzhok ] && [ ! -L /home/ubuntu/druzhok ]; then
    mv /home/ubuntu/druzhok "/home/ubuntu/druzhok.before-app-$(date +%Y%m%d%H%M%S)"
  fi
  OPS=$APP/ops
fi
sudo -u ubuntu ln -sfn "$APP" /home/ubuntu/druzhok
[ -f "$APP/mix.exs" ] || { echo "!! $APP holds no druzhok tree"; exit 1; }
install -d -o ubuntu -g ubuntu /data/home-ubuntu "$ASDF_DIR"
install -d -m 0755 /data/opt
[ -e /data/opt/hermes ] || ln -sfn "$HERMES_DIR" /data/opt/hermes
[ -L /opt/hermes ] || ln -sfn /data/opt/hermes /opt/hermes
[ "$(readlink /opt/hermes)" = /data/opt/hermes ] ||
  echo "!! /opt/hermes links to $(readlink /opt/hermes), not /data/opt/hermes: make it 'ln -sfn /data/opt/hermes /opt/hermes' (after pointing /data/opt/hermes at the same tree)"
[ -L /home/ubuntu/.asdf ] || { rm -rf /home/ubuntu/.asdf; sudo -u ubuntu ln -sfn "$ASDF_DIR" /home/ubuntu/.asdf; }

step "packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q --no-install-recommends git curl build-essential nftables unzip acl sqlite3 \
  libssl-dev libncurses-dev autoconf m4 \
  python3 python3-venv ffmpeg ghostscript poppler-utils unattended-upgrades debian-keyring debian-archive-keyring apt-transport-https \
  libreoffice-core-nogui libreoffice-writer-nogui libreoffice-calc-nogui libreoffice-impress-nogui \
  fonts-liberation fonts-crosextra-carlito fonts-crosextra-caladea quota
apt-get clean
# setquota/repquota for druzhok-ctl. The package also ships the rpc quota
# daemon for NFS clients, which nothing here needs: keep it off.
systemctl disable --now quotarpc.service >/dev/null 2>&1 || true
command -v uv >/dev/null || { curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin sh; }

step "caddy (with cloudflare dns module)"
if ! command -v caddy >/dev/null; then
  curl -1sLf https://dl.cloudsmith.io/public/caddy/stable/gpg.key | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt > /etc/apt/sources.list.d/caddy-stable.list
  apt-get update -q && apt-get install -y -q caddy
fi
caddy list-modules 2>/dev/null | grep -q dns.providers.cloudflare || caddy add-package github.com/caddy-dns/cloudflare
install -m 0644 "$OPS/Caddyfile" /etc/caddy/Caddyfile
[ -f /etc/caddy/env ] || { echo "CLOUDFLARE_API_TOKEN=CHANGE_ME" > /etc/caddy/env; chmod 0600 /etc/caddy/env; }
mkdir -p /etc/systemd/system/caddy.service.d
printf '[Service]\nEnvironmentFile=/etc/caddy/env\n' > /etc/systemd/system/caddy.service.d/env.conf
systemctl disable --now caddy >/dev/null 2>&1 || true   # enabled later, once the CF token is in place

step "hermes → /opt/hermes"
# The tree is normally rsynced from the operator's machine (update-hermes skill);
# fall back to a clone only when nothing is there yet. From hermes 0.23.1 that
# rsync leaves out these top-level dirs with anchored excludes (keep the two lists
# the same): the desktop app, web dashboard, docs site, TUI and test suites, which
# no gateway imports. Top-level only: plugins/web (web search backends) and
# skills/web stay.
HERMES_SKIP_DIRS=(apps web website ui-tui tests-js tests)
if [ ! -f "$HERMES_DIR/pyproject.toml" ]; then
  git clone -q --depth 1 "$HERMES_REPO" "$HERMES_DIR"
  for d in "${HERMES_SKIP_DIRS[@]}"; do rm -rf "${HERMES_DIR:?}/$d"; done
  [ -d "$HERMES_DIR/plugins/web/firecrawl" ] || { echo "!! $HERMES_DIR/plugins/web/firecrawl missing: web search would be gone"; exit 1; }
fi
# hermes >= 0.22 runs on Python 3.14 (its uv.lock resolves only for 3.14), which
# uv installs under /data/opt/uv-python; Ubuntu's python3 is too old.
( cd "$HERMES_DIR" && UV_CACHE_DIR=/data/opt/uv-cache UV_PYTHON_INSTALL_DIR=/data/opt/uv-python uv sync --frozen --python 3.14 --extra all --extra messaging --extra firecrawl --extra mnemosyne --extra documents --extra documents-pdf --extra docs-convert 2>&1 | tail -2 )
"$HERMES_DIR/.venv/bin/python" "$(dirname "$0")/patch-mnemosyne.py" "$HERMES_DIR"
# Bots run under ProtectSystem=strict and cannot write __pycache__: precompile.
"$HERMES_DIR/.venv/bin/python" -m compileall -q -j0 -x '/(tests?|node_modules)/' "$HERMES_DIR" >/dev/null || true
# The same for uv's standard library, which the venv only links to.
"$HERMES_DIR/.venv/bin/python" -m compileall -q -j0 -x '/(tests?|node_modules)/' "$("$HERMES_DIR/.venv/bin/python" -c 'import sysconfig; print(sysconfig.get_path("stdlib"))')" >/dev/null || true
chown -R root:root "$HERMES_DIR"; chmod -R a+rX "$HERMES_DIR" /data/opt/uv-python

step "fetch worker venv (trafilatura + pymupdf for druzhok's page reader)"
apt-get install -y -q --no-install-recommends python3-venv >/dev/null
python3 -m venv /opt/druzhok-fetch/.venv
/opt/druzhok-fetch/.venv/bin/pip install -q -r "$OPS/../apps/druzhok/priv/fetch-worker/requirements.txt"
/opt/druzhok-fetch/.venv/bin/pip install -q --no-deps -r "$OPS/../apps/druzhok/priv/fetch-worker/requirements-nodeps.txt"
mkdir -p /etc/druzhok
grep -q '^FETCH_WORKER_BIN=' /etc/druzhok/druzhok.env 2>/dev/null || echo 'FETCH_WORKER_BIN=/opt/druzhok-fetch/.venv/bin/python' >> /etc/druzhok/druzhok.env
# Each page is parsed in its own sandboxed unit as cleo-fetch (ops/fetch-extract,
# Druzhok.Fetch.Worker), from root's copy of the worker, never druzhok's tree.
# FETCH_WORKER_BIN above only switches page reading on; the venv is root's.
id -u cleo-fetch >/dev/null 2>&1 || useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin cleo-fetch
chown -R root:root /opt/druzhok-fetch; chmod -R go-w /opt/druzhok-fetch
install -d -m 0755 -o root -g root /usr/local/lib/druzhok
install -m 0644 -o root -g root "$OPS/../apps/druzhok/priv/fetch-worker/worker.py" /usr/local/lib/druzhok/fetch-worker.py
install -m 0755 -o root -g root "$OPS/fetch-extract" /usr/local/lib/druzhok/fetch-extract

step "bot network (a private netns per bot, gateway 10.77.0.1 on druzhok0)"
# Before hermes@.service: every bot binds the resolv file below, and an
# isolated bot's unit pulls in bot-netns@.service.
install -m 0644 "$OPS/systemd-network/50-druzhok0.netdev" /etc/systemd/network/50-druzhok0.netdev
install -m 0644 "$OPS/systemd-network/50-druzhok0.network" /etc/systemd/network/50-druzhok0.network
networkctl reload
for _ in $(seq 1 20); do ip -4 addr show dev druzhok0 2>/dev/null | grep -q 'inet 10\.77\.0\.1/32' && break; sleep 0.5; done
ip -4 addr show dev druzhok0 | grep -q 'inet 10\.77\.0\.1/32' || { echo "!! druzhok0 has no 10.77.0.1"; exit 1; }
install -d -m 0755 /usr/local/share/bot-net
install -m 0644 -o root -g root "$OPS/bot-net/resolv.conf" /usr/local/share/bot-net/resolv.conf
# The bots' resolver: dnsmasq on 10.77.0.1, api.telegram.org only (forwarded to
# resolved's stub, which stays druzhok's own and answers every name). The base
# package only: the distro's dnsmasq.service would answer everything.
apt-get install -y -q --no-install-recommends dnsmasq-base >/dev/null
# Not bot-*: druzhok-ctl puts every bot-* uid in bot_uids, whose DNS may go
# only to 10.77.0.1, so dnsmasq's own lookups to 127.0.0.53 would be dropped.
id -u cleo-dns >/dev/null 2>&1 || useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin cleo-dns
install -m 0644 -o root -g root "$OPS/bot-net/bot-dns.conf" /usr/local/share/bot-net/bot-dns.conf
/usr/sbin/dnsmasq --test --conf-file=/usr/local/share/bot-net/bot-dns.conf
install -m 0644 "$OPS/bot-net/bot-dns.service" /etc/systemd/system/bot-dns.service
# A box set up before bot-dns: resolved's extra stub on 10.77.0.1 recursed
# every name and holds the port.
if [ -e /etc/systemd/resolved.conf.d/bot-net.conf ]; then
  rm -f /etc/systemd/resolved.conf.d/bot-net.conf
  systemctl restart systemd-resolved
fi
systemctl daemon-reload
# restart, not enable --now: a re-run must load a changed config.
systemctl enable bot-dns.service
systemctl restart bot-dns.service
install -m 0644 "$OPS/bot-netns@.service" /etc/systemd/system/bot-netns@.service
install -m 0755 -o root -g root "$OPS/nft-apply-confirm.sh" /usr/local/sbin/nft-apply-confirm

step "druzhok-ctl + units + sudoers + nftables"
install -m 0755 "$OPS/druzhok-ctl" /usr/local/sbin/druzhok-ctl
install -m 0644 "$OPS/hermes@.service" /etc/systemd/system/hermes@.service
install -m 0644 "$OPS/system-hermes.slice" /etc/systemd/system/system-hermes.slice
install -m 0644 "$OPS/druzhok.service" /etc/systemd/system/druzhok.service
install -m 0440 "$OPS/sudoers-druzhok" /etc/sudoers.d/druzhok
visudo -cf /etc/sudoers.d/druzhok
mkdir -p /etc/nftables.d
install -m 0644 "$OPS/nftables-druzhok.nft" /etc/nftables.d/druzhok.nft
grep -q 'include "/etc/nftables.d/\*.nft"' /etc/nftables.conf || echo 'include "/etc/nftables.d/*.nft"' >> /etc/nftables.conf
systemctl enable --now nftables
# The table and every existing bot's set members in one transaction, then
# checked: the file alone has empty sets, which means open egress. It also
# saves the members where /etc/nftables.conf includes them.
/usr/local/sbin/druzhok-ctl nft-reload
# host_input is the operator's (ops/host-input-firewall.sh apply + confirm),
# never loaded here. An older one drops isolated bots' DNS and proxy.
if nft list table inet host_input >/dev/null 2>&1 &&
   ! nft list table inet host_input | grep -q 'iifname "vb\*" ip daddr 10.77.0.1 tcp dport 4000 accept'; then
  echo "!! inet host_input predates bot networks: run 'sudo ops/host-input-firewall.sh apply' (then confirm) before isolating a bot"
fi
# Forwarding is for the isolated bots, whose chain bot_fwd is loaded now.
install -m 0644 "$OPS/sysctl/60-bot-net.conf" /etc/sysctl.d/60-bot-net.conf
sysctl -q -p /etc/sysctl.d/60-bot-net.conf
systemctl daemon-reload
systemd-analyze verify /etc/systemd/system/hermes@.service /etc/systemd/system/bot-netns@.service /etc/systemd/system/druzhok.service /etc/systemd/system/bot-dns.service || true

step "panel save script"
# Runs as each bot's uid (Druzhok.Panel.Editor): root's, so no bot can change it.
# In bot-tools, which a bot on its own root image has bound at the same path.
# The deploy recipe in CLAUDE.md repeats this; ops/smoke.sh fails on a stale copy.
install -d -m 0755 -o root -g root /usr/local/lib/druzhok /usr/local/lib/bot-tools
install -m 0644 -o root -g root "$OPS/../apps/druzhok/priv/panel-save/save.py" /usr/local/lib/bot-tools/panel-save.py
# Each root bot's passwd and group (druzhok-ctl), and the image builder's tool.
install -d -m 0755 -o root -g root /var/lib/bot-root
apt-get install -y -q --no-install-recommends debootstrap >/dev/null

step "document converter (POST /v2/docs/convert)"
# One soffice per job, as cleo-docs, in a sandboxed transient unit started by the
# root-owned wrapper (Druzhok.Docs). Bots get the shim as soffice/libreoffice,
# ahead of /usr/bin on their PATH; it sends files to druzhok. The jobs dir is
# druzhok's (group druzhok); others may only pass through, to their own job dir.
id -u cleo-docs >/dev/null 2>&1 || useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin cleo-docs
install -d -m 0711 -o root -g root /var/lib/cleo-docs
install -d -m 0771 -o root -g druzhok /var/lib/cleo-docs/jobs
install -m 0755 -o root -g root "$OPS/docs-convert" /usr/local/lib/druzhok/docs-convert

step "recording converter (songs from the owner's recording)"
# One ffmpeg per recording (installed above), as cleo-audio, in docs-convert's
# sandbox (Druzhok.Music.Convert). The jobs dir is druzhok's, as for documents.
id -u cleo-audio >/dev/null 2>&1 || useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin cleo-audio
install -d -m 0711 -o root -g root /var/lib/cleo-audio
install -d -m 0771 -o root -g druzhok /var/lib/cleo-audio/jobs
install -m 0755 -o root -g root "$OPS/audio-convert" /usr/local/lib/druzhok/audio-convert
# Druzhok's file work in tenant dirs, done as the bot (Druzhok.TenantFiles).
install -m 0755 -o root -g root "$OPS/../apps/druzhok/priv/tenant-fs/tenant_fs.py" /usr/local/lib/druzhok/tenant-fs
# The backup's database copies, made as each file's owner (ops/druzhok-backup).
install -m 0755 -o root -g root "$OPS/../apps/druzhok/priv/sqlite-copy/sqlite_copy.py" /usr/local/lib/druzhok/sqlite-copy
# The same helper inside a gvisor bot's sandbox (druzhok-ctl db-copy), on the
# hermes venv's python: the image has none.
install -m 0644 -o root -g root "$OPS/../apps/druzhok/priv/sqlite-copy/sqlite_copy.py" /usr/local/lib/bot-tools/sqlite-copy.py
install -m 0755 -o root -g root "$OPS/soffice-shim" /usr/local/bin/soffice
ln -sfn soffice /usr/local/bin/libreoffice

step "gVisor (runsc, for bots with runtime=gvisor)"
# The pinned release, sha512 checked (ops/install-runsc). No bot uses it until
# one is set to runtime=gvisor on an image with tini (sudo ops/build-root).
apt-get install -y -q --no-install-recommends bzip2 >/dev/null
"$OPS/install-runsc"
install -d -m 0711 -o root -g root /data/sandbox-stage

step "off-site backups (restic to Beget S3)"
# Keys and the encryption password come from `druzhok-backup set-keys`, by hand;
# the timers start once they exist. Only one host may write the repository: on a
# box being moved to, copy the keys at cutover, not before.
apt-get install -y -q --no-install-recommends restic sqlite3 >/dev/null
install -m 0755 -o root -g root "$OPS/druzhok-backup" /usr/local/sbin/druzhok-backup
for u in druzhok-backup.service druzhok-backup.timer druzhok-backup-db.service druzhok-backup-db.timer; do
  install -m 0644 -o root -g root "$OPS/$u" "/etc/systemd/system/$u"
done
systemctl daemon-reload
# The keys moved out of /etc/druzhok (druzhok-ctl writes <name>.env there).
if [ -e /etc/druzhok/backup-s3.env ] && [ ! -e /etc/druzhok-backup/s3.env ]; then
  install -d -m 0700 -o root -g root /etc/druzhok-backup
  mv /etc/druzhok/backup-s3.env /etc/druzhok-backup/s3.env
fi
if [ -s /etc/druzhok-backup/s3.env ]; then
  systemctl enable --now druzhok-backup.timer druzhok-backup-db.timer
else
  echo "!! run 'sudo druzhok-backup set-keys', then 'systemctl enable --now druzhok-backup.timer druzhok-backup-db.timer'"
fi

step "druzhok env"
# Single source of prod env for druzhok.service, druzhok-run.sh and smoke.sh.
# Secrets are generated once; the fixed keys are (re)asserted on every run.
ENVF=/etc/druzhok/druzhok.env
# The fetch worker step above may already have created the file, so look for the key.
if ! grep -q '^SECRET_KEY_BASE=' "$ENVF" 2>/dev/null; then
  printf 'SECRET_KEY_BASE=%s\n' "$(openssl rand -base64 48 | tr -d '\n')" >> "$ENVF"
  grep -q '^PHX_HOST=' "$ENVF" || echo 'PHX_HOST=druzhok.oldey.dev' >> "$ENVF"
fi
while IFS='=' read -r k v; do
  grep -q "^$k=" "$ENVF" || echo "$k=$v" >> "$ENVF"
done <<EOT
MIX_ENV=prod
DRUZHOK_HOST=systemd
DATABASE_PATH=/data/druzhok/druzhok.db
HEX_HOME=/data/home-ubuntu/.hex
MIX_HOME=/data/home-ubuntu/.mix
EOT
# Root's, readable by druzhok and not writable by it: ops/smoke.sh sources this
# file as root, so a service that could write it would run code as root.
chown root:druzhok "$ENVF"; chmod 0640 "$ENVF"

step "asdf + erlang/elixir for ubuntu (per .tool-versions)"
TV=/home/ubuntu/druzhok/.tool-versions
if [ -f "$TV" ]; then
  sudo -u ubuntu -H bash -lc "
    set -e
    [ -d ~/.asdf/.git ] || git clone -q https://github.com/asdf-vm/asdf.git ~/.asdf --branch $ASDF_VERSION
    . ~/.asdf/asdf.sh
    asdf plugin add erlang 2>/dev/null || true
    asdf plugin add elixir 2>/dev/null || true
    mkdir -p /data/home-ubuntu/tmp && export TMPDIR=/data/home-ubuntu/tmp
    cd ~/druzhok && KERL_CONFIGURE_OPTIONS='--without-wx --without-javac --without-odbc --without-debugger --without-observer --without-et' KERL_BUILD_DOCS=no KERL_BUILD_DIR=/data/home-ubuntu/kerl-build asdf install
  "
else
  echo "!! clone the druzhok repo to /home/ubuntu/druzhok first, then re-run for asdf"
fi

echo; echo "bootstrap done. Next: put the Cloudflare token in /etc/caddy/env, then 'systemctl enable --now caddy druzhok'."
