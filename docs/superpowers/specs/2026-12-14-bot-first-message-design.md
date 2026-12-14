# A new bot's first message

Status: draft for review, round 3, 2026-12-14. Owner: Igor.

Round 1 (revmux `spec-bot-first-message/01-initial`) found that hermes refuses a plugin turn in a chat with no
human message (`gateway/run_plugin_injection.py` `_plugin_origin_admissible`), so the welcome cannot be a
host-events turn: druzhok sends it and hermes gets the context with the owner's reply. Round 2
(`02-after-fix`) tightened the state machine: no resend after a maybe-delivered send, the owner speaking
forbids a later send, no poller for polling bots, 4xx is final, the dead column stays.

## Problem

A new owner creates a bot through the superbot, Telegram opens the new bot's chat with a big START, and
sometimes nothing ever appears there. On 2026-12-14 `menya_zovut_irina_bo_c336` was created at 13:47:41;
its owner says she pressed Start; no update reached druzhok until her own text two hours later.

Even when /start arrives, the first thing the owner reads is «Настройки, тариф и память бота — в Кабинете.»
with a button (`Druzhok.Cabinet.start_notice/1`), then hermes's fixed «👋 Привет! Я … Пишите что угодно…»
(`gateway.start.greeting`). Neither welcomes.

## Findings (2026-12-14)

1. Neither druzhok nor hermes can lose a delivered /start: no `drop_pending_updates`, no `getUpdates` or
   `deleteWebhook` on a bot token, hermes re-sets the same URL and secret, a wrong secret is a logged 401, the
   group gate passes private chats. Codex and revmux round 1 agree.
2. Telegram opens the new bot's chat, START included, the moment «Создать» is tapped. Druzhok needs about
   5-15 s more (superbot poll, token, ruoc, row, `setWebhook`, first start; test bot: row 17:49:30, running
   17:49:46).
3. A bot cannot write first, managed or not. Test bot `test_start_0eca`, START not pressed:
   `setChatMenuButton(owner)` → `400 user not found`, `sendMessage(owner)` → `400 chat not found`. After START
   /start arrived at once and both replies went out.
4. Irina's bot got its menu button at 13:47:55 without error, so Telegram already knew her: her Start had
   registered, but its /start never reached the webhook. Most likely she tapped Start inside the window of
   finding 2. Not proved; the design does not depend on the cause.
5. Hermes cannot be told the welcome before the owner writes (round 1). A message druzhok sends with the
   bot's token never reaches hermes. So hermes learns about the welcome from the owner's reply.

## Goal

Every new owner of a webhook bot who has pressed Start, whether or not the /start reached us, gets one welcome
from the bot, and hermes knows what the owner's answer answers. At most one welcome per bot (a rare missed one
is accepted, a double one is not), never after the owner has written, never after /new or another /start.

Non-goals: example-task buttons, per-character wording, a welcome for existing bots, the superbot's messages,
an owner who never pressed Start (Telegram does not allow it), polling-mode bots (below), any change to
hermes's own /start greeting.

## The welcome

ru (bot `language` ru, the default):

> Привет! Я {имя}. Говорят, первое впечатление нельзя произвести дважды, так что я немного волнуюсь 😅
> Давайте по-простому: что бы вы с радостью сбросили с плеч на этой неделе?

en:

> Hi! I'm {name}. They say you never get a second chance at a first impression, so I'm a little nervous 😅
> Let's keep it simple: what would you happily take off your plate this week?

`{имя}` is the row's `display_name`, else the bot's Telegram first name. Plain text (no parse mode), one emoji,
no button (the «Кабинет» menu button next to the input stays). Sent by druzhok with the bot's token
(`Telegram.API.send_message_status/5`): exact wording, no model call, no wake needed.

## Design

### State: `instances.greeting_*`

Named "greeting" because `welcome_message` already means the text sent to a newly approved user.

- `greeting_state`: `"new"` (new bot, nothing decided), `"sending"`, `"sent"`, `"skipped"`.
- `greeting_start_at`: when druzhok received the owner's first /start (proof they pressed Start).
- `greeting_owner_spoke_at`: when druzhok first stored any owner private update other than that /start.
- `greeting_claimed_at`, `greeted_at`.
- `greeting_reply_pending`: boolean, the owner's next message gets the context (below).

The migration adds `greeting_state` with the column default `"skipped"`, so every existing row, and any row
the previous release inserts later (between migrating and restarting, or during a rollback), is never
greeted. `BotManager.insert/3` in the new release writes `greeting_state: "new"` explicitly: only bots it
creates are greeted. (Not nil: Ecto leaves nil fields out of an INSERT, so the column default would win.) `first_tasks_sent_at` stays as it is (the previous release still declares it; dropping it would
break a rollback).

Every transition is one conditional update on the current state; the one that changes a row acts, the rest do
nothing. Only `"new" → "sending"` sends, and it also requires `greeting_owner_spoke_at` to be null.

### The owner's updates (webhook bots)

