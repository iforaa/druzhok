# Spec: bot voice and music through ruoc-gateway (draft 6, 2026-11-30, after 5 revmux rounds)

Goal: voice answers stop using the operator's OpenAI key and go through ruoc-gateway on the bot's own
account; the owner picks the bot's voice in the panel; bots can make music. **Druzhok holds no prices**:
every amount comes from the gateway (`/v1/audio/quote`, `/v1/audio/models`).

Draft 2 after revmux round 1: PR A (hermes fork) dropped — hermes already transcodes MP3 written to a `.ogg`
path (`_repair_ogg_container`, tts_tool.py:403/447, tts_tool_delivery.py:310-330) and falls back to an audio file.

## Decisions

| Request | Decision |
|---|---|
| Voice answers via the gateway | Build. `POST /v1/audio/speech` stays the bot's route; druzhok translates it to the gateway's async job |
| Drop OpenAI | Build. Remove the OpenAI call, `TtsGate` (+ child in application.ex), `meter_tts`, `@tts_model`, `@tts_max_chars` |
| Default voice | Build. Settings `tts_default_model` + `tts_default_voice` (added to `Settings @keys`); fallback when unset/invalid = the catalog's first speech entry and its `default_voice` |
| Owner picks voice | Build, on the existing live-setting path (like `image_gen_model`) |
| Music for bots | Build. Two CleoHub MCP tools; druzhok asks the owner with «Оплатить»/«Отмена» buttons and starts only on the owner's tap; job persisted; track delivered to the owner |
| Which music models | Everything the gateway lists. Settings `music_default_model` (Mureka entry) used when the bot names none, listed first, marked best |
| Hermes fork | No change |
| Gateway | One change (PR G): plans pay for audio jobs like images/transcription. Owner decision after round 3 |
| Music in groups | Out: CleoHub tools are not in `group_toolsets`; unchanged |
| Video for bots, voice cloning | Out / deferred |

## Gateway contract used (ruoc-gateway origin/main 1dfd18c)

- `GET /v1/audio/models` → `{"models":[{id,name,description,operation:"speech"|"music",format,
  kopecks_per_1000_chars?,max_chars?,voices?:[{id,name,gender,tone,sample_url}],default_voice?,
  speed?:{min,max,default},style?,kopecks_per_second?,min_seconds?,max_seconds?,default_seconds?,
  kopecks_per_track?,max_lyrics_chars?,weaker?,sample_url?}]}`
- `POST /v1/audio/quote` `{model,text,voice?,speed?,style?,lyrics?,duration?}` → `{"kopecks":N}`
- `POST /v1/audio` same + `max_kopecks` → `{"id","status":"pending"}`; 409 `price_changed`; 429 when 3 jobs active
- `GET /v1/videos/{id}` → `{id,status,unsigned_urls,error}`; `GET /v1/videos/{id}/content/0` → bytes
- Speech output is mp3; music mp3/wav/flac/m4a. Job lifetime at the gateway: 90 min. Submit may take up to 60 s.

## PR G — ruoc-gateway (ships first)

