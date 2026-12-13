#!/usr/bin/env bash
# smoke.sh <bot-name> [chat_id]
# Verifies a bot end-to-end: unit active, probe healthy (Telegram getMe, proxy
# ping, egress locked) and, if chat_id is given, nudges a real message via the
# manager bot for the operator to confirm in Telegram. Run with sudo.
set -euo pipefail
name=${1:?bot name}; chat=${2:-}
ops=$(cd "$(dirname "$0")" && pwd)
run() { "$ops/druzhok-run.sh" "$1" 2>/dev/null; }

db=$(. /etc/druzhok/druzhok.env; echo "$DATABASE_PATH")
token=$(sqlite3 "$db" "select telegram_token from instances where name='$name'")

# An asleep bot has no process: its unit, nft elements and listener come
# back with the start that wakes it (sleep/wake spec, "Visibility").
asleep=$(sqlite3 "$db" "select active and sleeping from instances where name='$name'")

echo "== unit"
st=$(druzhok-ctl status "$name"); echo "$st"
if [ "$asleep" = 1 ]; then
  echo "asleep (last start $(sqlite3 "$db" "select coalesce(started_at, '?') from instances where name='$name'")); skipping unit, nft and listener checks"
else
  [ "$st" = active ] || { echo "unit not active"; exit 1; }
fi

if [ -n "$token" ]; then
echo "== telegram getMe"
me=$(curl -s -m 20 "https://api.telegram.org/bot$token/getMe")
echo "$me" | grep -q '"ok":true' || { echo "getMe failed"; exit 1; }
echo "$me" | grep -o '"username":"[^"]*"'

fi

uid=$(id -u "bot-$name")
envf=/etc/druzhok/$name.env
port=$(sed -n 's/^TELEGRAM_WEBHOOK_PORT="\([0-9]\{1,5\}\)"$/\1/p' "$envf" | head -n 1)
# A bot started in its own netns (gVisor phase 1): its address, from the env
# file the running bot was started with.
netaddr=$(sed -n 's/^BOT_NET_ADDR="\(.*\)"$/\1/p' "$envf" | head -n 1)
started_iso=$(sqlite3 "$db" "select started_net_isolated from instances where name='$name'")
if [ -n "$netaddr" ] && [ "$started_iso" != 1 ]; then
  echo "BOT_NET_ADDR is set but the bot was not started isolated: restart it"; exit 1
fi
# A bot on its own root image (gVisor phase 2): the date, from the same env file.
botroot=$(sed -n 's/^BOT_ROOT="\(.*\)"$/\1/p' "$envf" | head -n 1)
started_root=$(sqlite3 "$db" "select coalesce(started_root_image, '') from instances where name='$name'")
if [ -n "$botroot" ] && [ "$started_root" != "$botroot" ] && [ "$asleep" != 1 ]; then
  echo "BOT_ROOT=$botroot but the bot was started on '${started_root:-the host root}': restart it"; exit 1
fi
# A bot in its own gVisor sandbox (gVisor phase 3): from the same env file.
runtime=$(sed -n 's/^BOT_RUNTIME="\(.*\)"$/\1/p' "$envf" | head -n 1)
runtime=${runtime:-native}
started_rt=$(sqlite3 "$db" "select coalesce(started_runtime, 'native') from instances where name='$name'")
if [ "$runtime" != "$started_rt" ] && [ "$asleep" != 1 ]; then
  echo "BOT_RUNTIME=$runtime but the bot was started $started_rt: restart it"; exit 1
fi
gvisor() { [ "$runtime" = gvisor ]; }

echo "== egress locked"
if [ "$asleep" = 1 ]; then
  echo "skipped (asleep)"
else
  nft list set inet druzhok bot_uids | grep -w "$uid" >/dev/null || { echo "uid $uid not in bot_uids: egress is open"; exit 1; }
  echo "uid $uid in bot_uids"
fi

echo "== webhook port isolation"
if [ "$asleep" = 1 ]; then
  echo "skipped (asleep)"
elif [ -n "$port" ]; then
  nft list set inet druzhok bot_webhook | grep -Fw "$uid . $port" >/dev/null || { echo "{ $uid . $port } not in bot_webhook"; exit 1; }
  echo "only uid $uid may answer from port $port"
else
  echo "no webhook port (id out of range): webhook mode unavailable"
fi

