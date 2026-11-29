---
worth: later
where: apps/druzhok/lib/druzhok/lifecycle/bot.ex:477
added: 2026-11-29
---
# started_net_isolated stays stale if druzhok dies during a start

`started_net_isolated` is written in `Lifecycle.Bot.started/4`, after systemd has started the unit. If druzhok dies in
between, an isolated bot that is running in its netns still has the old `false`, so the relay posts to 127.0.0.1 and
DocsAuth refuses its conversions until its next managed restart. Deferred by the bot-netns worker (PR "Give each bot
its own network namespace"; code on branch `bot-netns` until it merges). Unknown that settles it: whether this
window is ever hit in practice; reading the running unit's netns at controller boot would close it.
