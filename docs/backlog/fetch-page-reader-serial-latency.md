---
worth: later
where: apps/druzhok/lib/druzhok/fetch/worker.ex:13
added: 2026-12-08
---
# page reading is serial, so parallel fetches can time out

Every page pays sudo, a unit start, a cold Python import and a synchronous `--stop`, inside one serialized
GenServer. One page took 0.84 s on prod (2026-12-08), but under parallel fetches queued requests may run
out of their 40 s budget. Unknown that settles it: the real queue wait on the host under load
(`[fetch]` log lines give per-page time). A warm pool was left out of the spec on purpose.