In `TelegramWebhookController.store/2`, after `GroupChats.gate/3` passes and before `enqueue/4`, for a private
message from the row's owner:

- **state `"new"`, `/start` or `/start <param>`, owner has not spoken**: set `greeting_start_at`. The update
  is not enqueued: druzhok answers 200 and runs `retry_cabinet_button/2` as for any owner message. Hermes
  never sees that /start.
  - Row `active` (the bot was started): take `"new" → "sending"` and send the welcome in the background
    (`Druzhok.Greeting.send/1`). If the claim is lost (a race), the update goes on as usual instead.
  - Row not yet `active`: a /start pressed during creation, which Telegram pushes as soon as `setWebhook`
    succeeds, before `BotManager.start/2` sets `active` (the Provisioner's privacy call sits between them).
    The state stays `"new"`; `greeting_start_at` is the proof the poller sends on once the row is active.
- **state `"new"` or `"sending"`, anything else** (text, voice, another command, a /start while sending): set
  `greeting_owner_spoke_at` if null, take `"new" → "skipped"` when the state is `"new"`, and go on as usual. A
  `"sending"` row keeps its send, but whatever that send's outcome, it is never sent again.
- **state `"sent"`**: the reply context rule below.
- **state `"skipped"`**: nothing.

A Telegram retry of a dropped /start finds the state no longer `"new"` and is enqueued as an ordinary /start:
only possible when our 200 was lost; hermes answers it with its usual greeting.

The controller's moduledoc lists what it answers 200 without storing (today: what `GroupChats` refuses); it
gains "the owner's first /start, answered by the greeting instead".

### The poller (webhook bots, the lost /start)

`Druzhok.Greeting.Poller`, druzhok.service only (like `Music.Poller`), every 10 s, resumes at boot. It sends
for rows that are:

- `greeting_state` `"new"`, `greeting_owner_spoke_at` null, `telegram_mode` `webhook`, active, not deleting,
  with an owner and a token,
- proven to have pressed Start, either way:
  - `greeting_start_at` set (a /start druzhok saw: during creation, or a first send that failed before
    reaching Telegram) and under 24 h old: sent at the next pass, no wait;
  - or `cabinet_menu_set` true (Telegram accepted the owner for this bot, which per finding 3 happens only
    after Start), the row created over 45 s ago (the first start takes about 15 s; a /start that is merely
    slow gets 30 s to arrive and take the first-update rule) and under 24 h ago.

For rows that meet everything but the proof, the poller calls `Cabinet.sync/1` at most once a minute each,
so a menu button whose first attempt failed is tried again (the existing triggers are a start, a wake, an
owner message and the out-of-money notice, none of which an idle new bot may get).

The 24 h windows bound only the poller, counted from the /start when druzhok saw one and from creation
otherwise. The first-update rule has no age limit: an owner who opens the bot on day 2 and presses Start
still gets the welcome, and a transient failure of that send is retried for 24 h from that /start.

Stuck rows: `"sending"` older than 2 min (druzhok died mid-send) becomes `"sent"` with `greeted_at` null:
it may have reached Telegram, so it is never resent.

### Sending

`Druzhok.Greeting.send/1` re-reads the row (still `"sending"`, still active, still the owner). If it is no
longer active, or the owner changed, it sends nothing and puts the state back to `"new"` (the poller's
conditions decide again; a deleting row never qualifies). Otherwise it sends the text with
`send_message_status/5` and maps the outcome the way `Druzhok.Reminders.outcome/1` does:

- accepted: `"sending" → "sent"`, `greeted_at`, `greeting_reply_pending = true`, unless
  `greeting_owner_spoke_at` is set by then (the owner is already talking: no reply context).
- certainly not sent (`{:not_sent, _}`: pool checkout, no pool, connection never opened) or 429:
  `"sending" → "new"`, so the poller tries again under its conditions (owner silent, proof, window).
- any other 4xx (`chat not found`, `user not found`, `bot was blocked`, 401, deactivated user, …):
  `"sending" → "skipped"`. Logged once.
- anything that may have been delivered (5xx, a receive timeout, a raise or exit after the request went out):
  `"sending" → "sent"` with `greeted_at` null and no reply context. Logged once. Never resent.

### The owner's reply carries the context (webhook bots)

In `store/2`, for a private message from the owner while `greeting_reply_pending` is true:

- a command (the same test `Telegram.Addressed` uses): set the flag false and go on unchanged.
- otherwise the stored payload is rewritten before `Inbox.enqueue`: a message with `text` gets the note in
  front of `text`; a message with media (`voice`, `audio`, `photo`, `document`, `video`, `video_note`) gets it
  in front of `caption`, creating `caption` when absent; anything else (sticker, location…) is left unchanged.
  Entity offsets (`entities` / `caption_entities`) shift by the note's length in UTF-16 units (as
  `Telegram.Addressed` counts them). After `:ok` from `Inbox.enqueue`, the flag is set false (conditional
  update). A failed enqueue leaves the flag true and Telegram's retry is rewritten again. Two messages racing
  may both carry the note: harmless.
