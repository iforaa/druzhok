---
worth: yes
where: ops/smoke.sh:327
added: 2026-12-08
---
# smoke checks bot-dns's config but not its unit file

`ops/smoke.sh` compares the installed `bot-dns.conf` with the repo, but not
`/etc/systemd/system/bot-dns.service` with `ops/bot-net/bot-dns.service`, so a stale or hand-edited unit
(user, capabilities, limits) goes unnoticed. One more `cmp -s` line.
