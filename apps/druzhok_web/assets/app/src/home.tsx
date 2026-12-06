import { useEffect, useLayoutEffect, useRef, useState } from "react"
import { api, cached, invalidate, panelApi, type Bot, type Files, type Me } from "./api"
import { backButton, closePanel, openTelegram } from "./telegram"
import { initials, plural } from "./format"
import { Icon, Row, useLoad } from "./ui"
import { planLine } from "./billing"
import { MemoryList, MemoryView, type MemoryScreen } from "./memory"
import Invites from "./invites"
import FilesPage from "./files"
import type { Go } from "./nav"

// Бот: who the bot is and whether it is up, what is left of its plan in one
// line into Счёт, what is left to set up, what it knows and can do, what to try,
// invites. Each part loads on its own, so ruoc being slow does not
// hide the bot, and a bot whose files cannot be read still shows its plan.

const stateText: Record<Bot["state"], [string, string]> = {
  awake: ["работает", "Отвечает сразу."],
  asleep: ["спит", "Проснётся от первого сообщения, это занимает несколько секунд."],
  starting: ["запускается", "Будет готов через несколько секунд."],
  stopped: ["остановлен", "Бот сейчас не отвечает. Напишите в поддержку."],
  error: ["не запустился", "Бот сейчас не отвечает. Мы уже знаем об этом."],
}

/**
 * The bot's chat with /new typed in. Telegram cannot send it as the owner, so
 * the owner presses Send and hermes's own /new starts a clean conversation.
 */
export function newChatLink(username: string): string {
  return `https://t.me/${encodeURIComponent(username)}?text=%2Fnew`
}

// «Новый разговор»: opens the chat with /new typed in and closes the panel
// (since Bot API 7.0 openTelegramLink leaves the Mini App open). No username,
// or no way to open the link: a still hint instead.
function NewChatRow({ username }: { username: string | null }) {
  const [failed, setFailed] = useState(false)
  if (!username || failed) {
    return <Row icon="chat" tone="grey" title="Новый разговор" sub="Напишите боту /new" />
  }
  return (
    <Row
      icon="chat"
      tone="teal"
      title="Новый разговор"
      sub="Начать с чистого листа, чтобы старые просьбы не мешали новым. Память о вас, файлы и настройки останутся."
      onClick={() => {
        if (openTelegram(newChatLink(username))) closePanel()
        else setFailed(true)
      }}
    />
  )
}

export function botTitle(bot: Bot): string {
  return bot.title ?? (bot.username ? `@${bot.username}` : bot.name)
}

interface Step {
  id: string
  title: string
  done: boolean
  hint: string
  action: { label: string; run: () => void }
}

function steps(bot: Bot, files: Files | null, me: Me | null, go: Go): Step[] {
  const chat = { label: "Написать боту", run: closePanel }
  const list: Step[] = [
    {
      id: "receipt",
      title: "Почта для чеков",
      done: !!me?.receipt.verified,
      hint: "На неё придут чеки, когда будете оплачивать тариф.",
      action: { label: "Указать почту", run: () => go("billing", "receipt") },
    },
    {
      id: "user",
      title: "Расскажите о себе",
      done: !!files?.user,
      hint: "Напишите боту, чем занимаетесь и что вам интересно, — он запомнит и будет отвечать точнее.",
      action: chat,
    },
    {
      id: "job",
      title: "Первое напоминание",
      done: !!files && files.jobs.count > 0,
      hint: "Попросите: «Каждое утро в 9 присылай мне погоду и планы на день».",
      action: chat,
    },
  ]
  if (bot.settings.website_hosting_enabled)
    list.push({
      id: "site",
      title: "Свой сайт",
      done: !!files?.site?.files,
      hint: "Попросите: «Сделай мне сайт-визитку».",
      action: chat,
    })
  return list
}

type Screen = { kind: "main" } | { kind: "invites" } | { kind: "storage" } | MemoryScreen