- The poller clears the flag 24 h after `greeted_at`.

The note (bot's language) does not depend on where hermes puts it: for voice the fork places the transcript
before the caption (`gateway/run_inbound_transcription.py` `_prepend_media_prefix`).

> [Сервис, не владелец: ты уже поприветствовал владельца сообщением «<the welcome>». Это сообщение владельца
> — ответ на приветствие: отнесись всерьёз, предложи конкретную помощь, запомни, что он рассказал.]

Hermes sees one ordinary owner turn with the note; it is in the session from then on, and /new drops it with
everything else.

### Polling-mode bots

A new bot stays on polling only when switching to webhook failed (`BotManager.use_webhook`). Druzhok sees none
of its updates, so it cannot tell whether the owner has written: no greeting state is taken for it, the poller
skips it (`telegram_mode` check), and its owner gets hermes's usual /start greeting. A later switch to webhook
does not start a greeting (the poller's 24 h window from creation will usually have passed; inside it the
first-update rule applies as for any webhook bot).

### Also changed

- `Cabinet.delivered/2`, its `handle_cast({:delivered, …})`, `owner_start/2` and `start_notice/1` are removed,
  with their docs; the relay no longer calls it (`relay/worker.ex` `handle_response`). Nothing else uses them.
  Existing owners no longer get the Cabinet notice on /start; the menu button and hermes's greeting (which
  names «Кабинет») remain.
- `Druzhok.Cabinet`'s moduledoc and the `stale_url?` comment, which list what retries the menu button, gain
  the greeting poller.
- `Cabinet.not_opened?/1` matches `(chat|user) not found` (pre-existing: Telegram answers `user not found`
  before Start, finding 3), so that refusal logs as "owner has not opened the bot yet".
- `gateway.start.greeting` is unchanged: it still answers every /start that reaches hermes (other users, a
  repeated /start, polling bots).

## Failure handling

- Telegram refuses for good (any 4xx but 429): `"skipped"`, one log line.
- Certainly not sent, or 429: back to `"new"`, retried by the poller while the owner is silent and inside the window.
- Maybe delivered (5xx, timeout, crash, stuck `"sending"`): `"sent"` without context, never resent. A rare
  missed welcome is accepted; a double one is not.
- The owner writes while the welcome is in flight: recorded; no later send, no reply context.
- The poller sends while the owner's /start is in flight: the /start finds `"sending"` or `"sent"`, is enqueued
  as an ordinary /start, and hermes adds its usual greeting. Accepted.

## Cost

One `sendMessage` per new bot; a `setChatMenuButton` retry a minute while a new bot waits for proof (24 h at
most). No model call beyond the owner's own reply.

## Tests

- Controller: owner's first /start (state "new") is not enqueued, sends once, Cabinet retry still runs; a second
  /start, a non-owner /start, a group /start are enqueued unchanged; a first non-/start message sets
  `greeting_owner_spoke_at` and `"skipped"`; a message while `"sending"` sets `greeting_owner_spoke_at` and
  blocks a later send and the reply context; a Telegram retry of the dropped /start is enqueued as ordinary;
  the first-update rule works on a bot older than 24 h, and its transient failure is retried by the poller;
  a /start on a row not yet active is not enqueued, keeps state "new", and the poller sends once the row is active.
- Reply context: text, voice without caption, photo with caption, sticker, a command; entity offsets with
  Cyrillic and emoji (UTF-16); flag cleared only after a successful enqueue; cleared by the poller after 24 h.
- `Druzhok.Greeting`: every transition under concurrency (two claimers, one wins); send outcomes: ok, not_sent,
  429, 400 chat not found, 400 user not found, 403 blocked, 401, 5xx, timeout, raise; name fallback; both languages.
- Poller: proof by `greeting_start_at` and by `cabinet_menu_set`; no proof → `Cabinet.sync` at most once a
  minute; the 45 s / 24 h window; owner spoke; polling bot skipped; deleting, no owner; stuck `"sending"` →
  `"sent"`; resume at boot.
- Migration: existing rows `"skipped"`, a row inserted without the field (the old release) is `"skipped"`,
  `BotManager.insert/3` writes "new", `first_tasks_sent_at` untouched.
- Cabinet: no notice on /start; `not_opened?` with both refusals.
- Manual on prod after deploy: a bot with START after 20 s (first-update path); a bot with START within a second
  of «Создать» (poller path if the /start is lost); a bot never started (nothing sent, info log); answer the
  welcome by text and by voice and check the reply fits. Delete the test bots.

## Rollout

Druzhok only, no fork change, no locale change. Migrate, deploy, restart druzhok. Existing bots are `"skipped"`.
Rollback: the previous release; the new columns stay unused and the old schema still finds every column it
declares. Then run `UPDATE instances SET greeting_state = 'skipped' WHERE greeting_state IN ('new', 'sending')`:
the previous release never records that an owner wrote, so a later redeploy's poller could otherwise greet a bot
mid-conversation. The migration is reversible (rolling it back drops the columns; adding them again makes every
row `"skipped"`).