Today `submitAudio` (internal/httpapi/audio.go) never calls `fund`: `startJob` → `CreateVideoJob` admits only
what `spendableSQL` (credit grants minus reserved jobs) covers, so an account on a windowed plan or the free pool
with an empty balance gets 402 for every voice answer, while chat, images, transcription and embeddings are paid
through `fund` → `PlanAdmission`. Change: audio jobs (speech and music; **not** video) are admitted through
`fund` like images:
- plan-covered (`Funded`) → the job is admitted without a balance reservation and its price is recorded as plan
  usage (`funded_by = 'plan'`, inside the admission's session/week window) when it completes, once, as today's
  completion charge is; a failed job records nothing.
- not covered / overflow → today's balance path unchanged (reservation, charge on completion).
- refusals (`Unservable`, pool spent, window full) answer as they do for images.
- the 3-active-jobs cap and `max_kopecks`/`price_changed` unchanged.
- Follow how images settle plan usage; a job's usage is written at completion, so the admission time
  (`funding.at`) must be stored with the job for the window accounting.
Tests: plan-covered speech job admitted with 0 balance and recorded as plan usage on completion; failed job records
nothing; balance path unchanged; video unchanged.

## PR — druzhok

### 1. Catalog
`Druzhok.Ruoc.audio_models/0` with `catalog_key()` (like `image_models/0`), cached 10 min, stale cache kept on error.

### 2. Speech proxy (`audio_speech`; logic beside `transcribe` in `LlmProxy.Ruoc`)
- Pair: bot's `tts_model`/`tts_voice` → Settings defaults → catalog's first speech entry + `default_voice`.
  A pair not in the catalog falls to the next step. No catalog at all (cold cache, outage): send the stored pair
  through, drop `speed`/`style`. The bot's own `model`/`voice` fields are ignored.
- `instructions` → `style` only when the model has `style`; `speed` only when it has `speed`, clamped to its range.
- Length: if text+style > `max_chars`, drop style; still over → split at sentence boundaries, run the pieces as
  sequential jobs, concatenate the mp3 bytes.
- Flow: quote → submit with `max_kopecks` = quote (409 → re-quote once inside the proxy, never passed to hermes)
  → poll `/v1/videos/{id}` every 1 s up to 90 s → download content/0 → bytes with the gateway's content type.
- **Retries must never pay twice**: hermes's openai SDK retries 408/409/429/5xx twice with the same
  `x-idempotency-key`. ETS map `{instance_id, idempotency key} →` the request's ordered pieces, each with its
  gateway job id once submitted and its bytes once downloaded (TTL 15 min): a repeat request resumes every piece
  and submits only pieces never submitted. Every error after a submit (timeout, job failed,
  download failed) answers with `x-should-retry: false` and a 4xx/5xx JSON error. Before submit, 402 and
  `usage_limit_reached` take the existing ruoc path (same statuses and Cabinet notice as transcription).
- Usage row like transcription: `cost_cents: 0`, `request_type: "tts"`, `provider: "ruoc"`, chars in `prompt_tokens`.
- `Inflight` as today.

### 3. Voice choice (live setting, no restart)
- Migration: `instances.tts_model`, `instances.tts_voice` (nullable; nil = default).
- `Druzhok.BotSettings @live` + `Druzhok.Panel.Settings @fields`: both fields, validated together against the
  catalog (voice must belong to the model; nil/nil = default). Saved through the existing `POST /app/api/settings`,
  so `ops/druzhok set <bot> tts_model=… tts_voice=…` works too.
- `GET /app/api/voice-models` beside `image-models`: speech entries as the gateway gives them, plus the default pair.
- Panel UI (`apps/druzhok_web/assets/app` → `ops/build-app.sh` → committed `priv/static/app`): Настройки → «Голос»
  row with the current voice; screen lists speech models (name, description, «N ₽ за 1000 знаков» computed from the
  catalog's `kopecks_per_1000_chars` for display only) and voices (name, gender, tone, ▶ `sample_url`); tap = save.
- CSP: add `media-src https://dl.oldey.dev` to `PanelPageController.policy/0` (+ test).

### 4. Music (two CleoHub tools, Russian descriptions)
- `cleohub_music_models` → music entries: id, name, description, weaker, seconds range or «целый трек»,
  lyrics yes/no, price text from the catalog; `music_default_model` first, marked best.
- `cleohub_make_music {description, lyrics?, model?, duration?}`: fills defaults (model → `music_default_model`;
  timed model without `duration` → `default_seconds`; whole-track → no duration; wav/flac capped at 240 s), quotes,
  inserts a `music_jobs` row in state `awaiting_owner` with the normalized request and the quoted kopecks (refused
  while the bot has an unfinished row: this row is the per-bot lock), and sends the owner, with the bot's token, a
  private message «Песня: <short description>, <model>, N ₽» with one inline `web_app` button «Оплатить» opening the
  bot panel at `/app/?bot=<bot_id>&music=<token>` (`telegram.ts` reads `music` beside `bot`) (`token` = 32 random bytes, url-safe, stored on the row). Returns
  «отправила владельцу на подтверждение» at once. The tool description tells the bot the owner decides in the panel.
- **Confirmation goes through the panel's existing Telegram init-data check**, never through a webhook callback (the
  bot holds the webhook secret and could forge a callback). Panel screen «Песня»: description, model, price from the
  row, «Оплатить» / «Отмена». `GET /app/api/music/:token` (description, model, quoted price, state, error text),
  `POST /app/api/music/:token/pay` and `/cancel`, all under the panel.s auth pipeline (`Plugs.PanelAuth`: Ed25519 signature + owner; init data under 10 min, as group approval): the
  verified init-data user must be the bot's `owner_telegram_id`, the row's `instance_id` must be the panel's bot,
  state `awaiting_owner`, not older than 30 min (else «уже неактуально»). The state change is one conditional
  update, so a token pays once. «Отмена» → row cancelled. «Оплатить» → row `submitting` and `submitted_at` set in
  that same conditional update; background submit with `max_kopecks` = the quoted kopecks (receive timeout 75 s >
  gateway's 60 s); the returned `gateway_job_id` is stored only if the row is still `submitting` (else logged with
  the row id for support). The panel polls the GET route after «Оплатить» to show progress. 409 `price_changed` →
  row failed with «цена изменилась, попросите бота ещё раз»; no re-quote endpoint (a new tool call makes a new row).
  The pay message stays as sent (no edits needed).
- A submit that fails before reaching the gateway (connect error, 4xx) → row failed, owner told «не началось,
  денег не списано». A transport error after the request was sent, or a `submitting` row with no
  `gateway_job_id` whose `submitted_at` is more than 2 min old (seen at boot or by the poller) → row failed as «неизвестно, возможно списано»,
  owner told with the row id for support. Never resubmitted. `awaiting_owner` rows older than 30 min → expired,
  lock released.
- per-bot cap: 10 submitted jobs per UTC day (a count on the db rows).
- Table `music_jobs` (instance_id, status awaiting_owner|cancelled|expired|submitting|pending|done|failed, gateway_job_id, request (json), quoted_kopecks, token, submitted_at,
  model, format, caption, error, inserted_at, finished_at). `Druzhok.Music.Poller` (supervised GenServer) polls every unfinished row every
  15 s until the gateway reports a final status (cap 100 min), resumes them at boot.
- Delivery with the bot's token to the owner: mp3/m4a → `sendAudio`; wav/flac → `sendDocument` with the right
  extension; over 50 MB → plain message. Failure → plain message to the owner. Row marked done/failed.

### 5. Docs
CLAUDE.md: proxy table row for `/v1/audio/speech`, the new Settings keys, music tools and `music_jobs`, voice
setting fields.

### Tests
Speech: pair fallback chain, field mapping, split/concat, quote→submit→poll, idempotent retry resumes the
same job, `x-should-retry: false` after submit, 409 handled inside. Voice setting validation and API. Music:
pay/cancel only by the owner's verified init data, only the panel's bot, token pays once, expiry, cancel, 409 re-ask, submitting-without-id recovery, lock, daily cap, poller resume after restart, delivery by format, 50 MB.
CSP header.

## Deploy order
0. PR G merged and deployed on ruoc-gateway (by the gateway's own deploy recipe); check a plan-only test account gets a speech job.
1. Merge, compile, `ops/druzhok-migrate`; set `tts_default_model`/`tts_default_voice`/`music_default_model`
   with `ops/druzhok settings set` **before** `systemctl restart druzhok` (fallback covers it anyway).
2. Restart druzhok. Restart awake bots when idle (`sudo ops/druzhok restart <bot>`) so they list the new
   cleohub tools; sleeping bots get them on wake.
3. Test on igorhermes: voice reply arrives as a voice note (log: "TTS wrote mp3 bytes into a .ogg path"),
   change voice in the panel, Mureka song (real charge; owner OK at test time).
4. Remove `openai_api_key` from Settings after a week.

## Not doing
- Any price or rate stored in druzhok (display text is computed from the live catalog).
- Hermes changes; gateway changes beyond PR G (video funding stays as is).
- Music or voice choice in groups, video for bots, voice cloning, delivery of music to chats other than the owner's,
  confirmation by the bot instead of the owner; Telegram callback_query handling.
- Transcoding on the host.
