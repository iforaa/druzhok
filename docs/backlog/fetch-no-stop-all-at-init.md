---
worth: yes
where: ops/fetch-extract:83
added: 2026-12-08
---
# a leftover page unit can overlap the next one after a druzhok crash

`RemoveIPC=yes` on the shared `cleo-fetch` user assumes page units never overlap. If druzhok is killed past
its 50 s shutdown, `terminate` never runs and the worker forgets the running unit, so after restart a new
unit can overlap the old one for up to `RuntimeMaxSec=45`, and RemoveIPC can clear its IPC. A
`fetch-extract --stop-all` called from the worker's `init` (`fetch/worker.ex:69`) would close it.
