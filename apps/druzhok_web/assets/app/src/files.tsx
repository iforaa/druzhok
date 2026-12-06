import { useEffect, useState } from "react"
import { APIError, explain, panelApi, type Storage, type StorageEntry } from "./api"
import { backButton, confirmDialog, hapticNotice } from "./telegram"
import { size } from "./format"
import { ErrorNote, Icon, Skeleton, useLoad } from "./ui"

// Файлы (bot storage spec D2.4, contract C1): what takes the bot's space, by
// kind, then the workspace one folder at a time, largest first. Each entry's
// ⋯ offers «Удалить» and, for a file up to 16 MB, «Прислать в чат». Chat
// history and memory are counted here but never deleted from here.

const kinds: [keyof Storage["kinds"], string, string][] = [
  ["files_kb", "Файлы", "var(--accent)"],
  ["temporary_kb", "Временные", "var(--warn)"],
  ["history_kb", "История чатов", "var(--ok)"],
  ["memory_kb", "Память", "var(--brand-pink)"],
  ["other_kb", "Другое", "var(--hint)"],
]

const kb = (n: number) => size(n * 1024)

function why(err: unknown): string {
  if (err instanceof APIError) {
    switch (err.kind) {
      case "refused":
        return err.message.startsWith("site")
          ? "Файлы сайта удаляет бот: попросите его."
          : "Это удалить здесь нельзя."
      case "too_large":
        return "Файл больше 16 МБ: Telegram его не примет от бота."
      case "telegram_failed":
        return "Telegram не принял файл. Попробуйте ещё раз чуть позже."
      case "no_owner":
        return "Не знаю, в какой чат прислать файл."
      case "bad_path":
        return "Такого файла нет."
      case "unavailable":
        return "Сейчас не получилось. Попробуйте ещё раз."
    }
  }
  return explain(err)
}

function Bar({ data }: { data: Storage }) {
  const whole = data.limit_kb ?? Math.max(data.used_kb, 1)
  const pct = data.limit_kb ? Math.min(100, Math.round((data.used_kb / data.limit_kb) * 100)) : null
  return (
    <div className="storage">
      <div className="meter__head">
        <span>
          {kb(data.used_kb)}
          {data.limit_kb ? ` из ${kb(data.limit_kb)}` : ""}
        </span>
        {pct !== null ? <span className="meter__pct">{pct}%</span> : null}
      </div>
      <div className="storage__bar" role="img" aria-label={pct !== null ? `Занято ${pct}%` : "Занято"}>
        {kinds.map(([key, , color]) =>
          data.kinds[key] > 0 ? (
            <div key={key} style={{ width: `${(data.kinds[key] / whole) * 100}%`, background: color }} />
          ) : null,
        )}
      </div>
      <ul className="storage__legend">
        {kinds.map(([key, label, color]) => (
          <li key={key}>
            <span className="storage__dot" style={{ background: color }} />
            <span>{label}</span>
            <span className="storage__kb">{kb(data.kinds[key])}</span>
          </li>
        ))}
      </ul>
      {data.state === "full" ? (
        <p className="error">Место закончилось: бот не может принимать новые файлы. Удалите ненужное.</p>
      ) : data.state === "warn" ? (
        <p className="hint">Место почти занято.</p>
      ) : null}
    </div>
  )
}

function EntryRow({
  entry,
  inSites,
  open,
  busy,
  onDelete,
  onSend,
}: {
  entry: StorageEntry
  inSites: boolean
  open: () => void
  busy: boolean
  onDelete: () => void
  onSend: () => void
}) {
  const [menu, setMenu] = useState(false)
  const canDelete = !inSites
  const hasMenu = canDelete || entry.sendable
  return (
    <div className="row row--stack">
      <div className="row__line">
        <button className="storage__entry" onClick={entry.dir ? open : () => hasMenu && setMenu(!menu)}>
          <span className={`bubble bubble--${entry.dir ? "blue" : "grey"}`}>
            <Icon name={entry.dir ? "folder" : "file"} size={20} />
          </span>
          <span className="row__text">
            <span className="row__title storage__name">{entry.name}</span>
            <span className="row__sub">{kb(entry.size_kb)}</span>
          </span>
        </button>
        {hasMenu ? (
          <button className="storage__more" aria-label="Действия" aria-expanded={menu} onClick={() => setMenu(!menu)}>
            <Icon name="more" size={20} />
          </button>
        ) : null}
      </div>
      {menu ? (
        <div className="storage__actions">
          {entry.sendable ? (
            <button className="secondary secondary--small" disabled={busy} onClick={onSend}>
              Прислать в чат
            </button>
          ) : null}
          {canDelete ? (
            <button className="secondary secondary--small storage__delete" disabled={busy} onClick={onDelete}>
              Удалить
            </button>
          ) : null}
        </div>
      ) : null}
    </div>
  )
}

