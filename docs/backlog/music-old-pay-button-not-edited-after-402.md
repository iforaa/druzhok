---
worth: later
where: apps/druzhok/lib/druzhok/music.ex
added: 2026-12-16
---
# old «Оплатить» text stays when payment beats the pay message id

The pay message id is stored only while the row is `awaiting_owner` (music-redo, `ask_owner/2`). If the owner taps
«Оплатить» before Telegram returns the message id, the row is already `submitting` and the id is not stored. A
402 then puts the row back to `awaiting_owner`, and a later replacement cannot edit that old message: its text
and button stay, though its token answers 409 `music_superseded`, so no money moves. Rare (the tap must beat
sendMessage's reply). Open question: worth storing the id regardless of status, given it only changes the text?