app_port=$(sed -n 's/^API_SERVER_PORT="\([0-9]*\)"$/\1/p' "$envf")
app_id=$(sqlite3 "$db" "select id from instances where name='$name' and
  (app_account_id is not null or exists(select 1 from app_cleanup where instance_id=instances.id))")
if [ "$asleep" != 1 ] && [ -n "$app_id" ]; then
  echo "== app port isolation"
  grep -qx 'HERMES_APP_DELIVERY="1"' "$envf" || { echo "app delivery disabled"; exit 1; }
  grep -Eq '^HERMES_APP_DELIVERY_URL="https?://[^/]+/hooks/app-delivery"$' "$envf" || {
    echo "missing or wrong app delivery URL"; exit 1
  }
  app_host=$(sed -n 's/^API_SERVER_HOST="\(.*\)"$/\1/p' "$envf")
  [ "$app_id" -ge 1 ] && [ "$app_id" -le 65534 ] && [ "$app_port" = "$((21000 + app_id % 1000))" ] || {
    echo "missing or wrong app port for bot id $app_id"; exit 1
  }
  if [ "$app_id" -gt 999 ]; then
    [ "$started_iso" = 1 ] && [ "$netaddr" = "10.78.$((app_id / 256)).$((app_id % 256))" ] || {
      echo "shared app port requires the bot's own netns"; exit 1
    }
  fi
  [ "$app_host" = "${netaddr:-127.0.0.1}" ] || { echo "wrong API_SERVER_HOST"; exit 1; }
  nft list set inet druzhok bot_webhook | grep -Fw "$uid . $app_port" >/dev/null || exit 1
  curl -fsS -m 5 "http://$app_host:$app_port/health" >/dev/null
elif [ "$asleep" != 1 ] && { [ -n "$app_port" ] || grep -Eq '^HERMES_APP_DELIVERY(_URL)?=' "$envf"; }; then
  echo "unexpected app listener or delivery settings after cleanup"; exit 1
fi

if [ -n "$token" ]; then
echo "== telegram delivery"
mode=$(sqlite3 "$db" "select telegram_mode from instances where name='$name'")
info=$(curl -s -m 20 "https://api.telegram.org/bot$token/getWebhookInfo")
hook_url=$(echo "$info" | sed -n 's/.*"url":"\([^"]*\)".*/\1/p')
echo "mode $mode, webhook url '${hook_url}'"
if [ "$mode" = webhook ]; then
  # Webhook.public_url/1: BOT_WEBHOOK_HOST when set, else PHX_HOST. A bot
  # registers at its start, so one started before a change still has the old host.
  host=$(. /etc/druzhok/druzhok.env; echo "${BOT_WEBHOOK_HOST:-$PHX_HOST}")
  [ "$hook_url" = "https://$host/telegram/webhook/$name" ] || { echo "webhook registered to '$hook_url', expected https://$host/telegram/webhook/$name (restart the bot after a host change)"; exit 1; }
  err_at=$(echo "$info" | sed -n 's/.*"last_error_date":\([0-9]*\).*/\1/p')
  if [ -n "$err_at" ] && [ $(( $(date +%s) - err_at )) -lt 600 ]; then
    echo "Telegram reports a delivery error in the last 10 min: $(echo "$info" | sed -n 's/.*"last_error_message":"\([^"]*\)".*/\1/p')"; exit 1
  fi
  held=$(echo "$info" | sed -n 's/.*"pending_update_count":\([0-9]*\).*/\1/p')
  [ "${held:-0}" -le 5 ] || { echo "Telegram holds $held update(s) it could not hand to druzhok"; exit 1; }
  if [ "$asleep" = 1 ]; then
    # Anything queued is waking the bot; only a day-old row is stuck.
    stale=$(sqlite3 "$db" "select count(*) from telegram_updates u join instances i on i.id = u.instance_id where i.name='$name' and u.acked_at is null and u.received_at < strftime('%Y-%m-%dT%H:%M:%f', 'now', '-1 day')")
    [ "$stale" = 0 ] || { echo "$stale update(s) pending for more than a day"; exit 1; }
    paused=$(sqlite3 "$db" "select coalesce(telegram_relay_pause_reason, '') from instances where name='$name' and telegram_relay_paused_until > strftime('%Y-%m-%dT%H:%M:%S', 'now') and telegram_relay_pause_reason != 'sleeping'")
    [ -z "$paused" ] || { echo "relay paused: $paused"; exit 1; }
    echo "webhook registered to druzhok, nothing stuck in the queue"
  else
    # An isolated bot's listener is in its netns, on its own address; a gvisor
    # bot's is in its sandbox's own network stack, which the host's ss does not
    # see: the relay's own connect is the check (only that netns has the address).
    if gvisor; then
      timeout 5 bash -c "exec 3<>/dev/tcp/$netaddr/$port" 2>/dev/null || { echo "nothing answers on $netaddr:$port"; exit 1; }
      owners="uid:$uid"
    elif [ -n "$netaddr" ]; then
      owners=$(ip netns exec "$name" ss -ltnHe "sport = :$port" | grep -o 'uid:[0-9]*' | sort -u || true)
      ip netns exec "$name" ss -ltnH "sport = :$port" | awk '{print $4}' | grep -qx "$netaddr:$port" ||
        { echo "no listener on $netaddr:$port in netns $name"; exit 1; }
    else
      owners=$(ss -ltnHe "sport = :$port" | grep -o 'uid:[0-9]*' | sort -u || true)
    fi
    [ "$owners" = "uid:$uid" ] || { echo "listener on $port owned by '${owners:-nobody}', expected uid:$uid"; exit 1; }
    stale=$(sqlite3 "$db" "select count(*) from telegram_updates u join instances i on i.id = u.instance_id where i.name='$name' and u.acked_at is null and u.received_at < strftime('%Y-%m-%dT%H:%M:%f', 'now', '-60 seconds')")
    [ "$stale" = 0 ] || { echo "$stale update(s) pending for more than 60 s"; exit 1; }
    paused=$(sqlite3 "$db" "select coalesce(telegram_relay_pause_reason, '') from instances where name='$name' and telegram_relay_paused_until > strftime('%Y-%m-%dT%H:%M:%S', 'now')")
    [ -z "$paused" ] || { echo "relay paused: $paused"; exit 1; }
    echo "webhook registered, listener owned by the bot, queue drained"
  fi
else
  [ -z "$hook_url" ] || { echo "polling bot still has a webhook registered"; exit 1; }
fi

fi

# The hermes install the unit runs (its ExecStart, so a canary drop-in on a new
# install is the one tested, not /opt/hermes before the flip). druzhok-ctl exec's
# own PATH is /opt/hermes's, so every check below names this python itself.
# A gvisor bot's ExecStart is druzhok-ctl sandbox-run: its tree is update-hermes's
# per-bot file, else /opt/hermes.
if gvisor; then
  venv_bin=$(head -n 1 "/var/lib/bot-root/$name/hermes-tree" 2>/dev/null || true)
  venv_bin=${venv_bin:+$venv_bin/.venv/bin}
else
  venv_bin=$(systemctl show -p ExecStart --value "hermes@$name.service" | sed -n 's|.*path=\([^ ;]*\)/hermes .*|\1|p' | head -1 || true)
fi
venv_bin=${venv_bin:-/opt/hermes/.venv/bin}
hermes_tree=${venv_bin%/.venv/bin}
echo "== hermes install: $hermes_tree (python: $venv_bin/python)"

# Run through the bot's uid, asleep or not: exec neither starts nor wakes it.
# --check imports every private hermes name the script uses, so a hermes update
# that renames one fails here instead of in an owner's save.
echo "== panel save script"
script=/usr/local/lib/bot-tools/panel-save.py
cmp -s "$ops/../apps/druzhok/priv/panel-save/save.py" "$script" || { echo "$script is missing or stale: install it (CLAUDE.md, deploy recipe)"; exit 1; }
[ "$(stat -c %U "$script")" = root ] || { echo "$script is not root's"; exit 1; }
check=$(druzhok-ctl exec "$name" "$venv_bin/python" -I "$script" --check || true)
echo "$check"
[ "$check" = '{"ok": true}' ] || { echo "the save script cannot import what it needs from hermes"; exit 1; }

# The bundled microsoft-office and pdf skills need hermes's documents extras, and
# read_file's scan hints and PDF compression need poppler and ghostscript.
echo "== document libraries"
druzhok-ctl exec "$name" "$venv_bin/python" -I -c 'import docx, openpyxl, pptx, pypdf, pdfplumber, pypdfium2, reportlab, matplotlib, segno' \
  || { echo "document libraries missing: install hermes with --extra documents --extra documents-pdf --extra docs-convert"; exit 1; }
# WeasyPrint (HTML -> PDF, docs-convert extra) loads pango and harfbuzz at import:
# a root bot's come from its image (ops/build-root), with the site fonts. A native
# bot runs on the host's libraries and fonts, which nothing here manages, so it is
# not checked.
if [ -n "$botroot" ]; then
  druzhok-ctl exec "$name" "$venv_bin/python" -I -c 'import weasyprint' \
    || { echo "weasyprint does not import: needs hermes 0.23.1-10+ installed with --extra docs-convert, and root-$botroot from an ops/build-root with WeasyPrint's libraries (its build log ends with them)"; exit 1; }
else
  echo "weasyprint not checked: host root"
fi
for bin in gs pdftoppm pdftotext; do
  command -v "$bin" >/dev/null || { echo "$bin missing: apt-get install ghostscript poppler-utils"; exit 1; }
done

# The shared converter, from the bot's own uid: the shim on its PATH sends a
# generated .docx to druzhok (known by its socket's uid), the wrapper converts it
# in the sandbox, and the PDF's text must come back, Cyrillic included.
echo "== document conversion"
cmp -s "$ops/soffice-shim" /usr/local/bin/soffice || { echo "/usr/local/bin/soffice is missing or stale: install ops/soffice-shim (CLAUDE.md, deploy recipe)"; exit 1; }
[ "$(readlink /usr/local/bin/libreoffice)" = soffice ] || { echo "/usr/local/bin/libreoffice is not a link to the shim"; exit 1; }
cmp -s "$ops/../apps/druzhok/priv/tenant-fs/tenant_fs.py" /usr/local/lib/druzhok/tenant-fs || { echo "/usr/local/lib/druzhok/tenant-fs is missing or stale: install it (CLAUDE.md, deploy recipe)"; exit 1; }
[ "$(stat -c %U /usr/local/lib/druzhok/tenant-fs)" = root ] || { echo "the tenant-fs helper is not root's"; exit 1; }
# One real job as the bot, and one that names a dir, which root must refuse.
fs=$(printf '{"jobs":[{"name":"%s","ops":[{"op":"stat","path":[]},{"op":"read","path":["..","x"],"limit":1}]},{"dir":"/etc","ops":[]}]}' "$name" | /usr/local/lib/druzhok/tenant-fs)
[ "$fs" = '{"jobs": [{"ok": true, "results": [{"type": "directory", "size": '"$(stat -c %s "/data/tenants/$name")"', "mtime": '"$(stat -c %Y "/data/tenants/$name")"', "mode": '"$((8#$(stat -c %a "/data/tenants/$name")))"', "ok": true}, {"ok": false, "error": "bad_path"}]}, {"ok": false, "error": "bad_job"}]}' ] || { echo "tenant-fs answered: $fs"; exit 1; }
echo "tenant-fs ok"
cmp -s "$ops/docs-convert" /usr/local/lib/druzhok/docs-convert || { echo "/usr/local/lib/druzhok/docs-convert is missing or stale"; exit 1; }
[ "$(stat -c %U /usr/local/lib/druzhok/docs-convert)" = root ] || { echo "the docs-convert wrapper is not root's"; exit 1; }
[ -x /usr/lib/libreoffice/program/soffice ] || { echo "LibreOffice missing: apt-get install libreoffice-core-nogui libreoffice-writer-nogui libreoffice-calc-nogui libreoffice-impress-nogui"; exit 1; }
id -u cleo-docs >/dev/null 2>&1 || { echo "no cleo-docs user"; exit 1; }
# A song's recording (Druzhok.Music.Convert): a 3 s voice note must come back as a 32 s mp3.
cmp -s "$ops/audio-convert" /usr/local/lib/druzhok/audio-convert || { echo "/usr/local/lib/druzhok/audio-convert is missing or stale"; exit 1; }
[ "$(stat -c %U /usr/local/lib/druzhok/audio-convert)" = root ] || { echo "the audio-convert wrapper is not root's"; exit 1; }
id -u cleo-audio >/dev/null 2>&1 || { echo "no cleo-audio user"; exit 1; }
audio_job=/var/lib/cleo-audio/jobs/smoke$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
install -d -m 0700 "$audio_job" "$audio_job/in" "$audio_job/out"
ffmpeg -nostdin -loglevel error -f lavfi -i "sine=frequency=440:duration=3" -c:a libopus -f ogg "$audio_job/in/input"
audio_out=$(/usr/local/lib/druzhok/audio-convert "$audio_job") || { rm -rf "$audio_job"; echo "audio-convert failed"; exit 1; }
audio_len=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$audio_out")
rm -rf "$audio_job"
awk -v d="$audio_len" 'BEGIN { exit !(d >= 30 && d <= 33) }' || { echo "audio-convert gave $audio_len s"; exit 1; }
echo "audio-convert ok ($audio_len s)"
# In the bot's workspace, not /tmp: druzhok-ctl exec has its own private /tmp,
# which this script (root, outside it) cannot see. Made by the bot, removed by
# this script whatever happens.
smoke_dir=/data/tenants/$name/workspace/.smoke-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
trap 'rm -rf "$smoke_dir"' EXIT
conv=$(druzhok-ctl exec "$name" "$venv_bin/python" -I -c '
import docx, os, shutil, subprocess, sys
d = sys.argv[1]
os.mkdir(d, 0o700)
try:
    src = os.path.join(d, "smoke.docx")
    doc = docx.Document(); doc.add_paragraph("Проверка конвертера Дружок"); doc.save(src)
    r = subprocess.run(["soffice", "--headless", "--convert-to", "pdf", "--outdir", d, src], capture_output=True, text=True, timeout=300)
    print(r.stdout.strip(), r.stderr.strip())
    t = subprocess.run(["pdftotext", os.path.join(d, "smoke.pdf"), "-"], capture_output=True, text=True).stdout
    print("TEXT:" + " ".join(t.split()))
finally:
    shutil.rmtree(d, ignore_errors=True)
' "$smoke_dir" || true)
echo "$conv"
echo "$conv" | grep -q "TEXT:Проверка конвертера Дружок" || { echo "document conversion failed"; exit 1; }

# What the bot can look at (visibility spec, 2026-11-27): under /data only its
# own dir; platform source, config, units, firewall rules, logs and helpers
# hidden; DNS still works. Through exec (asleep or not), then inside the
# running unit itself when its process already has the sandbox.
probe='
echo "tenants:$(ls -A /data/tenants 2>&1 | tr "\n" " ")"
for p in /data/druzhok-app /data/home-ubuntu /etc/druzhok /etc/systemd/system /etc/nftables.d /var/log /run/systemd/units /usr/local/lib/druzhok/tenant-fs; do
  # An empty dir belongs to the root image (a gvisor bundle has no tmpfs over /var): nothing shown.
  [ -n "$(ls -A "$p" 2>/dev/null)" ] && echo "visible:$p"
done
echo "sbin:$(ls -A /usr/local/sbin 2>/dev/null | wc -l)"
getent hosts api.telegram.org >/dev/null && echo dns:ok
true'
check_view() { # where, output
  [ "$(printf '%s\n' "$2" | sed -n 's/^tenants://p')" = "$name " ] || { echo "$1: /data/tenants shows: $(printf '%s\n' "$2" | sed -n 's/^tenants://p')"; exit 1; }
  ! printf '%s\n' "$2" | grep '^visible:' || { echo "$1: the paths above are visible to the bot"; exit 1; }
  printf '%s\n' "$2" | grep -qx 'sbin:0' || { echo "$1: /usr/local/sbin is not empty"; exit 1; }
  printf '%s\n' "$2" | grep -qx 'dns:ok' || { echo "$1: DNS does not resolve"; exit 1; }
  echo "$1: only its own dir, platform hidden, DNS ok"
}
echo "== what the bot can see"
check_view "exec" "$(druzhok-ctl exec "$name" /bin/sh -c "$probe" || true)"
if gvisor; then
  # exec above ran inside the running sandbox (or, asleep, on the same root).
  echo "unit: gvisor, the exec view is the sandbox's"
elif [ "$asleep" != 1 ]; then
  pid=$(systemctl show -p MainPID --value "hermes@$name.service")
  if [ "${pid:-0}" -gt 0 ] && awk '$5 == "/data" { for (i = 6; i <= NF; i++) if ($i == "-") { if ($(i+1) == "tmpfs") f = 1; break } } END { exit !f }' "/proc/$pid/mountinfo"; then
    # -r: a root bot's own / (its image), not the host's.
    check_view "unit" "$(nsenter -t "$pid" -m -r -S "$uid" -G "$(id -g "bot-$name")" -- /bin/sh -c "$probe" || true)"
  else
    echo "unit: old unit (started before the sandbox), restart to apply"
  fi
fi

# A bot in its own netns (gVisor phase 1, Druzhok.BotNet): from inside it,
# DNS and the proxy on the gateway and Telegram on 443, and nothing else of
# the host, the LAN, the metadata address, the web or the other bots. The
# connections run as the bot in its unit's namespaces (exec when asleep); what
# only the kernel can tell (neighbours, addresses, sockets) is read with ip -n.
echo "== private network"
if [ -z "$netaddr" ]; then
  echo "host netns (net_isolated off or not started with it)"
else
  [ -e "/run/netns/$name" ] || { echo "no /run/netns/$name"; exit 1; }
  lan_ip=$(ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')
  lan_gw=$(ip -4 route show default | sed -n 's/^default via \([0-9.]*\).*/\1/p' | head -n 1)
  closed="10.77.0.1:22 ${lan_ip:-192.168.0.190}:22 ${lan_gw:-192.168.0.1}:53 169.254.169.254:80 1.1.1.1:443"
  # Both listener slots on another isolated bot, preferring an app bot.
  other=$(sqlite3 "$db" "select id from instances where started_net_isolated = 1 and name != '$name' and id between 1 and 65534 order by app_account_id is not null desc limit 1")
  if [ -n "$other" ]; then
    other_addr="10.78.$((other / 256)).$((other % 256))"
    closed="$closed $other_addr:$((20000 + other % 1000)) $other_addr:$((21000 + other % 1000))"
  fi
  netprobe='
import json, socket, sys
out = {}
try:
    tg = socket.gethostbyname("api.telegram.org"); out["dns"] = "ok"
except OSError:
    tg = "149.154.167.220"; out["dns"] = "failed"
for spec in ["10.77.0.1:4000", tg + ":443"] + sys.argv[1:]:
    host, p = spec.rsplit(":", 1)
    s = socket.socket(); s.settimeout(4)
    try:
        s.connect((host, int(p))); out[spec] = "open"
    except socket.timeout:
        out[spec] = "timeout"
    except OSError as e:
        out[spec] = "refused" if e.errno == 111 else "unreachable"
    finally:
        s.close()
out["_tg"] = tg
print(json.dumps(out))'
  if [ "$asleep" = 1 ] || gvisor; then
    # Asleep: the netns itself. A gvisor bot: inside its sandbox, whose network
    # stack is its own (exec runs there while it is awake).
    # shellcheck disable=SC2086
    res=$(druzhok-ctl exec "$name" "$venv_bin/python" -I -c "$netprobe" $closed || true)
  else
    pid=$(systemctl show -p MainPID --value "hermes@$name.service")
    [ "$(readlink "/proc/$pid/ns/net")" = "$(readlink /proc/self/ns/net)" ] && { echo "hermes runs in the host netns"; exit 1; }
    # shellcheck disable=SC2086
    res=$(nsenter -t "$pid" -n -m -S "$uid" -G "$(id -g "bot-$name")" -- "$venv_bin/python" -I -c "$netprobe" $closed || true)
  fi
  echo "$res"
  field() { printf '%s' "$res" | "$venv_bin/python" -I -c 'import json, sys; print(json.load(sys.stdin).get(sys.argv[1], "missing"))' "$1"; }
  [ "$(field dns)" = ok ] || { echo "DNS does not resolve in the netns"; exit 1; }
  [ "$(field 10.77.0.1:4000)" = open ] || { echo "the proxy on 10.77.0.1:4000 is not reachable"; exit 1; }
  [ "$(field "$(field _tg):443")" = open ] || { echo "Telegram 443 is not reachable"; exit 1; }
  for spec in $closed; do
    v=$(field "$spec")
    [ "$v" != open ] && [ "$v" != missing ] || { echo "$spec is reachable from the bot ($v)"; exit 1; }
  done
  # Only its own sockets: the host's journal socket is not in its table.
  ! ip netns exec "$name" grep -q '/run/systemd/journal' /proc/net/unix || { echo "/proc/net/unix shows the host's sockets"; exit 1; }
  others=$(ip netns exec "$name" cat /proc/net/unix | grep -o '/data/tenants/[^/ ]*' | sort -u | grep -vx "/data/tenants/$name" || true)
  [ -z "$others" ] || { echo "/proc/net/unix shows other bots' sockets: $others"; exit 1; }
  neigh=$(ip -n "$name" -4 neigh show | awk '$1 != "" {print $1}' | sort -u | tr '\n' ' ')
  [ -z "$neigh" ] || [ "$neigh" = "10.77.0.1 " ] || { echo "ARP holds more than the gateway: $neigh"; exit 1; }
  [ -z "$(ip -n "$name" -6 addr show scope global)" ] || { echo "the netns has a global IPv6 address"; exit 1; }
  [ "$(ip netns exec "$name" sysctl -n net.ipv6.conf.all.disable_ipv6)" = 1 ] || { echo "IPv6 is on in the netns"; exit 1; }
  cfg=$(druzhok-ctl exec "$name" /bin/grep -c '127\.0\.0\.1:4000' "/data/tenants/$name/config.yaml" || true)
  [ "${cfg:-0}" = 0 ] || { echo "config.yaml still names 127.0.0.1:4000 ($cfg line(s)): restart the bot"; exit 1; }
  echo "netns $name: $netaddr, gateway and Telegram only"
fi

# The bots' resolver (bot-dns.service, dnsmasq on 10.77.0.1): api.telegram.org
# and nothing else, and resolved's stub on 127.0.0.53 (which recurses every
# name) out of a bot's reach. As the bot, through exec, which runs in its netns
# or sandbox (asleep too); a host-netns bot is held to the same by nft (uid).
echo "== bot DNS"
systemctl is-active --quiet bot-dns.service || { echo "bot-dns.service is not active"; exit 1; }
cmp -s "$ops/bot-net/bot-dns.conf" /usr/local/share/bot-net/bot-dns.conf || { echo "/usr/local/share/bot-net/bot-dns.conf is missing or stale"; exit 1; }
[ ! -e /etc/systemd/resolved.conf.d/bot-net.conf ] || { echo "resolved still answers on 10.77.0.1 (/etc/systemd/resolved.conf.d/bot-net.conf)"; exit 1; }
dns_owner=$(ss -lnupH 'sport = :53' | awk '$4 == "10.77.0.1:53"' | grep -o '"[^"]*"' | sort -u | tr -d '"' | tr '\n' ' ')
[ "$dns_owner" = "dnsmasq " ] || { echo "10.77.0.1:53 (udp) is answered by '${dns_owner:-nobody}', expected dnsmasq"; exit 1; }
dns_user=$(ps -o user= -p "$(systemctl show -p MainPID --value bot-dns.service)" | tr -d ' ')
[ "$dns_user" = cleo-dns ] || { echo "bot-dns runs as '$dns_user', expected cleo-dns"; exit 1; }
[ "$(nft list set inet druzhok resolvers4 | tr -d ' \n' | sed -n 's/.*elements={\([^}]*\)}.*/\1/p')" = 10.77.0.1 ] ||
  { echo "nft resolvers4 holds more than 10.77.0.1: nft-reload the current ops/nftables-druzhok.nft"; exit 1; }
# The host keeps every name (the page fetcher).
getent hosts example.com >/dev/null || { echo "the host itself no longer resolves example.com"; exit 1; }
dnsprobe='
import json, os, socket, struct, sys

def ask(server, name, tcp, qtype=1, qclass=1):
    qid = os.urandom(2)
    q = qid + struct.pack(">HHHHH", 0x0100, 1, 0, 0, 0)
    for label in name.rstrip(".").split("."):
        q += bytes([len(label)]) + label.encode()
    q += b"\0" + struct.pack(">HH", qtype, qclass)
    try:
        if tcp:
            s = socket.create_connection((server, 53), timeout=3)
            s.sendall(struct.pack(">H", len(q)) + q)
            r = b""
            while len(r) < 14:
                c = s.recv(4096)
                if not c:
                    break
                r += c
            r = r[2:]
        else:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(3)
            s.sendto(q, (server, 53))
            r = s.recv(4096)
        s.close()
    except socket.timeout:
        return "timeout"
    except OSError as e:
        return "refused" if e.errno == 111 else "unreachable"
    if len(r) < 12 or r[:2] != qid:
        return "closed"
    rcode, ancount = r[3] & 15, struct.unpack(">H", r[6:8])[0]
    return "answer" if rcode == 0 and ancount > 0 else "rcode%d" % rcode

out = {}
for server, names in (("10.77.0.1", ["api.telegram.org", "example.com", "druzhok.oldey.dev", "localhost."]),
                      ("127.0.0.53", ["api.telegram.org", "example.com"])):
    for name in names:
        for proto in ("udp", "tcp"):
            out["%s %s %s" % (server, proto, name)] = ask(server, name, proto == "tcp")
out["10.77.0.1 udp x.api.telegram.org"] = ask("10.77.0.1", os.urandom(4).hex() + ".api.telegram.org", False)
out["10.77.0.1 udp CH TXT version.bind"] = ask("10.77.0.1", "version.bind", False, 16, 3)
try:
    socket.gethostbyname("api.telegram.org"); out["getent api.telegram.org"] = "answer"
except OSError:
    out["getent api.telegram.org"] = "failed"
try:
    socket.gethostbyname("example.com"); out["getent example.com"] = "answer"
except OSError:
    out["getent example.com"] = "failed"
print(json.dumps(out))'
dres=$(druzhok-ctl exec "$name" "$venv_bin/python" -I -c "$dnsprobe" || true)
echo "$dres"
case "$dres" in '{'*) ;; *) echo "the DNS probe did not run as the bot"; exit 1 ;; esac
dfield() { printf '%s' "$dres" | "$venv_bin/python" -I -c 'import json, sys; print(json.load(sys.stdin).get(sys.argv[1], "missing"))' "$1"; }
for key in "10.77.0.1 udp api.telegram.org" "10.77.0.1 tcp api.telegram.org" "getent api.telegram.org"; do
  v=$(dfield "$key")
  [ "$v" = answer ] || { echo "$key: $v, expected an answer"; exit 1; }
done
while IFS= read -r key; do
  v=$(dfield "$key")
  [ "$v" != answer ] && [ "$v" != missing ] || { echo "$key: $v, expected no answer"; exit 1; }
done <<'KEYS'
10.77.0.1 udp example.com
10.77.0.1 tcp example.com
10.77.0.1 udp druzhok.oldey.dev
10.77.0.1 tcp druzhok.oldey.dev
10.77.0.1 udp localhost.
10.77.0.1 tcp localhost.
127.0.0.53 udp api.telegram.org
127.0.0.53 tcp api.telegram.org
127.0.0.53 udp example.com
127.0.0.53 tcp example.com
10.77.0.1 udp x.api.telegram.org
10.77.0.1 udp CH TXT version.bind
KEYS
[ "$(dfield "getent example.com")" = failed ] || { echo "the bot resolves example.com"; exit 1; }
echo "api.telegram.org only (udp and tcp; no subdomains, no CHAOS), resolved's stub out of reach"

# A bot on its own minimal root (gVisor phase 2, ops/build-root): only its own
# name, no host software, no druzhok in what it can read. As the bot, in its
# unit's namespaces (exec when asleep, which runs on the same root).
echo "== own root image"
if [ -z "$botroot" ]; then
  echo "host root (root_image unset)"
else
  [ -d "/data/opt/root-$botroot" ] || { echo "no image /data/opt/root-$botroot"; exit 1; }
  rootprobe='
echo "passwd:$(wc -l < /etc/passwd)"
echo "localbin:$(ls -A /usr/local/bin | tr "\n" " ")"
echo "net:$(ls -A /sys/class/net 2>/dev/null | tr "\n" " ")"
others=$(grep -o "/data/tenants/[^/ ]*" /proc/net/unix | sort -u | grep -vx "/data/tenants/$1" || true)
echo "unix:${others:-own}"
for p in /usr/lib/libreoffice /usr/bin/python3 /usr/local/sbin/druzhok-ctl /etc/druzhok /usr/lib/systemd/systemd; do
  [ -e "$p" ] && echo "hostsw:$p"
done
for t in "ffmpeg -version" "gs -v" "pdftotext -v" "git --version" "bash -c true" "soffice --version"; do
  $t >/dev/null 2>&1 || echo "tool:$t"
done
# A bot whose own name holds the word (druzhok_dc0e) may see its own name: that is not a leak.
nm="$1"
own() { local f; for f in "$@"; do [ -r "$f" ] && tr "\0" "\n" < "$f" | sed "s/$nm//g" | grep -qi druzhok && echo "$f"; done; true; }
hits=$( { own /proc/self/environ "$HERMES_HOME/config.yaml" /proc/self/mountinfo
  grep -rIl -i druzhok "$HERMES_HOME/locales" /usr/local/lib/bot-tools /usr/local/bin /sys/block /sys/devices/virtual/block 2>/dev/null
  grep -rIl -i druzhok --exclude-dir=tests --exclude-dir=__pycache__ /opt/hermes/ 2>/dev/null; } | tr "\n" " ")
echo "druzhok:$hits"
true'
  if gvisor && [ "$asleep" != 1 ]; then
    # The sandbox's root is the bundle's (sandbox-run), and hermes's environment the bundle's too.
    bundle=/run/bot-sandbox/$name/config.json
    # Its own per-start overlay (druzhok-ctl rootfs_mount), whose lower layer is the
    # image, in runsc's mount namespace (each Exec line of the unit has its own).
    [ "$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["root"]["path"])' "$bundle")" = "/run/bot-sandbox/$name/rootfs" ] &&
      findmnt -N "$(systemctl show -p MainPID --value "hermes@$name.service")" -n -o FSTYPE,OPTIONS "/run/bot-sandbox/$name/rootfs" |
        grep -q "^overlay .*lowerdir=/data/opt/root-$botroot," ||
      { echo "the sandbox does not run on root-$botroot: restart it"; exit 1; }
    envhits=$(python3 -I -c 'import json, sys; print("\n".join(json.load(open(sys.argv[1]))["process"]["env"]))' "$bundle" | sed "s/$name//g" | grep -i druzhok || true)
    [ -z "$envhits" ] || { echo "hermes's environment names druzhok: $(echo "$envhits" | cut -d= -f1 | tr '\n' ' ')"; exit 1; }
    res=$(druzhok-ctl exec "$name" /bin/bash -c "$rootprobe" probe "$name" || true)
  elif [ "$asleep" = 1 ]; then
    res=$(druzhok-ctl exec "$name" /bin/bash -c "$rootprobe" probe "$name" || true)
  else
    pid=$(systemctl show -p MainPID --value "hermes@$name.service")
    # By identity: inside its own mount namespace the unit's root reads as "/".
    [ "$(stat -L -c %d:%i "/proc/$pid/root/")" = "$(stat -c %d:%i "/data/opt/root-$botroot/")" ] ||
      { echo "hermes does not run on root-$botroot: restart it"; exit 1; }
    # The probe's own environ is nsenter's: read hermes's from the host.
    envhits=$(tr '\0' '\n' < "/proc/$pid/environ" | sed "s/$name//g" | grep -i druzhok || true)
    [ -z "$envhits" ] || { echo "hermes's environment names druzhok: $(echo "$envhits" | cut -d= -f1 | tr '\n' ' ')"; exit 1; }
    res=$(nsenter -t "$pid" -m -n -r -S "$uid" -G "$(id -g "bot-$name")" -- /usr/bin/env -i PATH=/opt/hermes/.venv/bin:/usr/local/bin:/usr/bin:/bin \
      HERMES_HOME="/data/tenants/$name" /bin/bash -c "$rootprobe" probe "$name" || true)
  fi
  echo "$res"
  rf() { printf '%s\n' "$res" | sed -n "s/^$1://p"; }
  [ "$(rf passwd)" = 3 ] || { echo "/etc/passwd has $(rf passwd) line(s), not 3"; exit 1; }
  [ "$(rf localbin)" = "libreoffice soffice " ] || { echo "/usr/local/bin holds: $(rf localbin)"; exit 1; }
  [ "$(rf net)" = "eth0 lo " ] || [ -z "$(rf net)" ] || { echo "/sys/class/net shows: $(rf net)"; exit 1; }
  [ "$(rf unix)" = own ] || { echo "/proc/net/unix shows other bots' sockets: $(rf unix)"; exit 1; }
  ! printf '%s\n' "$res" | grep '^hostsw:' || { echo "host software is visible in the root"; exit 1; }
  ! printf '%s\n' "$res" | grep '^tool:' || { echo "the tools above do not run in the root"; exit 1; }
  hits=$(rf druzhok)
  [ -z "$hits" ] || { echo "druzhok is readable by the bot in: $hits"; exit 1; }
  # Every hermes tree a bot can read under /data/opt (the old unsanitized ones are removed at rollout).
  trees=$(for t in /data/opt/hermes-*/; do grep -rIl -i druzhok --exclude-dir=tests --exclude-dir=__pycache__ "$t" 2>/dev/null | head -n 1 || true; done)
  [ -z "$trees" ] || { echo "a hermes tree under /data/opt names druzhok: $trees"; exit 1; }
  echo "root-$botroot: own passwd, image tools only, nothing names druzhok"
fi

# A bot in its own gVisor sandbox (gVisor phase 3): gVisor's kernel, its own
# host name, no host CPU model, its own memory limit; tini reaping for hermes;
# the shared image untouched by the start.
echo "== gvisor sandbox"
if ! gvisor; then
  echo "native (runtime unset)"
elif [ "$asleep" = 1 ]; then
  echo "asleep: the sandbox comes with the next wake"
else
  runsc=/usr/local/lib/runsc/runsc
  ps_out=$("$runsc" --root=/run/runsc ps "bot-$name")
  echo "$ps_out"
  printf '%s\n' "$ps_out" | awk 'NR > 1 { print $NF }' | grep -qx tini || { echo "no tini in the sandbox"; exit 1; }
  printf '%s\n' "$ps_out" | awk 'NR > 1 { print $NF }' | grep -q hermes || { echo "no hermes in the sandbox"; exit 1; }
  [ "$(druzhok-ctl procs "$name")" -ge 1 ] || { echo "procs reads less than 1"; exit 1; }
  gprobe='
echo "kernel:$(uname -r)"
echo "host:$(hostname)"
echo "cpu:$(grep -m1 "^model name" /proc/cpuinfo | cut -d: -f2- | sed "s/^ *//")"
echo "mem:$(awk "/^MemTotal:/ {print \$2 * 1024}" /proc/meminfo)"
echo "init:$(tr "\0" " " < /proc/1/cmdline)"
true'
  res=$(druzhok-ctl exec "$name" /bin/bash -c "$gprobe" || true)
  echo "$res"
  gf() { printf '%s\n' "$res" | sed -n "s/^$1://p"; }
  # gVisor reports its own fixed release (seen as 4.19.0-gvisor and plain 4.4.0): it must not be the host's.
  [ -n "$(gf kernel)" ] && [ "$(gf kernel)" != "$(uname -r)" ] || { echo "uname -r is the host's: $(gf kernel)"; exit 1; }
  [ "$(gf host)" = bot ] || { echo "hostname is $(gf host), not bot"; exit 1; }
  host_cpu=$(grep -m1 '^model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ *//')
  [ -z "$host_cpu" ] || [ "$(gf cpu)" != "$host_cpu" ] || { echo "the host's CPU model shows: $host_cpu"; exit 1; }
  max=$(systemctl show -p MemoryMax --value "hermes@$name.service")
  [[ "$max" =~ ^[0-9]+$ ]] && [ "$(gf mem)" -gt 0 ] && [ "$(gf mem)" -le "$max" ] ||
    { echo "MemTotal $(gf mem) is not within the unit's MemoryMax $max"; exit 1; }
  gf init | grep -q '^/usr/bin/tini -- .*/\.venv/bin/hermes gateway run' || { echo "PID 1 is not tini over hermes: $(gf init)"; exit 1; }
  # runsc makes a missing mount target on the root itself: nothing in the
  # shared image may be newer than this sandbox's bundle.
  newer=$(find "/data/opt/root-$botroot" -xdev -newer "/run/bot-sandbox/$name/config.json" -print -quit 2>/dev/null || true)
  [ -z "$newer" ] || { echo "the start wrote into the shared image: $newer"; exit 1; }
  # What runsc made there before the overlay (2026-12-01, root-20261201): a
  # sandbox's mount points, which name bots. build-root leaves /data empty.
  left=""
  img=/data/opt/root-$botroot
  [ -z "$(find "$img/data" -mindepth 1 -print -quit 2>/dev/null || true)" ] || left="$img/data/*"
  for p in run/systemd var/backups/self; do
    if [ -e "$img/$p" ] || [ -L "$img/$p" ]; then left="$left $img/$p"; fi
  done
  [ -z "$left" ] || { echo "mount points left in the shared image (remove them, or build a new image): $left"; exit 1; }
  echo "gVisor $(gf kernel), host bot, memory $(gf mem) <= $max, tini over hermes, image untouched"
fi

# The backup copies a bot's databases with this helper, as the bot and
# non-dumpable (ops/druzhok-backup). One real copy, shaped like stage_db: into
# a dir the bot owns, then checked by root without trusting that dir.
echo "== backup copy helper"
helper=/usr/local/lib/druzhok/sqlite-copy
cmp -s "$ops/../apps/druzhok/priv/sqlite-copy/sqlite_copy.py" "$helper" || { echo "$helper is missing or stale: install it (CLAUDE.md, deploy recipe)"; exit 1; }
cmp -s "$ops/druzhok-backup" /usr/local/sbin/druzhok-backup || { echo "/usr/local/sbin/druzhok-backup is missing or stale: install it (CLAUDE.md, deploy recipe)"; exit 1; }
[ "$(stat -c %U "$helper")" = root ] && [ "$(stat -c %U /usr/local/sbin/druzhok-backup)" = root ] || { echo "the backup helper or script is not root's"; exit 1; }
src_db=$(find "/data/tenants/$name" -mindepth 1 -maxdepth 1 -type f -name '*.db' -user "bot-$name" | head -n 1)
if [ -n "$src_db" ] && gvisor; then
  # Never past the bot's lock (a wake may start the sandbox mid-copy, and SQLite
  # locks do not cross it): db-copy below, which takes it, only.
  echo "gvisor: the host helper runs only through db-copy"
elif [ -n "$src_db" ]; then
  work=$(mktemp -d /data/.smoke-copy.XXXXXX)
  chown "bot-$name:bot-$name" "$work"; chmod 0700 "$work"
  if env -i PATH=/usr/bin:/bin timeout -k 5 60 "$helper" "$uid" "$(id -g "bot-$name")" "$src_db" "$work/copy" \
      && [ -f "$work/copy" ] && [ ! -L "$work/copy" ] && [ "$(stat -c %h "$work/copy")" = 1 ] \
      && [ "$(stat -c %u "$work/copy")" = "$uid" ] && [ "$(head -c 15 "$work/copy")" = "SQLite format 3" ]; then
    rm -rf "$work"; echo "copied $(basename "$src_db") as uid $uid"
  else
    rm -rf "$work"; echo "the backup helper did not copy $src_db as the bot"; exit 1
  fi
fi
if [ -n "$src_db" ]; then
  # And as druzhok-backup does now: through druzhok-ctl db-copy (inside a
  # running sandbox for a gvisor bot), into a dir only root may write.
  work=$(mktemp -d /data/.smoke-copy.XXXXXX)
  if druzhok-ctl db-copy "$name" "$src_db" "$work/copy" && [ -f "$work/copy" ] && [ ! -L "$work/copy" ] \
      && [ "$(stat -c %u "$work/copy")" = 0 ] && [ "$(head -c 15 "$work/copy")" = "SQLite format 3" ]; then
    rm -rf "$work"; echo "db-copy made $(basename "$src_db")"
  else
    rm -rf "$work"; echo "druzhok-ctl db-copy did not copy $src_db"; exit 1
  fi
  cmp -s "$ops/../apps/druzhok/priv/sqlite-copy/sqlite_copy.py" /usr/local/lib/bot-tools/sqlite-copy.py ||
    { echo "/usr/local/lib/bot-tools/sqlite-copy.py is missing or stale: install it (CLAUDE.md, deploy recipe)"; exit 1; }
else
  echo "no database in the bot's dir; skipped"
fi

# Without ops/patch-mnemosyne.py recall silently drops to keyword-only.
echo "== mnemosyne embeddings allowed on loopback and the bots' gateway"
"$venv_bin/python" "$ops/patch-mnemosyne.py" --verify "$hermes_tree" || exit 1

# Without ops/patch-openai.py every bot loads the whole openai SDK (~20-30 MB more each).
echo "== openai SDK loads lazily"
"$venv_bin/python" "$ops/patch-openai.py" --verify "$hermes_tree" || exit 1

echo "== page fetch (/v2/scrape via ruoc)"
# Every page is parsed in its own sandboxed unit (ops/fetch-extract), from
# root's copies only. A bad id is refused (from druzhok, through its sudo
# rule), and the probe proves the unit's limits on this systemd.
cmp -s "$ops/fetch-extract" /usr/local/lib/druzhok/fetch-extract || { echo "/usr/local/lib/druzhok/fetch-extract is missing or stale: install it (CLAUDE.md, deploy recipe)"; exit 1; }
[ "$(stat -c %U /usr/local/lib/druzhok/fetch-extract)" = root ] || { echo "the fetch-extract helper is not root's"; exit 1; }
cmp -s "$ops/../apps/druzhok/priv/fetch-worker/worker.py" /usr/local/lib/druzhok/fetch-worker.py || { echo "/usr/local/lib/druzhok/fetch-worker.py is missing or stale: install it (CLAUDE.md, deploy recipe)"; exit 1; }
id -u cleo-fetch >/dev/null 2>&1 || { echo "no cleo-fetch user"; exit 1; }
fx=0; sudo -u druzhok sudo -n /usr/local/lib/druzhok/fetch-extract x >/dev/null 2>&1 || fx=$?
[ "$fx" = 2 ] || { echo "fetch-extract with a bad id exited $fx, not 2"; exit 1; }
probe=$(/usr/local/lib/druzhok/fetch-extract --self-check) || { echo "fetch-extract --self-check failed: $probe"; exit 1; }
[ "$probe" = "net:none unix:refused data:hidden etc-druzhok:hidden user:cleo-fetch tmp:capped shm:closed" ] || { echo "fetch-extract --self-check: $probe"; exit 1; }
echo "fetch sandbox ok"
key=$(run "IO.puts(Druzhok.Repo.get_by!(Druzhok.Instance, name: \"$name\").tenant_key)" | tail -1)
scrape=$(curl -s -m 60 -H "Authorization: Bearer $key" -H 'Content-Type: application/json' \
  -d '{"url":"https://example.com","formats":["markdown"]}' http://127.0.0.1:4000/v2/scrape)
echo "$scrape" | head -c 200; echo
echo "$scrape" | grep -q '"success":true' || { echo "scrape failed"; exit 1; }

if [ -n "$chat" ]; then
  echo "== telegram nudge"
  mgr=$(run 'IO.puts(Druzhok.Settings.get("manager_bot_token") || "")' | tail -1)
  if [ -n "$mgr" ]; then
    curl -s "https://api.telegram.org/bot$mgr/sendMessage" -d chat_id="$chat" -d text="smoke($name): now message the bot and confirm it replies" >/dev/null
    echo "nudge sent to chat $chat — confirm the reply manually"
  else
    echo "no manager bot token; skipping nudge"
  fi
fi
echo "SMOKE OK"
