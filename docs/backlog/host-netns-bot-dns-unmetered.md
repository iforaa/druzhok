---
worth: yes
where: ops/nftables-druzhok.nft:82
added: 2026-12-08
---
# DNS from bots in the host's network is not rate-limited

The per-bot DNS meter (#82) sits in `bot_in`, so it covers only bots with their own netns. Bots still in the
host netns (3 of 20 on 2026-12-08) reach bot-dns through `bot_egress`, where port 53 is accepted with no
meter. One such bot can use up dnsmasq's shared forward pool. A `meta skuid` meter in `bot_egress` would
cover them, the same way `tg_per_bot` does for Telegram.
