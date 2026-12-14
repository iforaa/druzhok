import { useEffect, useRef, useState } from "react"
import { explain, panelApi, type ApplyState, type Bot, type GroupAction, type GroupChat, type ImageModel, type SettingChanges, type Voice, type VoiceModel } from "./api"
import { backButton, closePanel, confirmDialog } from "./telegram"
import { plural, when } from "./format"
import { Choice, ErrorNote, Icon, Row, Segmented, Skeleton, Toggle, useLoad } from "./ui"
import type { Go } from "./nav"

// Настройки: the bot's settings, who may talk to it, and deleting the bot.
// Language, time zone, groups, pictures and the site are the owner's to change
// (panel controls spec); a choice saves at once, and the bot picks it up when
// it is not answering. Lists and the group name have a screen of their own. A
// delete asks once in a Telegram dialog and then deletes.

type Screen = "main" | "trigger" | "timezone" | "images" | "voice" | "deleted"

const languages: [string, string][] = [
  ["ru", "русский"],
  ["en", "английский"],
]

const zones: [string, string][] = [
  ["Asia/Almaty", "Алматы"],
  ["Europe/Moscow", "Москва"],
  ["Asia/Tashkent", "Ташкент"],
  ["Europe/Istanbul", "Стамбул"],
  ["Asia/Tbilisi", "Тбилиси"],
  ["UTC", "UTC (Гринвич)"],
]

function zoneName(tz: string): string {
  return zones.find(([id]) => id === tz)?.[1] ?? tz
}

const applyText: Record<ApplyState, string> = {
  applied: "Сохранено",
  waiting: "Применится, когда бот закончит отвечать",
  on_wake: "Применится, когда бот проснётся",
  on_start: "Применится при следующем запуске",
  failed: "Не получилось применить. Напишите в поддержку",
}

/** Saves a change and keeps the bot fresh while it waits to be applied. */
function useSettings(bot: Bot, onBot: (b: Bot) => void) {
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const [saved, setSaved] = useState(false)
  // Bumped by every save: a poll started before it must not overwrite what the save returned.
  const generation = useRef(0)

  const save = async (changes: SettingChanges) => {
    generation.current += 1
    setBusy(true)
    setError(null)
    try {
      const r = await panelApi.saveSettings(changes)
      // Polls sent while the save was in flight may have read the old row.
      generation.current += 1
      onBot(r.bot)
      setSaved(true)
    } catch (err) {
      setError(explain(err))
    } finally {
      setBusy(false)
    }
  }

  // While a change waits, keep asking: every 3 s for up to 2 min before a quiet
  // restart, every 15 s for up to 30 min until a wake or start, and again
  // whenever the panel comes back into view. Then keep the last text.
  const state = bot.apply.state
  const pending = state === "waiting" || state === "on_wake" || state === "on_start"
  useEffect(() => {
    if (!pending) return
    let live = true
    const started = Date.now()
    const [every, upTo] = state === "waiting" ? [3000, 120_000] : [15_000, 1_800_000]
    const refresh = () => {
      const gen = generation.current
      panelApi.bot().then(
        (b) => live && gen === generation.current && onBot(b),
        () => {},
      )
    }
    const timer = window.setInterval(() => {
      if (Date.now() - started > upTo) {
        window.clearInterval(timer)
        return
      }
      refresh()
    }, every)
    const onShow = () => document.visibilityState === "visible" && refresh()
    document.addEventListener("visibilitychange", onShow)
    return () => {
      live = false
      window.clearInterval(timer)
      document.removeEventListener("visibilitychange", onShow)
    }
  }, [pending, state, onBot])

  return { save, busy, error, saved, clearError: () => setError(null) }
}

type Settings = ReturnType<typeof useSettings>

