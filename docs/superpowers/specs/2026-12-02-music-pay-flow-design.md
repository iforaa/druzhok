# Song pay flow: pay at the bottom, close after pay, bot reacts (draft 3, 2026-12-02)

**Telegram ids on the wire are strings, everywhere.** druzhok sends `to_string(owner_telegram_id)` and parses what it
receives with `Integer.parse` before comparing. The plugin passes `chat_id` and `user_id` to hermes as `str`. Hermes
compares against the string set from `TELEGRAM_ALLOWED_USERS`, so an int `user_id` gets the turn denied.

Repos:
- druzhok `~/Documents/cleo/druzhok`, base `origin/main` 469059d.
- hermes fork `iforaa/druzhok-hermes`, base `origin/main` **7629d917ed** (0.23.x). The local clone at
  `druzhok/hermes-agent` is far behind its own main; workers branch from `origin/main`.
Already shipped: daily cap 10 → 50 (druzhok #70).

Rule (CLAUDE.md): nothing a bot can read names druzhok. That covers plugin ids, config keys, code and comments in the fork,
and endpoint paths. `ops/smoke.sh:333-336` checks it. Commit message prefixes are fine.

## Decisions (owner)

| # | Request | Decision |
|---|---|---|
| 1 | After «Оплатить», show an animation and close | Panel only: «Заказ отправлен» check animation, haptic, close after 1.5 s |
| 2 | «Оплатить» below the bot's last message | druzhok holds the pay message until the bot's turn completes (fork hook), sweep fallback at 20 s |
| 3 | Money received, and the bot reacts | druzhok keeps a per-song note; plugin `host-events` polls, injects, acks; the bot answers in its own voice |

## 1. Panel (druzhok `apps/druzhok_web/assets/app/src/music.tsx`, `src/telegram.ts`)
- On a successful `payMusic` (it returns `submitting`), show the success state: an animated check, «Заказ отправлен · песня придёт в чат». Call `HapticFeedback.notificationOccurred("success")` when it exists, then `closePanel()` after 1500 ms.
- `pay` returns only 404/409/429. Those stay on screen and nothing closes.
- A later refusal from the gateway (402 / plan limit → `back_to_owner`) reaches the owner only as today's chat message, and the bot hears it (§3). Opening the panel again shows the row's current state (`awaiting_owner` with «Не оплачено: …»).
- Opening the panel on a song already past `awaiting_owner` shows status as today, with no auto-close.
- Add `HapticFeedback` to the `WebApp` type. Rebuild `priv/static/app`.

## 2. Pay message after the bot's turn

**Fork (`hermes_cli/plugins.py`, `gateway/platforms/base.py`):**
- New plugin hook `on_turn_complete` in `VALID_HOOKS` (plugins.py:111).
- Fire it from `BasePlatformAdapter._run_processing_hook` (base.py:3431) whenever `hook_name == "on_processing_complete"`. Kwargs: `platform`, `chat_id`, `chat_type`, `user_id`, `outcome` (success/failure/cancelled).
- `on_processing_complete` already fires on every path:
  - success, after `_send_final_text` and `_deliver_attachments`, including streamed (`already_sent`) replies (base.py:~4546);
  - failure and cancel (base.py:4566/4570);
  - queued follow-ups (run_turn.py:1823-1830). Here the hook fires before the outer path sends the terminal follow-up's unstreamed text or attachments. Accepted: with streaming on, this only matters for a song asked in a queued follow-up with attachments, and the effect is cosmetic;
  - producers (session_producer_lifecycle.py:62).
- Observer only: exceptions swallowed, never awaited longer than 2 s, never blocks delivery.
- Fork tests: a streamed (`already_sent`) reply, a reply with attachments (hook after attachments), an empty reply, a raised run, a queued follow-up.

**Plugin `plugins/host-events/` in the fork** (`plugin.yaml` + `__init__.py`; no "druzhok" anywhere in it):
- Base URL = `OPENAI_BASE_URL` with `/v1` stripped, the same rule as the cleohub MCP URL (`runtime/hermes.ex:787`). Never 127.0.0.1: isolated and gVisor bots reach the host at `10.77.0.1`.
- Auth: `Authorization: Bearer $OPENAI_API_KEY` (the tenant key, as for `/mcp/cleohub`).
- `on_turn_complete` with `platform == telegram` and `chat_type == dm`: `POST <base>/hooks/turn-complete {"chat_id": …}`. Fire-and-forget, 3 s timeout.

**druzhok:**
- Migration on `music_jobs`: `pay_sent_at` (backfill = `inserted_at` for existing rows), plus the note columns in §3.
- `Music.request_tool`: insert the row and do NOT send. The tool result says: «Кнопка «Оплатить» придёт владельцу сразу после твоего ответа. Не повторяй текст песни: он есть в панели. Ответь коротко.»
- `send_pay_message(job)` claims first: `update … set pay_sent_at = now where id = ? and pay_sent_at is null and status = 'awaiting_owner'`. Only when n == 1 does it call `ask_owner`.
  - On `ask_owner` failure: cancel the row as today and write note `not_sent`.
  - A druzhok crash between the claim and the send leaves the row unsent. It expires at 30 min. This is accepted, the same window as any send today.
- `POST /hooks/turn-complete` (tenant key → instance): when `chat_id == owner_telegram_id`, run `send_pay_message` for the instance's `awaiting_owner` rows with `pay_sent_at` nil. Any other chat does nothing. Returns 204.
- Fallback: a separate tick in `Music.Poller`, every 5 s and independent of `sweep/0`. A slow song delivery must not hold it. It runs `send_pay_message` for rows with `pay_sent_at` nil and `inserted_at ≤ now − 20 s`. No in-memory per-row timer. A turn that runs longer than 20 s after the tool call gets the button above the end of its reply (owner's choice of 20 s).
- Update the `cleohub_make_music` description (cleohub.ex:93, «После вызова скажи, что отправила…»), the `request_tool` doc, the moduledoc and CLAUDE.md's Music paragraph to the deferred flow.

## 3. The bot reacts

**Note on the song row, not a new table.** Columns on `music_jobs`:
- `note_kind`: `paid` | `refused` | `delivered` | `failed` | `not_sent`
- `note_detail`: the reason and billing kind
- `note_seq` (int, default 0)
- `note_acked_seq` (int, default 0)
- `note_offered_at`
- `note_at`

A new note overwrites an unacked older one (only the latest status matters) and bumps `note_seq`. Text is built at poll time.

**Where notes are written (druzhok `music.ex`):**
- `paid`: in `submit/1` when the row moves to `pending` (the `n == 1` branch, and `revive` only if no `paid` was written before). Not in `pay/2`: money moves only when the gateway accepts.
- `refused`: in `back_to_owner` (402 / plan limit; «не оплачена: <why>, денег не списано»).
- `delivered`: in `upload` success.
- `failed`: in `mark/3` whenever it ends the row as `failed` with n == 1. This covers `fail/5`, `too_big`, the permanent Telegram refusal and `follow/1` without a key. `mark/3` takes a `charge:` opt (`:none | :unknown | :charged`).
  - Text forms: «денег не списано» / «возможно, деньги списаны» / «оплата прошла, но песня не дошла».
  - When `revive` later turns an `:unknown` failure into `done`, the `delivered` note overwrites it.
- `not_sent`: the pay message never reached the owner (§2).

**Endpoints** (tenant key; neither enters `Druzhok.Inflight`, neither writes a usage row, neither wakes a sleeping bot):
- `GET /hooks/events?wait=25`: rows of this instance with `note_seq > note_acked_seq`, `note_at > now − 2 h`, and `note_offered_at` nil or older than 60 s.
  - Returns `[{id: "<job_id>:<seq>", chat_id: <owner_telegram_id>, text}]`, sets `note_offered_at`.
  - Holds up to 25 s, woken by a PubSub message when a note is written.
  - While the bot's relay is paused, it returns `{"events": [], "retry_after": 30}` at once. The plugin waits `retry_after` seconds before polling again.
  - Response shape: `{"events": [...], "retry_after": <s, optional>}`.
- `POST /hooks/events/ack {ids}`, for each id: `update music_jobs set note_acked_seq = seq where id = job_id and instance_id = <authenticated instance> and seq >= note_acked_seq and seq <= note_seq`. Ids that match no row are ignored. Returns 204.

**Plugin `host-events`, the poller:**
- Starts one background task per gateway once the injector is up. `has_gateway_message_injector` is a **property** on PluginManager (plugins.py:353-356), so read it without a call, through the accessor the plugin context offers. If only the private `ctx._manager` reaches it, add a small public `ctx.gateway_injector_ready` in the fork patch. Checked every 2 s. Stops on unload or drain.
- Long-polls `/hooks/events`. For each event, calls `ctx.inject_message(text, origin={platform: "telegram", chat_id: str, chat_type: "dm", user_id: str})` (`plugins_context.py:395`).
- **Ack after the injected turn completes, not on True.** True only means the turn was scheduled (`run_plugin_injection.py:81-110`). Dispatch can still refuse it: drain, a busy queue at capacity, failed authorization.
  - The plugin keeps injected ids per chat. On the next `on_turn_complete` for that chat with outcome success, it acks them.
  - A refused or lost injection is never acked, so druzhok re-offers it after the 60 s lease, until the 2 h cutoff.
  - A re-offered id that was injected under 3 min ago is skipped (it may still be running). After that, or after a restart, it is injected again. A rare duplicate reaction is accepted; a lost one is not.
- Backoff: on a connection error, 5 s → 60 s. After an empty answer, `retry_after` when given.

**Text:** «[Событие от сервиса, не от владельца] Песня «X» (27 ₽) принята в работу, деньги спишутся, когда она будет готова. Придёт отдельным сообщением через 1–3 минуты. Коротко отреагируй, ничего не вызывай.» Analogous texts for the other kinds.

**Config** (`runtime/hermes.ex`, synced for existing and new bots like `sync_plugins_enabled`):
- `plugins.enabled` gets `host-events`.
- `plugins.entries.host-events.allow_gateway_injection: true`.

## Deploy order
1. druzhok: migration, endpoints, deferred pay message with the sweep fallback, notes, config sync, panel.
   - Until a bot runs the new hermes, its pay message comes from the sweep at 20–35 s, and its notes expire unread.
   - Check first that 0.23 hermes tolerates `host-events` in `plugins.enabled` while the plugin is missing (warn, not crash). If it doesn't, the config sync waits for step 2.
2. hermes fork: hook + plugin. Roll with `update-hermes`, one bot at a time. Each restart picks up both the new code and the synced config.
3. Smoke on a gVisor bot and a non-isolated bot.
4. Live test on igorhermes: the button comes after the reply; the panel closes after pay; the bot reacts to `paid` and `delivered`.

## Not doing
- Synthetic Telegram updates through `Inbox`.
- Events for anything but songs.
- nftables changes or a port into the bot.
- A Telegram bottom button inside the panel.
- Fixing the existing upload-timeout resend.

## Tests the workers must add
- druzhok:
  - the claim-then-send race (turn-complete plus the fallback);
  - turn-complete with a string chat_id equal to the owner;
  - ack scoped to the instance, with a seq above `note_seq` ignored;
  - a note on each of: submit → pending, `back_to_owner`, upload, each `mark` failure path, an `ask_owner` failure;
  - a paused relay returns `retry_after`.
- fork: the hook fires for a streamed reply, after attachments, on an empty reply and on a raised run.
- plugin: an int-free origin; ack only after a completed turn; a re-offer under 3 min is skipped.
