"use client"

import Link from "next/link"
import { useEffect, useState, type FormEvent } from "react"
import { formatAgo, localizeMessage, useI18n } from "./i18n.tsx"
import type { Place } from "./places.ts"
import { useStore } from "./store.tsx"
import type { ThreadPost, ThreadSummary, ThreadTopic } from "./types.ts"

const TOPICS: ThreadTopic[] = ["delay", "shop", "odd", "general"]

function TalkError({ message }: { message: string }) {
  const { lang } = useI18n()
  if (!message) return null
  return <p role="alert">{localizeMessage(lang, message)}</p>
}

function Posts({ posts, now }: { posts: ThreadPost[]; now: number }) {
  const { lang } = useI18n()
  if (posts.length === 0) return null
  return (
    <ol className="talk-posts">
      {posts.map((post) => (
        <li key={post.id} className={post.own ? "own" : ""}>
          <header>
            <strong>{post.author}</strong>
            <time dateTime={new Date(post.createdAt).toISOString()}>{formatAgo(post.createdAt, now, lang)}</time>
          </header>
          <p>{post.body}</p>
        </li>
      ))}
    </ol>
  )
}

export function ThreadList({
  threads,
  now,
}: {
  threads: ThreadSummary[]
  now: number
}) {
  const { lang, t } = useI18n()
  const { error, loadThread, replyThread } = useStore()
  const [openId, setOpenId] = useState("")
  const [posts, setPosts] = useState<ThreadPost[]>([])
  const [pending, setPending] = useState(false)

  function toggle(id: string) {
    if (openId === id) {
      setOpenId("")
      setPosts([])
      return
    }
    setOpenId(id)
    setPosts([])
    void loadThread(id).then((next) => {
      if (next) setPosts(next)
    })
  }

  async function onReply(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (!openId || pending) return
    const form = event.currentTarget
    const data = new FormData(form)
    const body = String(data.get("body") ?? "")
    setPending(true)
    const ok = await replyThread(openId, body)
    setPending(false)
    if (!ok) return
    form.reset()
    const next = await loadThread(openId)
    if (next) setPosts(next)
  }

  if (threads.length === 0) return <p className="empty">{t("talk.empty")}</p>

  return (
    <div className="talk-list">
      {threads.map((thread) => (
        <article key={thread.id} className="thread-card">
          <header className="thread-head">
            <span className="pill">{t(`topic.${thread.topic}`)}</span>
            <strong>{thread.title}</strong>
            <small>{thread.author} · {formatAgo(thread.updatedAt || thread.createdAt, now, lang)}</small>
          </header>
          <button type="button" className="secondary" onClick={() => { void toggle(thread.id) }}>
            {openId === thread.id ? t("card.hideReplies") : `${t("talk.open")} · ${t("talk.replies", { n: thread.replies })}`}
          </button>
          {openId === thread.id ? (
            <>
              <Posts posts={posts} now={now} />
              <form className="talk-form" onSubmit={onReply}>
                <label>
                  {t("talk.reply")}
                  <textarea name="body" maxLength={500} required placeholder={t("talk.replyPh")} />
                </label>
                <TalkError message={error} />
                <button type="submit" disabled={pending}>{pending ? t("post.posting") : t("talk.reply")}</button>
              </form>
            </>
          ) : null}
        </article>
      ))}
    </div>
  )
}

export function ThreadComposer({
  scope,
  stationId,
  line,
  onPosted,
}: {
  scope: "station" | "train"
  stationId: string
  line: string
  onPosted: () => void
}) {
  const { t } = useI18n()
  const { error, openThread } = useStore()
  const [pending, setPending] = useState(false)

  async function onSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (pending) return
    const form = event.currentTarget
    const data = new FormData(form)
    setPending(true)
    const id = await openThread({
      scope,
      stationId,
      line,
      topic: String(data.get("topic") ?? "general"),
      title: String(data.get("title") ?? ""),
      body: String(data.get("body") ?? ""),
    })
    setPending(false)
    if (!id) return
    form.reset()
    onPosted()
  }

  return (
    <form className="talk-form" onSubmit={onSubmit}>
      <label>
        {t("talk.title")}
        <input name="title" maxLength={80} required placeholder={t("talk.titlePh")} />
      </label>
      <label>
        {t("topic.general")}
        <select name="topic" defaultValue="general">
          {TOPICS.map((topic) => (
            <option key={topic} value={topic}>{t(`topic.${topic}`)}</option>
          ))}
        </select>
      </label>
      <label>
        {t("talk.body")}
        <textarea name="body" maxLength={500} required placeholder={t("talk.bodyPh")} />
      </label>
      <TalkError message={error} />
      <button type="submit" disabled={pending}>{pending ? t("post.posting") : t("talk.post")}</button>
    </form>
  )
}

