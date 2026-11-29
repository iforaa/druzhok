#!/usr/bin/env bash
# nft-apply-confirm.sh — load one nft table without risking the only way into
# the box. Run as root. Installed as /usr/local/sbin/nft-apply-confirm, where
# `druzhok-ctl nft-reload --confirm-timer` calls it; host_input goes through
# ops/host-input-firewall.sh, which calls it from the repo.
#
#   apply <rules.nft> <saved path> [--save <file>] [--members <command>]
#             schedule the rollback, then load the rules (live only, nothing saved).
#             The file must start with the atomic header `table F T` (or
#             `table F T {}`) and `delete table F T`, which names the table.
#             --save: what confirm writes to <saved path> (default: the rules).
#             --members: a command whose output is added to the old table in
#             the rollback's transaction, run when the rollback runs (the bot
#             sets: their members are not in the snapshot taken now).
#   confirm <family> <table>    cancel the rollback and save, so a reboot keeps it
#   rollback <family> <table>   put back what was there before an unconfirmed apply, now
#   remove <family> <table> <saved path>   drop a confirmed table: live and saved
#   status <family> <table>     table, pending rollback, drop counters
#   fire <family> <table>       what the timer runs; not by hand
#
# The rollback is a systemd timer, so it fires when the SSH session is gone. The
# rules reach <saved path> only on confirm, so a reboot also undoes an
# unconfirmed apply. Don't use `systemctl reload|restart nftables` here:
# /etc/nftables.conf starts with `flush ruleset`, which loads the saved rules
# instead of this pending table and drops fail2ban's bans.
set -euo pipefail

AFTER_S=300
NFT_CONF=${NFT_CONFIRM_CONF:-/etc/nftables.conf}
SELF=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")

die() { echo "nft-apply-confirm: $*" >&2; exit 1; }

# Per table, so host_input and druzhok can both wait for a confirm.
init_table() {
  FAMILY=$1 TABLE=$2
  [[ "$FAMILY" =~ ^(inet|ip|ip6)$ ]] || die "bad family: $FAMILY"
  [[ "$TABLE" =~ ^[a-z][a-z0-9_]{0,31}$ ]] || die "bad table: $TABLE"
  STATE=${NFT_CONFIRM_STATE:-/run/druzhok-nft-$FAMILY-$TABLE}
  UNIT=druzhok-nft-rollback-$FAMILY-${TABLE//_/-}
}

table_exists() { nft list table "$FAMILY" "$TABLE" >/dev/null 2>&1; }

# Without counters' values and set elements (-t), so a live table can be
# compared with itself later even after a bot start re-added its uid.
table_hash() {
  nft -s -t list table "$FAMILY" "$TABLE" | sed -E 's/counter packets [0-9]+ bytes [0-9]+/counter/' | sha256sum | cut -d' ' -f1
}

pending() { systemctl is-active --quiet "$UNIT.timer"; }

cancel_timer() { systemctl stop "$UNIT.timer" "$UNIT.service" 2>/dev/null || true; }

# The table a rules file replaces, from its atomic header: its first two
# statements must be `table F T [{}]` and `delete table F T`.
header_table() {
  local stmts first second
  stmts=$(grep -vE '^[[:space:]]*(#|$)' "$1" | head -n 2 || true)
  first=$(sed -n 1p <<<"$stmts"); second=$(sed -n 2p <<<"$stmts")
  if [[ "$first" =~ ^table\ ([a-z0-9]+)\ ([a-z0-9_]+)(\ \{\})?$ ]] &&
     [ "$second" = "delete table ${BASH_REMATCH[1]} ${BASH_REMATCH[2]}" ]; then
    echo "${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
  else
    die "$1 does not start with the atomic header (table F T / delete table F T)"
  fi
}

preflight() {
  local rules=$1
  nft -c -f "$rules" || die "rules do not parse, nothing changed"
  # Rules allow 22 only; another sshd port would lock everybody out.
  local ports
  ports=$(sshd -T 2>/dev/null | awk '$1 == "port" { print $2 }' | sort -u) ||
    die "sshd -T failed, cannot tell its port: fix sshd first"
  [ "$ports" = 22 ] || die "sshd must listen on 22 only, got: ${ports:-nothing}"
  # confirm saves there; a directory that is not loaded would lose the rules at boot.
  grep -qE '^[[:space:]]*include "/etc/nftables\.d/\*\.nft"' "$NFT_CONF" ||
    die "$NFT_CONF does not include /etc/nftables.d/*.nft"
}

apply() {
  local rules=$1 saved=$2; shift 2
  local save_src=$rules members=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --save) save_src=${2:?--save needs a file}; shift 2 ;;
      --members) members=${2:?--members needs a command}; shift 2 ;;
      *) die "unknown option: $1" ;;
    esac
  done
  [ -r "$rules" ] || die "no rules file: $rules"
  [ -r "$save_src" ] || die "no file to save: $save_src"
  # shellcheck disable=SC2046
  init_table $(header_table "$rules")
  lock
  pending && die "a rollback is pending: run confirm or rollback first"
  preflight "$rules"
  rm -rf "$STATE"; mkdir -p "$STATE"
  cp "$rules" "$STATE/applied.nft"
  cp "$save_src" "$STATE/save.nft"
  printf '%s\n' "$saved" > "$STATE/saved_path"
  if [ -n "$members" ]; then printf '%s\n' "$members" > "$STATE/members_cmd"; fi
  # The same atomic header as the rules file, then the table as it stands now.
  {
    echo "table $FAMILY $TABLE"
    echo "delete table $FAMILY $TABLE"
    if table_exists; then nft -s list table "$FAMILY" "$TABLE"; fi
  } > "$STATE/previous.nft"
  nft -c -f "$STATE/previous.nft" || die "cannot build a rollback, nothing changed"

  # The rollback exists before the rules do: no window without one. A timer that
  # failed earlier stays loaded under this name, so clear it first.
  systemctl reset-failed "$UNIT.timer" "$UNIT.service" 2>/dev/null || true
  systemd-run --quiet --unit="$UNIT" --on-active="$AFTER_S" --timer-property=AccuracySec=1s \
    --setenv=NFT_CONFIRM_STATE="$STATE" --setenv=NFT_CONFIRM_CONF="$NFT_CONF" \
    "$SELF" fire "$FAMILY" "$TABLE" || die "cannot schedule the rollback, nothing changed"

  if ! nft -f "$STATE/applied.nft"; then
    cancel_timer
    die "rules did not load, previous table left in place"
  fi
  table_hash > "$STATE/applied.hash"
  echo "applied $FAMILY $TABLE. Rolls back in ${AFTER_S} s unless you run: $SELF confirm $FAMILY $TABLE"
  echo "From a NEW ssh session and from outside the box, check ssh and the demo first."
}

