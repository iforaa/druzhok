---
worth: later
where: apps/druzhok/lib/druzhok/lifecycle/bot.ex:609
added: 2026-12-06
---
# storage gc runs inside the bot's lifecycle controller

After a bot falls asleep, `storage_gc/2` runs `druzhok-ctl storage-gc` synchronously in the controller, so a wake,
stop or delete arriving then waits for it (up to `RuntimeMaxSec` 30 s plus unit setup). Deliberate: it keeps a start
out while gc deletes. A monitored Task with the start held until it reports would remove the wait.
Open: whether the wait is ever felt. On prod 2026-12-06 a gc took well under a second («storage gc freed nothing»);
worth doing only if a slow gc shows up in the `[life]` log.
