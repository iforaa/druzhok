import { useEffect, useRef, useState } from "react"
import { APIError, explain, panelApi, type MusicJob, type MusicState } from "./api"
import { closePanel, hapticNotice } from "./telegram"
import { ErrorNote, Skeleton } from "./ui"

// «Песня»: a song the bot asked for, opened from the «Оплатить» button in the
// owner's chat (?music=<token>). Only the owner's tap here starts it and pays
// for it; the bot cannot. A successful «Оплатить» shows a check, taps, and closes
// the panel after 1.5 s: the song and any later refusal come to the chat. Opened
// again, the screen shows the song as it is now, with no auto-close.

const closeAfterPayMs = 1500

const stateText: Record<MusicState, string> = {
  awaiting_owner: "Ждёт вашего решения",
  submitting: "Отправляем заказ…",
  pending: "Песня делается. Обычно это несколько минут, она придёт в чат с ботом.",
  done: "Готово: песня отправлена в чат с ботом.",
  failed: "Не получилось",
  cancelled: "Отменено. Деньги не списаны.",
  superseded: "Этот заказ заменён новым. Денег не списано. Новая кнопка «Оплатить» — в последнем сообщении бота.",
  expired: "Уже неактуально: попросите бота ещё раз.",
}

const following: MusicState[] = ["submitting", "pending"]

export default function Music({ token, onClose }: { token: string; onClose: () => void }) {
  const [job, setJob] = useState<MusicJob | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)
  // Paid on this screen just now: the success state, then the panel closes.
  const [sent, setSent] = useState(false)
  const closeTimer = useRef<number | null>(null)

  useEffect(
    () => () => {
      if (closeTimer.current !== null) window.clearTimeout(closeTimer.current)
    },
    [],
  )

  const load = () =>
    panelApi.music(token).then(
      (j) => {
        setJob((current) => current?.id === j.id && current.state === "superseded" ? current : j)
        setError(null)
      },
      (err) => setError(explain(err)),
    )

  useEffect(() => {
    load()
  }, [token])

  // While the song is on its way, look again every 5 s for up to 20 min.
  const state = job?.state
  useEffect(() => {
    if (!state || !following.includes(state)) return
    const started = Date.now()
    const timer = window.setInterval(() => {
      if (Date.now() - started > 1_200_000) window.clearInterval(timer)
      else load()
    }, 5000)
    return () => window.clearInterval(timer)
  }, [state])

  const decide = async (pay: boolean) => {
    setBusy(true)
    setError(null)
    try {
      const next = await (pay ? panelApi.payMusic(token) : panelApi.cancelMusic(token))
      setJob(next)
      // Close only after a successful payment decision.
      if (pay && following.includes(next.state)) {
        setSent(true)
        hapticNotice("success")
        closeTimer.current = window.setTimeout(closePanel, closeAfterPayMs)
      }
    } catch (err) {
      if (err instanceof APIError && err.kind === "music_superseded") {
        setJob((current) => current && { ...current, state: "superseded" })
        return
      }
      const why = explain(err)
      // The song may have moved on (paid elsewhere, expired): show what it is now,
      // and keep the refusal (an «open the panel again» must stay on screen).
      await load()
      setError(why)
    } finally {
      setBusy(false)
    }
  }

  if (!job) return error ? <ErrorNote error={error} retry={load} /> : <Skeleton rows={3} />

  if (sent)
    return (
      <section className="song-sent" role="status" aria-live="polite">
        <svg className="song-sent__check" viewBox="0 0 52 52" aria-hidden="true">
          <circle className="song-sent__circle" cx="26" cy="26" r="24" />
          <path className="song-sent__tick" d="M15 27l7 7 15-16" />
        </svg>
        <p className="song-sent__title">Заказ отправлен</p>
        <p className="hint">Песня придёт в чат</p>
      </section>
    )

  return (
    <>
      <h1 className="screen-title">{job.mode === "recording" ? "Песня по вашей записи" : "Песня по описанию"}</h1>
      <section className="card">
        {job.same_recording && <p>Та же запись, что в прошлой песне.</p>}
        {job.same_lyrics && <p>Тот же текст, что в прошлой песне.</p>}
        <dl className="pairs">
          <div>
            <dt>Что</dt>
            <dd>{job.mode === "recording" ? "Звучание задаёт ваша запись" : job.description}</dd>
          </div>
          {job.lyrics ? (
            <div>
              <dt>Слова</dt>
              <dd className="song__lyrics">{job.lyrics}</dd>
            </div>
          ) : null}
          {job.reference ? (
            <div>
              <dt>Основа</dt>
              <dd>Ваша запись: на неё ответило сообщение с кнопкой «Оплатить»</dd>
            </div>
          ) : null}
          <div>
            <dt>Модель</dt>
            <dd>{job.model_name}</dd>
          </div>
          {job.duration ? (
            <div>
              <dt>Длина</dt>
              <dd>{job.duration} с</dd>
            </div>
          ) : null}
          <div>
            <dt>Цена</dt>
            <dd>{job.price}</dd>
          </div>
        </dl>
      </section>

      <p className="hint">
        {stateText[job.state]}
        {job.state === "failed" && job.error ? `: ${job.error}` : null}
      </p>
      {job.state === "awaiting_owner" && job.error ? (
        <p className="note-error">Не оплачено: {job.error}. Пополните баланс и нажмите «Оплатить» ещё раз.</p>
      ) : null}
      {error && job.state !== "superseded" ? <p className="note-error">{error}</p> : null}

      {job.state === "awaiting_owner" ? (
        <div className="buttons">
          <button className="secondary" disabled={busy} onClick={() => decide(false)}>
            Отмена
          </button>
          <button className="primary" disabled={busy} onClick={() => decide(true)}>
            Оплатить {job.price}
          </button>
        </div>
      ) : (
        <div className="buttons">
          <button className="secondary" onClick={onClose}>
            К боту
          </button>
          <button className="primary" onClick={closePanel}>
            Закрыть
          </button>
        </div>
      )}
      {job.state === "awaiting_owner" ? (
        <p className="hint">Оплата с тарифа или баланса бота, как за картинки. Деньги списываются, когда песня готова.</p>
      ) : null}
    </>
  )
}
