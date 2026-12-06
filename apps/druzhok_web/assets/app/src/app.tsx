import { useCallback, useEffect, useState } from "react"
import { explain, panelApi, setBillingBase, support, type Bot } from "./api"
import { applyTheme, initData, musicToken, webApp } from "./telegram"
import { Icon, Skeleton } from "./ui"
import type { Tab } from "./nav"
import Home from "./home"
import Billing from "./billing"
import Settings from "./settings"
import Support from "./support"
import Music from "./music"
import cleoBot from "./cleo-bot.png"

// The bot panel: what a bot's owner sees inside Telegram (druzhok spec
// docs/superpowers/specs/2026-10-24-bot-panel-design.md). Four tabs: Бот (its
// state, what is left of its plan, setup, what it knows and can do, invites),
// Счёт (the plan, its limits, plans and payments, served by ruoc-gateway),
// Поддержка (conversations with the team, also ruoc-gateway's) and Настройки
// (settings, access, delete).

const tabs: [Tab, string, string][] = [
  ["home", "Бот", "home"],
  ["billing", "Счёт", "wallet"],
  ["support", "Поддержка", "chat"],
  ["settings", "Настройки", "gear"],
]

// ?page=files opens Бот's Файлы (the disk notices' «Открыть Файлы» button).
function startScreen(): string | undefined {
  return new URLSearchParams(window.location.search).get("page") === "files" ? "files" : undefined
}

// ?tab= opens a tab directly: the out-of-money notice sends tab=billing, the
// support note tab=support, and
// buttons made earlier may still say tab=more, tab=memory or tab=files, the
// last two now part of Бот.
function startTab(): Tab {
  const t = new URLSearchParams(window.location.search).get("tab")
  if (t === "billing" || t === "support" || t === "settings") return t
  if (t === "more") return "settings"
  return "home"
}

export default function App() {
  const [bot, setBot] = useState<Bot | null>(null)
  const [failure, setFailure] = useState<string | null>(null)
  // `n` remounts the tab, so going to a sub-screen from elsewhere starts it fresh.
  const [nav, setNav] = useState<{ tab: Tab; screen?: string; n: number }>(() =>
    startScreen() ? { tab: "home", screen: startScreen(), n: 0 } : { tab: startTab(), n: 0 },
  )
  const [unread, setUnread] = useState(0)
  // ?music= opens «Песня» over the tabs until the owner leaves it.
  const [music, setMusic] = useState(musicToken())

  useEffect(() => {
    applyTheme()
    webApp()?.ready()
    webApp()?.expand()
    if (!initData()) {
      setFailure("Откройте кабинет кнопкой «Кабинет» в чате с ботом.")
      return
    }
    panelApi.bot().then(
      (b) => {
        setBillingBase(b.billing_url)
        setBot(b)
        // Only the tab's dot: without it the panel works the same.
        support.unread().then((u) => setUnread(u.unread), () => {})
      },
      (err) => setFailure(explain(err)),
    )
  }, [])

  const go = useCallback((tab: Tab, screen?: string) => {
    setMusic("")
    setNav((cur) => ({ tab, screen, n: cur.n + 1 }))
    window.scrollTo(0, 0)
  }, [])

  if (failure)
    return (
      <main className="app">
        <p className="notice">{failure}</p>
      </main>
    )

  return (
    <>
      <main className="app app--tabs">
        {!bot ? (
          <Skeleton hero rows={4} />
        ) : (
          <div key={nav.n} className="screen">
            {music ? (
              <Music token={music} onClose={() => go("home")} />
            ) : (
              <>
                {nav.tab === "home" && <Home bot={bot} go={go} start={nav.screen} />}
                {nav.tab === "billing" && <Billing start={nav.screen} />}
                {nav.tab === "settings" && <Settings bot={bot} onBot={setBot} go={go} />}
                {nav.tab === "support" && <Support onUnread={setUnread} />}
              </>
            )}
            <footer className="made-by">
              <img src={cleoBot} alt="" width={24} height={24} />
              <span>Сделано в Cleo</span>
            </footer>
          </div>
        )}
      </main>
      <nav className="tabbar" aria-label="Разделы">
        {tabs.map(([id, label, icon]) => (
          <button
            key={id}
            className={!music && nav.tab === id ? "tabbar__tab tabbar__tab--on" : "tabbar__tab"}
            aria-current={!music && nav.tab === id ? "page" : undefined}
            onClick={() => go(id)}
          >
            <span className="tabbar__icon">
              <Icon name={icon} size={24} />
              {id === "support" && unread > 0 ? <span className="tabbar__dot" role="img" aria-label="Есть непрочитанный ответ" /> : null}
            </span>
            <span>{label}</span>
          </button>
        ))}
      </nav>
    </>
  )
}