export default function Settings({ bot, onBot, go }: { bot: Bot; onBot: (b: Bot) => void; go: Go }) {
  const [screen, setScreen] = useState<Screen>("main")
  const settings = useSettings(bot, onBot)
  const published = useLoad(panelApi.published, [bot.settings.website_hosting_enabled])
  const [deleting, setDeleting] = useState(false)
  const [deleteError, setDeleteError] = useState<string | null>(null)
  const open = (s: Screen) => {
    settings.clearError()
    setScreen(s)
  }
  useEffect(() => {
    window.scrollTo(0, 0)
    return backButton(screen === "main" || screen === "deleted" ? null : () => open("main"))
  }, [screen])

  switch (screen) {
    case "trigger":
      return <TriggerScreen bot={bot} settings={settings} go={go} />
    case "timezone":
      return <TimezoneScreen bot={bot} settings={settings} go={go} />
    case "images":
      return <ImagesScreen bot={bot} settings={settings} go={go} />
    case "voice":
      return <VoiceScreen bot={bot} settings={settings} />
    case "deleted":
      return <Deleted />
  }

  const s = bot.settings
  const a = bot.access
  // Only the gateway knows the address, and only after the first publish.
  const siteAddress = published.data?.published?.[0]?.url?.replace(/^https:\/\//, "").replace(/\/.*$/, "")
  const name = s.trigger_name

  const toggleSite = async (on: boolean) => {
    const ok = await confirmDialog(
      on
        ? "Сайты, которые опубликует бот, будут открыты всем, у кого есть ссылка. Бот пришлёт её сам."
        : "Все опубликованные сайты бота перестанут открываться. Файлы останутся у бота, а если включить снова, сайты нужно будет опубликовать заново.",
    )
    if (!ok) return
    settings.save({ website_hosting_enabled: on })
  }

  const remove = async () => {
    const ok = await confirmDialog(
      `Удалить бота ${bot.title || bot.name} навсегда? Память, файлы, напоминания и сайт будут удалены. Оплаченный тариф не возвращается. Это нельзя отменить.`,
    )
    if (!ok) return
    setDeleting(true)
    setDeleteError(null)
    try {
      await panelApi.deleteBot()
      setScreen("deleted")
    } catch (err) {
      setDeleteError(explain(err))
    } finally {
      setDeleting(false)
    }
  }

  return (
    <>
      <h1 className="screen-title">Настройки</h1>

      <div className="group">
        <Segmented
          icon="chat"
          tone="blue"
          title="Язык ответов"
          options={languages}
          value={s.language}
          busy={settings.busy}
          onPick={(language) => settings.save({ language })}
        />
        {/* With group reading on the bot answers in groups only when called, whatever this says. */}
        {s.group_reading ? null : (
          <Segmented
            icon="group"
            tone="purple"
            title="В группах"
            sub={
              s.mention_only
                ? name
                  ? `по имени «${name}» или упоминанию`
                  : "по имени или упоминанию"
                : "на каждое сообщение в группе"
            }
            options={[
              ["mention", "когда зовут"],
              ["all", "на всё"],
            ]}
            value={s.mention_only ? "mention" : "all"}
            busy={settings.busy}
            onPick={(v) => settings.save({ mention_only: v === "mention" })}
          />
        )}
        <Row icon="group" tone="purple" title="Имя в группах" sub={name || "не задано"} onClick={() => open("trigger")} />
        <Row icon="clock" tone="teal" title="Часовой пояс" sub={zoneName(s.timezone)} onClick={() => open("timezone")} />
        <Row icon="image" tone="orange" title="Картинки" sub={s.image_gen_enabled ? "рисует" : "выключены"} onClick={() => open("images")} />
        <Row
          icon="mic"
          tone="pink"
          title="Голос"
          sub={s.tts_voice_name ?? (s.tts_voice ? s.tts_voice : "по умолчанию")}
          onClick={() => open("voice")}
        />
        <Toggle
          icon="globe"
          tone="green"
          title="Сайт"
          sub={s.website_hosting_enabled ? (siteAddress ?? "может публиковать") : "выключен"}
          on={s.website_hosting_enabled}
          busy={settings.busy}
          onChange={toggleSite}
        />
      </div>
      <ApplyNote bot={bot} settings={settings} go={go} />

      <AppCode />
      <GroupReading bot={bot} onBot={onBot} />
      {/* With group reading on the bot has every ability in a group, pictures included. */}
      {s.group_reading ? null : <GroupImages bot={bot} settings={settings} />}
      <Groups onBot={onBot} pictures={s.image_gen_enabled && s.group_images_enabled} reading={s.group_reading} />

      <section className="card">
        <dl className="pairs">
          <div>
            <dt>Модель</dt>
            <dd>{s.model_name ?? s.model}</dd>
          </div>
          <div>
            <dt>Сон</dt>
            <dd>{s.sleep_enabled ? `засыпает через ${s.sleep_idle_minutes} мин тишины` : "не засыпает"}</dd>
          </div>
          <div>
            <dt>Память</dt>
            <dd>{s.memory_provider === "mnemosyne" ? "долгая, ищет по смыслу" : "обычная"}</dd>
          </div>
          <div>
            <dt>Пишут лично</dt>
            <dd>
              {a.allow_all_users
                ? "любой человек"
                : `${a.allowed_users} ${plural(a.allowed_users, "человек", "человека", "человек")}`}
            </dd>
          </div>
          {s.group_reading ? null : (
            <div>
              <dt>Группы без упоминания</dt>
              <dd>{a.free_response_chats || "нет"}</dd>
            </div>
          )}
        </dl>
      </section>

      <div className="group">
        <button className="row row--danger" disabled={deleting} onClick={remove}>
          <span className="bubble bubble--grey">
            <Icon name="trash" size={20} />
          </span>
          <span className="row__text">
            <span className="row__title">Удалить бота</span>
          </span>
        </button>
      </div>
      {deleteError ? <p className="note-error">{deleteError}</p> : null}

      <p className="hint hint--center">Последний запуск бота: {when(bot.started_at)}</p>
    </>
  )
}

/**
 * Whether the bot gets every message in its groups (Telegram's privacy mode
 * off). Needed for the group name to work without an @mention; when it
 * answers is still «В группах», and with group reading on it answers only when
 * called, so the texts are the mention-only ones then. Telegram holds it, so this
 * shows what getMe said and nothing when Telegram did not answer.
 */
function GroupReading({ bot, onBot }: { bot: Bot; onBot: (b: Bot) => void }) {
  const [busy, setBusy] = useState(false)
  const [failed, setFailed] = useState<string | null>(null)
  const on = bot.settings.read_all_group_messages
  if (on === null) return null
  const { trigger_name: name } = bot.settings
  const mentionOnly = bot.settings.mention_only || bot.settings.group_reading

  // What it means depends on «В группах»: a bot that answers everything
  // answers every message it now sees.
  const onText = mentionOnly
    ? "Бот будет видеть все сообщения в группах, а отвечать по-прежнему только когда зовут. Участники увидят, что у бота есть доступ к сообщениям."
    : "Бот будет видеть все сообщения в группах и отвечать на каждое, потому что в «В группах» выбрано «на всё». Участники увидят, что у бота есть доступ к сообщениям."
  const offText = mentionOnly && name
    ? `Бот будет видеть в группах только сообщения с @упоминанием и ответы ему. На имя «${name.length > 30 ? `${name.slice(0, 30)}…` : name}» без @ он перестанет откликаться.`
    : "Бот будет видеть в группах только сообщения с @упоминанием и ответы ему."
  const sub = !on
    ? "только @упоминания и ответы ему"
    : !mentionOnly
      ? "видит и отвечает на всё"
      : name
        ? `откликается на «${name}» без @`
        : "видит всё, отвечает на @упоминания"

  const change = async (next: boolean) => {
    const ok = await confirmDialog(next ? onText : offText)
    if (!ok) return
    setBusy(true)
    setFailed(null)
    try {
      const r = await panelApi.setGroupPrivacy(next)
      onBot(r.bot)
    } catch (err) {
      setFailed(explain(err))
      // Telegram may hold the new value even after a failure: show what it says now.
      panelApi.bot().then(onBot, () => {})
    } finally {
      setBusy(false)
    }
  }

  return (
    <>
      <div className="group">
        <Toggle
          icon="group"
          tone="purple"
          title="Видеть все сообщения в группах"
          sub={sub}
          on={on}
          busy={busy}
          onChange={change}
        />
      </div>
      {failed ? <p className="note-error">{failed}</p> : null}
      <p className="hint">Права администратора не нужны. Изменение действует сразу, и в группах, где бот уже есть.</p>
    </>
  )
}

/**
 * «Картинки в группах»: in approved groups the bot draws pictures, sees
 * and redraws the photos people post. Only with «Картинки» on; saved like any setting
 * and applied at the bot's next quiet restart.
 */
function GroupImages({ bot, settings }: { bot: Bot; settings: Settings }) {
  const { image_gen_enabled: images, group_images_enabled: groupImages } = bot.settings
  const on = images && groupImages
  return (
    <>
      <div className="group">
        <Toggle
          icon="image"
          tone="orange"
          title="Картинки в группах"
          sub={!images ? "Сначала включите Картинки" : on ? "рисует и смотрит фото" : "выключены"}
          on={on}
          busy={settings.busy || !images}
          onChange={(v) => settings.save({ group_images_enabled: v })}
        />
      </div>
      {images ? <p className="hint">Бот рисует, смотрит и переделывает фото в группах. Картинки оплачиваются с вашего баланса.</p> : null}
    </>
  )
}

const groupStatus: Record<GroupChat["status"], string> = {
  pending: "ждёт решения, бот там молчит",
  approved: "разрешена, бот отвечает",
  blocked: "запрещена, бот молчит",
}

/** The groups the bot was added to; it answers only in those the owner allowed. */
function Groups({ onBot, pictures, reading }: { onBot: (b: Bot) => void; pictures: boolean; reading: boolean }) {
  const { data, error, reload } = useLoad(panelApi.groups)
  const [groups, setGroups] = useState<GroupChat[] | null>(null)
  const [busy, setBusy] = useState(false)
  const [failed, setFailed] = useState<string | null>(null)
  const list = groups ?? data?.groups

  if (error) return <ErrorNote error={error} retry={reload} />
  if (!list || list.length === 0) return null

  const decide = async (g: GroupChat, action: GroupAction) => {
    // Telegram refuses a dialog over 256 characters, and the panel would just do nothing.
    const title = g.title || "без названия"
    const name = title.length > 40 ? `${title.slice(0, 40)}…` : title
    const ok = await confirmDialog(
      {
        approve: reading
          ? `Разрешить боту отвечать в группе «${name}»? Бот будет видеть всю переписку и отвечать, когда к нему обращаются. Участникам будут доступны его память, файлы и инструменты, а расходы пойдут с вашего баланса.`
          : `Разрешить боту отвечать в группе «${name}»? Бот сразу перезапустится, если сейчас не спит. Писать ему сможет любой участник.`,
        block: `Запретить боту отвечать в группе «${name}»? Сообщения оттуда перестанут доходить до него сразу.`,
        remove: `Убрать группу «${name}» из списка? Бот перестанет там отвечать. Если он всё ещё в этой группе, она появится здесь снова и будет ждать решения.`,
      }[action],
    )
    if (!ok) return
    setBusy(true)
    setFailed(null)
    try {
      const r = await panelApi.decideGroup(g.chat_id, action)
      setGroups(r.groups)
      onBot(r.bot)
    } catch (err) {
      setFailed(explain(err))
    } finally {
      setBusy(false)
    }
  }

  return (
    <>
      <span className="label">Группы</span>
      <section className="card">
        {list.map((g) => (
          <div className="group-chat" key={g.chat_id}>
            <p className="group-chat__title">{g.title || "Без названия"}</p>
            <p className="hint">{groupStatus[g.status]}</p>
            <div className="field-row">
              {g.status !== "approved" ? (
                <button className="secondary secondary--small" disabled={busy} onClick={() => decide(g, "approve")}>
                  Разрешить
                </button>
              ) : null}
              {g.status !== "blocked" ? (
                <button className="secondary secondary--small" disabled={busy} onClick={() => decide(g, "block")}>
                  Запретить
                </button>
              ) : null}
              <button className="secondary secondary--small" disabled={busy} onClick={() => decide(g, "remove")}>
                Убрать
              </button>
            </div>
          </div>
        ))}
      </section>
      {failed ? <p className="note-error">{failed}</p> : null}
      {reading ? (
        <p className="hint">
          В группе бот видит всю переписку и отвечает, когда к нему обращаются. Участникам доступны его память,
          файлы и инструменты.
        </p>
      ) : (
        <p className="hint">
          {pictures
            ? "В группе бот ищет в интернете, рисует картинки и смотрит фото."
            : "В группе бот только ищет в интернете."}{" "}
          Вашей памяти и файлов у него там нет, а его описание участники могут увидеть.
        </p>
      )}
    </>
  )
}

/** What happens to a saved change, and a save's error. */
function ApplyNote({ bot, settings, go }: { bot: Bot; settings: Settings; go: Go }) {
  if (settings.error) return <p className="note-error">{settings.error}</p>
  const state = bot.apply.state
  if (state === "applied" && !settings.saved) return null
  return (
    <p className="hint">
      {applyText[state]}
      {state === "failed" ? (
        <>
          {" "}
          <button className="link" onClick={() => go("support")}>
            Поддержка
          </button>
        </>
      ) : null}
    </p>
  )
}

function TimezoneScreen({ bot, settings, go }: { bot: Bot; settings: Settings; go: Go }) {
  const current = bot.settings.timezone
  const listed = zones.some(([id]) => id === current)
  const [other, setOther] = useState(listed ? "" : current)
  const pick = (tz: string) => tz !== current && settings.save({ timezone: tz })
  return (
    <>
      <h1 className="screen-title">Часовой пояс</h1>
      <p className="hint">По нему бот понимает «завтра в 9» и присылает напоминания вовремя.</p>
      <div className="group">
        {zones.map(([id, label]) => (
          <Choice key={id} title={label} sub={id === "UTC" ? undefined : id} on={current === id} busy={settings.busy} onPick={() => pick(id)} />
        ))}
      </div>
      <label className="field">
        Другой (например, Asia/Bishkek)
        <div className="field-row">
          <input
            value={other}
            onChange={(e) => setOther(e.target.value)}
            placeholder="Континент/Город"
            autoCapitalize="off"
            autoCorrect="off"
            spellCheck={false}
          />
          <button className="secondary secondary--small" disabled={settings.busy || !other.trim()} onClick={() => pick(other.trim())}>
            Сохранить
          </button>
        </div>
      </label>
      <ApplyNote bot={bot} settings={settings} go={go} />
    </>
  )
}

function TriggerScreen({ bot, settings, go }: { bot: Bot; settings: Settings; go: Go }) {
  const [name, setName] = useState(bot.settings.trigger_name ?? "")
  const changed = name.trim() !== (bot.settings.trigger_name ?? "")
  return (
    <>
      <h1 className="screen-title">Имя в группах</h1>
      <label className="field">
        Имя
        <div className="field-row">
          <input
            value={name}
            onChange={(e) => setName(e.target.value)}
            placeholder="Бот ответит, если в сообщении есть это имя"
            maxLength={32}
            autoComplete="off"
          />
          <button className="secondary secondary--small" disabled={settings.busy || !changed} onClick={() => settings.save({ trigger_name: name })}>
            Сохранить
          </button>
        </div>
      </label>
      <ApplyNote bot={bot} settings={settings} go={go} />
    </>
  )
}

function ImagesScreen({ bot, settings, go }: { bot: Bot; settings: Settings; go: Go }) {
  const on = bot.settings.image_gen_enabled
  const current = bot.settings.image_gen_model
  const { data, error, reload } = useLoad(panelApi.imageModels)
  const chosen = (m: ImageModel) => (current ? current === m.id : m.default)
  return (
    <>
      <h1 className="screen-title">Картинки</h1>
      <div className="group">
        <Toggle
          icon="image"
          tone="orange"
          title="Рисовать картинки"
          sub={on ? "бот рисует по описанию" : "выключены"}
          on={on}
          busy={settings.busy}
          onChange={(v) => settings.save({ image_gen_enabled: v })}
        />
      </div>
      <ApplyNote bot={bot} settings={settings} go={go} />
      {on ? (
        <>
          <span className="label">Модель</span>
          {error ? <ErrorNote error={error} retry={reload} /> : null}
          {!data && !error ? <Skeleton rows={2} /> : null}
          {data ? (
            <div className="group">
              {data.models.map((m) => (
                <Choice
                  key={m.id}
                  title={m.name}
                  sub={`${m.rub_per_image.replace(".", ",")} ₽ за картинку${m.default ? " · по умолчанию" : ""}`}
                  on={chosen(m)}
                  busy={settings.busy}
                  onPick={() => !chosen(m) && settings.save({ image_gen_model: m.default ? null : m.id })}
                />
              ))}
            </div>
          ) : null}
        </>
      ) : null}
    </>
  )
}

/** Kopecks per 1000 characters as «0,30 ₽ за 1000 знаков»: the catalogue's own rate, shown only. */
function perThousand(kopecks?: number): string | null {
  if (!kopecks) return null
  const rub = (kopecks / 100).toFixed(2).replace(/\.00$/, "").replace(".", ",")
  return `${rub} ₽ за 1000 знаков`
}

const genders: Record<string, string> = { female: "женский", male: "мужской", neutral: "нейтральный" }

/** Plays one voice sample at a time; tapping the playing one stops it. */
function useSample() {
  const audio = useRef<HTMLAudioElement | null>(null)
  const [playing, setPlaying] = useState<string | null>(null)
  useEffect(() => () => audio.current?.pause(), [])
  const toggle = (url: string) => {
    audio.current?.pause()
    if (playing === url) {
      setPlaying(null)
      return
    }
    const a = new Audio(url)
    audio.current = a
    a.onended = () => setPlaying(null)
    a.onerror = () => setPlaying(null)
    a.play().then(
      () => setPlaying(url),
      () => setPlaying(null),
    )
  }
  return { playing, toggle }
}

/**
 * «Голос»: which voice the bot answers with when it speaks. A tap saves the
 * model and voice together; the next voice answer uses them, no restart.
 */
function VoiceScreen({ bot, settings }: { bot: Bot; settings: Settings }) {
  const { data, error, reload } = useLoad(panelApi.voiceModels)
  const sample = useSample()
  const { tts_model: model, tts_voice: voice } = bot.settings
  const chosenDefault = !model && !voice
  const isOn = (m: VoiceModel, v: Voice) =>
    model === m.id && (voice ? voice === v.id : (m.default_voice ?? m.voices?.[0]?.id) === v.id)
  const def = data?.default
  const defName = (() => {
    if (!def || !data) return null
    const m = data.models.find((x) => x.id === def.model)
    const v = m?.voices?.find((x) => x.id === def.voice)
    return m ? `${v?.name ?? def.voice} · ${m.name}` : null
  })()

  return (
    <>
      <h1 className="screen-title">Голос</h1>
      <p className="hint">Так бот звучит, когда отвечает голосовым сообщением. Голосовые оплачиваются с вашего баланса.</p>
      {error ? <ErrorNote error={error} retry={reload} /> : null}
      {!data && !error ? <Skeleton rows={3} /> : null}
      {data ? (
        <>
          <div className="group">
            <Choice
              title="По умолчанию"
              sub={defName ?? undefined}
              on={chosenDefault}
              busy={settings.busy}
              onPick={() => !chosenDefault && settings.save({ tts_model: null, tts_voice: null })}
            />
          </div>
          {data.models.map((m) => (
            <div key={m.id}>
              <span className="label">{m.name}</span>
              {m.description || perThousand(m.kopecks_per_1000_chars) ? (
                <p className="hint">{[m.description, perThousand(m.kopecks_per_1000_chars)].filter(Boolean).join(" · ")}</p>
              ) : null}
              <div className="group">
                {(m.voices ?? []).map((v) => (
                  <div className="voice-row" key={v.id}>
                    <Choice
                      title={v.name}
                      sub={[v.gender ? genders[v.gender] ?? v.gender : null, v.tone].filter(Boolean).join(", ") || undefined}
                      on={isOn(m, v)}
                      busy={settings.busy}
                      onPick={() => !isOn(m, v) && settings.save({ tts_model: m.id, tts_voice: v.id })}
                    />
                    {v.sample_url ? (
                      <button
                        className="voice-row__play"
                        aria-label={sample.playing === v.sample_url ? "Остановить" : `Послушать: ${v.name}`}
                        onClick={() => sample.toggle(v.sample_url!)}
                      >
                        <Icon name={sample.playing === v.sample_url ? "stop" : "play"} size={18} />
                      </button>
                    ) : null}
                  </div>
                ))}
              </div>
            </div>
          ))}
        </>
      ) : null}
      {settings.error ? <p className="note-error">{settings.error}</p> : settings.saved ? <p className="hint">Сохранено</p> : null}
    </>
  )
}

function Deleted() {
  return (
    <>
      <h1 className="screen-title">Бот удалён</h1>
      <p className="hint">Его память, файлы и напоминания удаляются.</p>
      <button className="primary" onClick={closePanel}>
        Закрыть
      </button>
    </>
  )
}

function AppCode() {
  const [code, setCode] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState<string | null>(null)
  useEffect(() => {
    if (!code) return
    const timeout = window.setTimeout(() => setCode(null), 600_000)
    return () => window.clearTimeout(timeout)
  }, [code])

  const issue = async () => {
    setBusy(true)
    setError(null)
    setCode(null)
    try {
      setCode((await panelApi.appCode()).code)
    } catch (err) {
      setError(explain(err))
    } finally {
      setBusy(false)
    }
  }

  return (
    <section className="card">
      <button className="row" disabled={busy} onClick={issue}>Открыть в приложении КлеоХаб</button>
      {code && <p>Введите в приложении код <strong>{code}</strong>. Он действует 10 минут. Никому его не сообщайте.</p>}
      {error && <p role="alert">{error}</p>}
    </section>
  )
}