export default function Files({ onClose }: { onClose: () => void }) {
  const [path, setPath] = useState<string[]>([])
  const load = useLoad(() => panelApi.storage(path.join("/")), [path.join("/")])
  const [fresh, setData] = useState<Storage | null>(null)
  // What a previous folder answered is not shown under this one's path.
  const data = fresh && fresh.path === path.join("/") ? fresh : null
  const [busy, setBusy] = useState(false)
  const [note, setNote] = useState<{ text: string; error: boolean } | null>(null)

  useEffect(() => setData(load.data), [load.data])
  // Going elsewhere clears the last note; a delete's own move keeps it.
  const go = (next: string[]) => {
    setNote(null)
    setPath(next)
  }

  useEffect(() => backButton(() => (path.length > 0 ? go(path.slice(0, -1)) : onClose())), [path, onClose])

  const inSites = path[0] === "sites"
  const target = (e: StorageEntry) => [...path, e.name].join("/")

  async function remove(e: StorageEntry) {
    // Telegram's confirm takes 256 characters: a long name is shortened in it.
    const name = e.name.length > 120 ? `${e.name.slice(0, 117)}…` : e.name
    const what = e.dir ? `папку «${name}» со всем, что в ней` : `«${name}»`
    if (!(await confirmDialog(`Удалить ${what}? Вернуть будет нельзя.`))) return
    setBusy(true)
    setNote(null)
    try {
      const next = await panelApi.deleteEntry(target(e))
      hapticNotice("success")
      // The answer is the folder the entry was in, or the workspace if that went too.
      setPath(next.path ? next.path.split("/") : [])
      setData(next)
      setNote({ text: `Удалено: ${e.name}`, error: false })
    } catch (err) {
      hapticNotice("error")
      setNote({ text: why(err), error: true })
    } finally {
      setBusy(false)
    }
  }

  async function send(e: StorageEntry) {
    setBusy(true)
    setNote(null)
    try {
      await panelApi.sendEntry(target(e))
      hapticNotice("success")
      setNote({ text: `«${e.name}» отправлен в чат с ботом.`, error: false })
    } catch (err) {
      hapticNotice("error")
      setNote({ text: why(err), error: true })
    } finally {
      setBusy(false)
    }
  }

  return (
    <>
      <h1 className="screen-title">Файлы</h1>
      {load.error && !data ? (
        <ErrorNote error={load.error} retry={load.reload} />
      ) : !data ? (
        <Skeleton rows={5} />
      ) : (
        <>
          {path.length === 0 ? (
            <div className="card">
              <Bar data={data} />
              <p className="hint">История чатов и память здесь не удаляются.</p>
            </div>
          ) : (
            <div className="storage__crumbs">
              <button className="link" onClick={() => go([])}>
                Файлы
              </button>
              {path.map((seg, i) => (
                <span key={i}>
                  {" / "}
                  {i === path.length - 1 ? (
                    <span>{seg}</span>
                  ) : (
                    <button className="link" onClick={() => go(path.slice(0, i + 1))}>
                      {seg}
                    </button>
                  )}
                </span>
              ))}
            </div>
          )}

          {note ? <p className={note.error ? "error" : "hint"}>{note.text}</p> : null}
          {inSites ? <p className="hint">Файлы сайта удаляет бот: попросите его.</p> : null}

          {data.entries.length === 0 ? (
            <p className="hint">{path.length === 0 ? "Файлов пока нет." : "Папка пуста."}</p>
          ) : (
            <div className="group">
              {data.entries.map((e) => (
                <EntryRow
                  key={e.name}
                  entry={e}
                  inSites={inSites || (path.length === 0 && e.name === "sites")}
                  open={() => go([...path, e.name])}
                  busy={busy}
                  onDelete={() => remove(e)}
                  onSend={() => send(e)}
                />
              ))}
            </div>
          )}
          {data.partial ? (
            <p className="hint">Показаны не все: здесь слишком много файлов, посчитать всё сразу не получилось.</p>
          ) : null}
        </>
      )}
    </>
  )
}
