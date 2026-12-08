---
worth: yes
added: 2026-12-08
---
# every deploy's rsync exits 23 on ops/druzhok-backup

On druzhok-a2, `~/druzhok/ops/druzhok-backup` is owned by `druzhok` (mode 644), so the deploy rsync as
`ubuntu` cannot set its times and exits 23, though the content is synced. Deploy scripts must tolerate 23,
which can hide a real failure. Fix on the host: `sudo chown ubuntu: ~/druzhok/ops/druzhok-backup`, then
check what makes it druzhok-owned (a deploy step that installs from there).