export default function Home({ bot, go, start }: { bot: Bot; go: Go; start?: string }) {
  const files = useLoad(() => cached("files", panelApi.files))
  const me = useLoad(() => cached("me", api.me))
  const [screen, setScreen] = useState<Screen>(start === "files" ? { kind: "storage" } : { kind: "main" })

  // Coming back from a detail returns to the same place in the list, so the
  // next row is one tap away. Before paint, so the page does not jump.
  const mainY = useRef(0)
  const open = (next: Screen) => {
    if (screen.kind === "main") mainY.current = window.scrollY
    setScreen(next)
  }
  useLayoutEffect(() => {
    window.scrollTo(0, screen.kind === "main" ? mainY.current : 0)
  }, [screen])

  // An open editor takes the back button first, to ask about unsaved text.
  const editorBack = useRef<(() => void) | null>(null)

  useEffect(() => {
    // Файлы runs its own back button: up a folder, then out.
    if (screen.kind === "storage") return
    return backButton(
      screen.kind === "main"
        ? null
        : () => {
            if (editorBack.current) editorBack.current()
            else setScreen(screen.kind === "text" && screen.back ? screen.back : { kind: "main" })
          },
    )
  }, [screen])

  if (screen.kind === "invites") return <Invites />
  if (screen.kind === "storage") return <FilesPage onClose={() => setScreen({ kind: "main" })} />
  if (screen.kind !== "main")
    return (
      <MemoryView
        screen={screen}
        open={open}
        mnemosyne={bot.settings.memory_provider === "mnemosyne"}
        onBack={editorBack}
        onSaved={() => {
          invalidate("files")
          files.reload()
        }}
      />
    )

  const list = steps(bot, files.data, me.data, go)
  const left = list.filter((s) => !s.done)
  const known = files.data !== null && me.data !== null
  const [state, stateHint] = stateText[bot.state]
  const title = botTitle(bot)
  const plan = me.data ? planLine(me.data) : null

  return (
    <>
      <header className="bot-head">
        <span className="avatar" aria-hidden="true">
          {initials(title)}
        </span>
        <div className="bot-head__text">
          <h1 className="hero__name">{title}</h1>
          {bot.username && bot.title ? <p className="hero__handle">@{bot.username}</p> : null}
        </div>
        <span className={`chip chip--${bot.state}`}>{state}</span>
      </header>
      <p className="hint">{stateHint}</p>

      <div className="group">
        {plan ? (
          <Row icon="card" tone="blue" title={plan.title} sub={plan.sub} onClick={() => go("billing")} />
        ) : me.error ? (
          <Row icon="card" tone="grey" title="Тариф сейчас не загрузился" onClick={() => go("billing")} />
        ) : (
          <div className="skeleton__line" aria-busy="true" />
        )}
        <Row
          icon="disk"
          tone="grey"
          title="Место для файлов"
          sub={bot.disk ?? "Что занимает место и что можно удалить"}
          onClick={() => open({ kind: "storage" })}
        />
        <NewChatRow username={bot.username} />
      </div>

      <button className="invite-card" onClick={() => open({ kind: "invites" })}>
        <span className="invite-card__icon" aria-hidden="true">
          <Icon name="gift" size={22} />
        </span>
        <span className="invite-card__text">
          <span className="invite-card__title">Пригласить друга</span>
          <span className="invite-card__sub">Друг сможет создать своего бота</span>
        </span>
        <Icon name="chevron" size={18} />
      </button>

      {known && left.length > 0 ? (
        <>
          <span className="label">
            Настройка · {left.length === 1 ? "остался 1 шаг" : `осталось ${left.length} ${plural(left.length, "шаг", "шага", "шагов")}`}
          </span>
          {left.map((s) => (
            <section key={s.id} className="step">
              <div className="step__body">
                <p className="step__title">{s.title}</p>
                <p className="hint">{s.hint}</p>
                <button className="secondary secondary--small" onClick={s.action.run}>
                  {s.action.label}
                </button>
              </div>
            </section>
          ))}
        </>
      ) : null}

      <MemoryList
        files={files.data}
        error={files.error}
        reload={files.reload}
        mnemosyne={bot.settings.memory_provider === "mnemosyne"}
        open={open}
      />

    </>
  )
}
