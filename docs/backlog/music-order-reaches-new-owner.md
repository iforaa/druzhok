---
worth: later
where: apps/druzhok/lib/druzhok/music.ex
added: 2026-12-16
---
# a song order stored before an owner change can reach the new owner

A `music_jobs` row is not bound to the owner who asked for it: `send_claimed/1` reloads the instance and sends the
«Оплатить» message (and later the song) to whoever owns the bot then. An order placed just before the operator
changes `owner_telegram_id` can reach the new owner with the old owner's caption and lyrics. Pre-existing; the
music-redo PR re-checks the owner only when a new order replaces an unpaid one (`request_tool/2`'s transaction).
Open question: should an owner change cancel the bot's unpaid and running orders (like reminders do), or should
each row store its owner? Settles the fix.
