// The part of Telegram's WebApp object the cabinet uses. telegram-web-app.js
// puts it on window before the app loads; outside Telegram it is there but
// empty, and initData is "".

interface BackButton {
  show(): void
  hide(): void
  onClick(cb: () => void): void
  offClick(cb: () => void): void
}

interface WebApp {
  initData: string
  colorScheme?: "light" | "dark"
  ready(): void
  expand(): void
  close?(): void
  openLink(url: string): void
  openTelegramLink?(url: string): void
  setHeaderColor?(color: string): void
  setBackgroundColor?(color: string): void
  setBottomBarColor?(color: string): void
  onEvent?(event: string, cb: () => void): void
  enableClosingConfirmation?(): void
  disableClosingConfirmation?(): void
  showConfirm?(message: string, cb: (ok: boolean) => void): void
  showPopup?(
    params: { title?: string; message: string; buttons?: { id?: string; type?: string; text?: string }[] },
    cb?: (id: string) => void,
  ): void
  BackButton: BackButton
  HapticFeedback?: HapticFeedback
}

interface HapticFeedback {
  notificationOccurred(type: "error" | "success" | "warning"): void
}

declare global {
  interface Window {
    Telegram?: { WebApp?: WebApp }
  }
}

export function webApp(): WebApp | undefined {
  return window.Telegram?.WebApp
}

/** The signed init data, or "" outside Telegram. */
export function initData(): string {
  return webApp()?.initData ?? ""
}

/** The bot the cabinet was opened from, from ?bot= in its address. */
export function botID(): string {
  const id = new URLSearchParams(window.location.search).get("bot") ?? ""
  return /^\d{1,20}$/.test(id) ? id : ""
}

/** A song waiting for the owner's decision, from ?music= in the «Оплатить» button's address. */
export function musicToken(): string {
  const t = new URLSearchParams(window.location.search).get("music") ?? ""
  return /^[A-Za-z0-9_-]{20,100}$/.test(t) ? t : ""
}

/**
 * Opens the bank's page in the system browser. Telegram honours this only
 * during a tap, so it is called from a button's own click. False when it
 * could not: the page then shows the link to tap or copy.
 */
export function openExternal(url: string): boolean {
  const app = webApp()
  if (!app?.openLink) return false
  try {
    app.openLink(url)
    return true
  } catch {
    return false
  }
}

/** Shows Telegram's back button while a sub-screen is open. */
export function backButton(onBack: (() => void) | null): () => void {
  const button = webApp()?.BackButton
  if (!button) return () => {}
  if (!onBack) {
    button.hide()
    return () => {}
  }
  button.show()
  button.onClick(onBack)
  // Hidden on the way out too: switching tabs unmounts a sub-screen, and a
  // Back button left showing would do nothing.
  return () => {
    button.offClick(onBack)
    button.hide()
  }
}

/**
 * The panel wears its own colours, light or dark as the owner's Telegram is,
 * and asks Telegram to paint its header and background to match so the page
 * does not sit in a frame of another colour.
 */
export function applyTheme() {
  const app = webApp()
  const paint = () => {
    const scheme = app?.colorScheme === "light" ? "light" : "dark"
    document.documentElement.dataset.theme = scheme
    const bg = getComputedStyle(document.documentElement).getPropertyValue("--bg").trim()
    if (!bg) return
    try {
      app?.setHeaderColor?.(bg)
      app?.setBackgroundColor?.(bg)
      app?.setBottomBarColor?.(bg)
    } catch {
      // An old client without these: the frame keeps Telegram's colour.
    }
  }
  paint()
  app?.onEvent?.("themeChanged", paint)
}

/** Opens a t.me link inside Telegram (a share sheet, a chat), else outside. */
export function openTelegram(url: string): boolean {
  const app = webApp()
  try {
    if (app?.openTelegramLink && url.startsWith("https://t.me/")) {
      app.openTelegramLink(url)
      return true
    }
  } catch {
    // fall through to an ordinary link
  }
  return openExternal(url)
}

/**
 * While on, Telegram asks before the panel is closed. An old client without it
 * closes as it always did.
 */
export function closingConfirmation(on: boolean) {
  try {
    if (on) webApp()?.enableClosingConfirmation?.()
    else webApp()?.disableClosingConfirmation?.()
  } catch {
    // An old client: nothing to do.
  }
}

/**
 * Telegram's own yes/no dialog; `otherwise` on a client without it. A dialog
 * already open also makes showConfirm throw: that is no answer, so false.
 */
export function confirmDialog(message: string, otherwise = false): Promise<boolean> {
  const app = webApp()
  return new Promise((resolve) => {
    try {
      if (app?.showConfirm) {
        app.showConfirm(message, (ok) => resolve(ok))
        return
      }
    } catch (err) {
      resolve(err instanceof Error && err.message === "WebAppMethodUnsupported" ? otherwise : false)
      return
    }
    resolve(otherwise)
  })
}

/** Telegram's haptic tap for an outcome; nothing on a client without it. */
export function hapticNotice(type: "error" | "success" | "warning") {
  try {
    webApp()?.HapticFeedback?.notificationOccurred(type)
  } catch {
    // An old client: no haptics.
  }
}

/** Closes the panel, back to the chat with the bot. */
export function closePanel() {
  webApp()?.close?.()
}
