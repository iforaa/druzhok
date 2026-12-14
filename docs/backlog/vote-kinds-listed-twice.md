---
worth: later
where: apps/druzhok/lib/druzhok/group_chats.ex:94
added: 2026-12-14
---
# chat_of lists the vote update kinds again instead of using vote?/1

`chat_of/1` skips `"poll"` and `"poll_answer"` with its own list rather than calling `vote?/1` (line 80), so
the two can drift apart if Telegram adds another vote-like update. Today `gate/3` checks `vote?/1` first, so
`chat_of` never sees a vote and nothing is wrong. Surfaced by the polls worker's revmux round (PR #102).
Worth it only if Telegram adds a new chatless vote update; until then it is a one-line tidy.
