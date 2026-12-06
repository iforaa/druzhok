---
worth: yes
where: ops/druzhok-ctl:1070
added: 2026-12-06
---
# db-copy stages its state.db copy inside the bot's quota

`db_copy` writes the full `state.db` copy as the bot's uid before moving it out, so the copy counts against the bot's
disk limit. On a bot near or at its limit (dzharvis on 2026-12-05) the copy fails, which breaks the pre-move backup in
update-hermes and any operator snapshot exactly when they matter most. Reported as pre-existing by the bot storage
workers (D1/D2). Fix: stage the copy outside the tenant tree, or as a uid without a quota.
