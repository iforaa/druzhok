---
worth: later
where: apps/druzhok/lib/druzhok/fetch/worker.ex:329
added: 2026-12-08
---
# a parser crash and a helper refusal log the same error

An OOM kill or a MuPDF segfault before the reply logs "page reading answers worker_down" at error level, the
same as the helper refusing to run. Alerting on that line would be noisy. Worth splitting only once
someone alerts on `[fetch]` errors.