export function StationTalk({ stationId }: { stationId: string }) {
  const { t } = useI18n()
  const { now, listThreads } = useStore()
  const [topic, setTopic] = useState("")
  const [threads, setThreads] = useState<ThreadSummary[]>([])

  async function reload(nextTopic = topic) {
    const listed = await listThreads("station", stationId, "", nextTopic)
    if (listed) setThreads(listed)
  }

  useEffect(() => {
    void reload("")
  }, [stationId])

  return (
    <section className="talk">
      <div className="section-head">
        <h2>{t("station.talk")}</h2>
        <p className="fine">{t("station.talkLede")}</p>
      </div>
      <div className="filters">
        <button type="button" aria-pressed={topic === ""} onClick={() => { setTopic(""); void reload("") }}>{t("home.all")}</button>
        {TOPICS.map((item) => (
          <button
            key={item}
            type="button"
            aria-pressed={topic === item}
            onClick={() => { setTopic(item); void reload(item) }}
          >
            {t(`topic.${item}`)}
          </button>
        ))}
      </div>
      <div className="talk-layout">
        <ThreadComposer scope="station" stationId={stationId} line="" onPosted={() => { void reload() }} />
        <ThreadList threads={threads} now={now} />
      </div>
    </section>
  )
}

export function ReportTalk({ reportId }: { reportId: string }) {
  const { t } = useI18n()
  const { now, error, reportReplies, replyReport } = useStore()
  const [open, setOpen] = useState(false)
  const [posts, setPosts] = useState<ThreadPost[] | null>(null)
  const [pending, setPending] = useState(false)

  function show() {
    setOpen(true)
    void reportReplies(reportId).then((next) => {
      if (next) setPosts(next)
    })
  }

  async function onSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (pending) return
    const form = event.currentTarget
    const data = new FormData(form)
    setPending(true)
    const ok = await replyReport(reportId, String(data.get("body") ?? ""))
    setPending(false)
    if (!ok) return
    form.reset()
    const next = await reportReplies(reportId)
    if (next) setPosts(next)
  }

  return (
    <div className="report-talk">
      <button type="button" className="secondary" data-action="replies" onClick={() => { if (open) setOpen(false); else void show() }}>
        {open ? t("card.hideReplies") : t("card.replies")}
        {posts ? ` · ${posts.length}` : ""}
      </button>
      {open ? (
        <>
          <Posts posts={posts ?? []} now={now} />
          {posts && posts.length === 0 ? <p className="fine">{t("talk.empty")}</p> : null}
          <form className="talk-form" onSubmit={onSubmit}>
            <label>
              {t("talk.reply")}
              <textarea name="body" maxLength={500} required placeholder={t("talk.replyPh")} />
            </label>
            <TalkError message={error} />
            <button type="submit" disabled={pending}>{pending ? t("post.posting") : t("talk.reply")}</button>
          </form>
        </>
      ) : null}
    </div>
  )
}

export function TrainBoard({ line, stationId }: { line: string; stationId: string }) {
  const { t } = useI18n()
  const { listThreads, now } = useStore()
  const [threads, setThreads] = useState<ThreadSummary[]>([])

  async function reload() {
    const listed = await listThreads("train", stationId, line, "")
    if (listed) setThreads(listed)
  }

  useEffect(() => {
    void reload()
  }, [line])

  return (
    <section className="sheet wrap wide">
      <p className="crumb">
        {stationId ? <Link href={`/station/${encodeURIComponent(stationId)}`}>{t("train.back")}</Link> : <Link href="/">{t("station.back")}</Link>}
      </p>
      <h1>{t("train.title", { line })}</h1>
      <p className="lede">{t("train.lede")}</p>
      <div className="talk-layout">
        <ThreadComposer scope="train" stationId={stationId} line={line} onPosted={() => { void reload() }} />
        <ThreadList threads={threads} now={now} />
      </div>
    </section>
  )
}

