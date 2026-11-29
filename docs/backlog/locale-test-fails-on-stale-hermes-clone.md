---
worth: yes
where: apps/druzhok/test/druzhok/runtime/hermes/locale_test.exs:154
added: 2026-11-29
---
# LocaleTest fails against the stale local hermes-agent clone

The locale audit compares druzhok's overrides with the catalog in the local `hermes-agent/` clone, which is on a
2026-10-26 `main` and lacks `gateway.exec_approval.truncated_deny_only`, so 2 tests fail locally on any branch.
Prod runs `origin/main` of the fork. Fix: refresh the clone (`git -C hermes-agent` to `origin/main`), or point the
test at `origin/main` via `git show`. Seen in the bot-netns full-suite run.
