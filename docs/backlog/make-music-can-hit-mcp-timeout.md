---
worth: later
where: apps/druzhok/lib/druzhok/runtime/hermes.ex:789
added: 2026-12-01
---
# cleohub_make_music can hit hermes's 30 s MCP timeout

`Druzhok.Music.request_tool/2` stores the `music_jobs` row and then sends the owner the «Оплатить» message
through Telegram `sendMessage` before it answers the tool call. If Telegram is slow, the call can pass hermes's
per-call MCP `timeout` of 30 s (`Runtime.Hermes.cleohub_mcp/0`). The bot then thinks the request failed and may
try again. The row lock refuses a second request while the first is unfinished, so the owner is never charged
twice, but the bot tells the owner something confusing.

Fix: raise `timeout` for the cleohub server, or answer the tool before sending the Telegram message. Raising it
changes every bot's config. Left from the voice-and-music work (PR #65). Not seen in production yet: the first
live call answered in 167 ms. Worth fixing only if a timeout shows up in the logs.
