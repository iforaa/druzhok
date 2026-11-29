---
worth: later
where: apps/druzhok/lib/druzhok/host/systemd.ex:78
added: 2026-11-29
---
# proxy_url names 10.77.0.1 without checking druzhok listens there

`Host.Systemd.net_isolation?/0` is always true, so every bot gets `http://10.77.0.1:4000/v1` without a check that
druzhok binds 0.0.0.0 or that `druzhok0` exists. Today this rests on the deploy order in CLAUDE.md (host prep before
any bot restarts on the new code). Deferred by the bot-netns worker (branch `bot-netns`). Unknown: whether a box ever
gets this code without the host prep; a boot-time check in druzhok would remove the dependency.