# The old table, with the members as they are now when a command gives them,
# as one transaction. A members command that fails does not stop the rollback:
# the snapshot alone goes back (its members are those of the apply), and a
# bot added since must be added again.
restore() {
  if [ -s "$STATE/members_cmd" ]; then
    local cmd
    cmd=$(cat "$STATE/members_cmd")
    if { cat "$STATE/previous.nft"; $cmd; } > "$STATE/rollback.nft"; then
      nft -f "$STATE/rollback.nft"
      return
    fi
    echo "nft-apply-confirm: '$cmd' failed: restoring the snapshot alone; run 'druzhok-ctl sync-nft' and restart bots made since the apply" >&2
  fi
  nft -f "$STATE/previous.nft"
}

fire() {
  [ -f "$STATE/previous.nft" ] || die "nothing to roll back to in $STATE"
  restore || die "the rollback did not load"
  echo "rolled back $FAMILY $TABLE"
}

confirm() {
  lock
  pending || die "no rollback pending: nothing to confirm (it may have fired; see status)"
  cancel_timer
  # The timer may have fired just before it was stopped.
  if ! table_exists || [ "$(table_hash)" != "$(cat "$STATE/applied.hash")" ]; then
    die "the rollback already ran, nothing saved: apply again"
  fi
  local saved tmp
  saved=$(cat "$STATE/saved_path")
  # A dot name: the include glob does not match it, and the rename is atomic.
  tmp="$(dirname "$saved")/.$(basename "$saved").tmp"
  install -m 0644 -o root -g root "$STATE/save.nft" "$tmp"
  # The check below reads the include glob, so the rules must be in place for it.
  if [ -f "$saved" ]; then cp -p "$saved" "$STATE/saved.prev"; fi
  mv -f "$tmp" "$saved"
  # A broken conf fails nftables.service at boot, and bot egress lock with it.
  if ! nft -c -f "$NFT_CONF"; then
    if [ -f "$STATE/saved.prev" ]; then mv -f "$STATE/saved.prev" "$saved"; else rm -f "$saved"; fi
    die "$NFT_CONF does not parse with the new rules: saved file left as it was, the new table stays live until reboot"
  fi
  rm -rf "$STATE"
  echo "confirmed and saved to $saved"
}

rollback() {
  lock
  pending || die "no rollback pending (a confirmed table is undone with remove)"
  # The timer goes only once the old rules are back: if this load fails, it still fires.
  restore || die "could not restore the old rules; the timer is still pending"
  cancel_timer
  rm -rf "$STATE"
  echo "rolled back"
}

remove() {
  local saved=$1
  # Without inet druzhok every bot's egress is open.
  [ "$FAMILY $TABLE" != "inet druzhok" ] || die "inet druzhok is never removed"
  lock
  pending && die "a rollback is pending: run confirm or rollback first"
  rm -f "$saved"
  if table_exists; then nft delete table "$FAMILY" "$TABLE"; fi
  echo "removed"
}

status() {
  if table_exists; then echo "table: loaded"; else echo "table: none"; fi
  if pending; then
    echo "rollback: pending"
    systemctl list-timers --no-legend "$UNIT.timer" || true
  else
    echo "rollback: none"
  fi
  if table_exists; then
    nft list table "$FAMILY" "$TABLE" | grep -E 'counter packets [0-9]+ bytes [0-9]+ drop' || true
  fi
}

lock() {
  exec 9> "$STATE.lock"
  flock -n 9 || die "another run is in progress"
}

usage() {
  die "usage: $0 apply <rules.nft> <saved path> [--save <file>] [--members <command>] | confirm|rollback|status|fire <family> <table> | remove <family> <table> <saved path>"
}

[ "$(id -u)" -eq 0 ] || die "must run as root"
[ $# -ge 1 ] || usage

case "$1" in
  apply)
    [ $# -ge 3 ] || usage
    shift; apply "$@"
    ;;
  confirm|rollback|status|fire)
    [ $# -eq 3 ] || usage
    init_table "$2" "$3"
    "$1"
    ;;
  remove)
    [ $# -eq 4 ] || usage
    init_table "$2" "$3"
    remove "$4"
    ;;
  *) usage ;;
esac