export function MessagesBoard({ to }: { to: string }) {
  const { lang, t } = useI18n()
  const { now, error, listMessages, loadThread, replyThread, openDirect } = useStore()
  const [threads, setThreads] = useState<ThreadSummary[]>([])
  const [openId, setOpenId] = useState("")
  const [posts, setPosts] = useState<ThreadPost[]>([])
  const [pending, setPending] = useState(false)

  async function reload() {
    const listed = await listMessages()
    if (listed) setThreads(listed)
  }

  useEffect(() => {
    void reload()
  }, [])

  async function choose(id: string) {
    const next = await loadThread(id)
    if (!next) return
    setOpenId(id)
    setPosts(next)
  }

  async function onStart(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (pending) return
    const form = event.currentTarget
    const data = new FormData(form)
    setPending(true)
    const id = await openDirect(to, String(data.get("body") ?? ""))
    setPending(false)
    if (!id) return
    form.reset()
    await reload()
    await choose(id)
  }

  async function onReply(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (!openId || pending) return
    const form = event.currentTarget
    const data = new FormData(form)
    setPending(true)
    const ok = await replyThread(openId, String(data.get("body") ?? ""))
    setPending(false)
    if (!ok) return
    form.reset()
    const next = await loadThread(openId)
    if (next) setPosts(next)
    void reload()
  }

  return (
    <section className="sheet wrap wide">
      <p className="crumb"><Link href="/">{t("station.back")}</Link></p>
      <h1>{t("messages.title")}</h1>
      <p className="lede">{t("messages.lede")}</p>
      <div className="message-layout">
        <div className="inbox panel">
          {threads.length === 0 ? <p className="empty">{t("messages.empty")}</p> : (
            <ul className="inbox-list">
              {threads.map((thread) => (
                <li key={thread.id}>
                  <button type="button" aria-pressed={openId === thread.id} onClick={() => { void choose(thread.id) }}>
                    <span>{thread.title || thread.author}</span>
                    <small>{formatAgo(thread.updatedAt, now, lang)}</small>
                  </button>
                </li>
              ))}
            </ul>
          )}
        </div>
        <div className="reading">
          {to ? (
            <form className="talk-form" onSubmit={onStart}>
              <h2>{t("messages.to", { name: to })}</h2>
              <label>
                {t("talk.body")}
                <textarea name="body" maxLength={500} required placeholder={t("talk.bodyPh")} />
              </label>
              <TalkError message={error} />
              <button type="submit" disabled={pending}>{pending ? t("post.posting") : t("messages.send")}</button>
            </form>
          ) : null}
          {openId ? (
            <div className="panel">
              <Posts posts={posts} now={now} />
              <form className="talk-form" onSubmit={onReply}>
                <label>
                  {t("talk.reply")}
                  <textarea name="body" maxLength={500} required placeholder={t("talk.replyPh")} />
                </label>
                <TalkError message={error} />
                <button type="submit" disabled={pending}>{pending ? t("post.posting") : t("talk.reply")}</button>
              </form>
            </div>
          ) : <p className="fine panel">{t("messages.pick")}</p>}
        </div>
      </div>
    </section>
  )
}

export function StationPlaces({ lat, lon }: { lat: number; lon: number }) {
  const { t } = useI18n()
  const [places, setPlaces] = useState<Place[] | null>(null)
  const [down, setDown] = useState(false)

  useEffect(() => {
    let gone = false
    const params = new URLSearchParams({ lat: String(lat), lon: String(lon) })
    setPlaces(null)
    setDown(false)
    fetch(`/api/places?${params}`)
      .then((response) => response.json())
      .then((data: { places?: Place[]; unavailable?: boolean }) => {
        if (gone) return
        setPlaces(Array.isArray(data.places) ? data.places : [])
        setDown(data.unavailable === true)
      })
      .catch(() => {
        if (!gone) setDown(true)
      })
    return () => {
      gone = true
    }
  }, [lat, lon])

  return (
    <section className="places panel">
      <h2>{t("station.places")}</h2>
      {places === null && !down ? <p className="fine">{t("auth.opening")}</p> : null}
      {down ? <p className="fine">{t("station.placesDown")}</p> : null}
      {places && places.length === 0 && !down ? <p className="empty">{t("station.placesEmpty")}</p> : null}
      {places && places.length > 0 ? (
        <ul className="place-list">
          {places.map((place) => (
            <li key={place.id}>
              <span className="place-name">{place.name}</span>
              <span className="pill">{t(`place.${place.kind}`)}</span>
              <span className="place-distance">{t("place.meters", { n: place.meters })}</span>
            </li>
          ))}
        </ul>
      ) : null}
      <p className="fine">{t("station.placesCredit")}</p>
    </section>
  )
}
