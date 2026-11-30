---
worth: yes
where: apps/druzhok/lib/druzhok/cabinet.ex:298
added: 2026-11-30
---
# first-tasks buttons sit in the keyboard area instead of on the bot's first message

On the owner's first private /start, `Cabinet.first_tasks/1` sends «Попробуйте — нажмите кнопку внизу:» with a
reply keyboard of up to four ready requests (🎨 draw, ⏰ remind, 🔎 news, 💡 what can you do). They take the
place of the phone's keyboard. The owner wants them gone from there and shown as inline buttons on that first
message instead.

The catch: an inline button sends a `callback_query`, not a text message, so hermes would not see a request.
Druzhok's webhook would have to catch those callbacks (own `callback_data` prefix, owner only) and hand the
button's text to the bot as if the owner had typed it, then remove the buttons or mark the one used. The
music work (voice-music spec, «Оплатить» buttons) adds the same druzhok-side callback handling before `Inbox`,
so build on that once it lands. Also change the line's wording («внизу») and drop `one_time_keyboard`.
