#!/usr/bin/env bash
# host-input-firewall.sh — load ops/nftables-host-input.nft without risking the
# only way into the box. Run as root. The work is ops/nft-apply-confirm.sh's;
# this names the table, its file and where confirm saves it.
#
#   apply     schedule the rollback, then load the rules (live only, nothing saved)
#   confirm   cancel the rollback and save the rules, so a reboot keeps them
#   rollback  put back what was there before an unconfirmed apply, now
#   remove    drop a confirmed firewall: live table and saved file
#   status    table, pending rollback, drop counter
#
# Rules reach /etc/nftables.d only on confirm, so a reboot also undoes an
# unconfirmed apply. (The bot sets survive a reload of /etc/nftables.conf:
# druzhok-ctl saves their members to /etc/nftables.d/druzhok.zz-members.nft.)
set -euo pipefail

OPS=$(cd "$(dirname "$0")" && pwd)
RULES=${HOST_INPUT_RULES:-$OPS/nftables-host-input.nft}
SAVED=${HOST_INPUT_SAVED:-/etc/nftables.d/host-input.nft}
export NFT_CONFIRM_CONF=${HOST_INPUT_NFT_CONF:-/etc/nftables.conf}
export NFT_CONFIRM_STATE=${HOST_INPUT_STATE:-/run/druzhok-host-input}

usage() { echo "host-input-firewall: usage: $0 apply|confirm|rollback|remove|status" >&2; exit 1; }
[ $# -eq 1 ] || usage

case "$1" in
  apply) exec "$OPS/nft-apply-confirm.sh" apply "$RULES" "$SAVED" ;;
  confirm|rollback|status) exec "$OPS/nft-apply-confirm.sh" "$1" inet host_input ;;
  remove) exec "$OPS/nft-apply-confirm.sh" remove inet host_input "$SAVED" ;;
  *) usage ;;
esac
