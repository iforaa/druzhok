---
worth: yes
where: apps/druzhok/lib/druzhok/lifecycle/idle.ex:180
added: 2026-11-29
---
# Idle counts hermes's code-runner as busy forever

`Idle.check`'s `:processes` rule counts every process in the bot's cgroup. hermes's code-execution kernel
(`hermes_kernel_runner.py`) and its `process_supervisor.sh` stay alive after a turn, so the bot reads
`{:busy, {:procs, 3}}` indefinitely: seen on dzharvis_9cc7 on 2026-11-29 (helpers 50 min old, no turn since). If the
sleep and drain paths use the same check, that bot may never sleep, which costs memory and blocks quiet restarts.
Fix direction: ignore these two known helpers, or let hermes stop its kernel when idle.
