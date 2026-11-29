---
worth: later
where: ops/druzhok-ctl:526
added: 2026-11-29
---
# bot-netns@ stays active after its netns is removed by hand

`bot-netns@<name>` is a RemainAfterExit oneshot, so if someone runs `ip netns del <name>` it still reads active and
`start`/`exec` do not rebuild the netns; the bot then fails to start until `systemctl restart bot-netns@<name>`.
Deferred by the bot-netns worker (branch `bot-netns`). Unknown: whether hand removal ever happens outside debugging;
`netns-up` on every start would cover it.
