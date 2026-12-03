"use client"

import dynamic from "next/dynamic"
import Link from "next/link"
import { useRouter } from "next/navigation"
import { useEffect, useMemo, useRef, useState, type ChangeEvent, type FormEvent } from "react"
import { BERLIN_HBF, SEEDED_STATION_IDS, STATIONS } from "./data.ts"
import type { Route } from "./hash.ts"
import { formatAgo, LangButton, localizeLedger, localizeMessage, useI18n } from "./i18n.tsx"
import {
  RULES,
  STARTING_POINTS,
  countFresh,
  feedForStation,
  filterStations,
  formatClock,
  listStations,
  scoreReport,
  summarizeFeed,
} from "./logic.ts"
import { photoFileError, preparePhotoFile } from "./photos.ts"
import { OFFERS, levelFor, nextLevel } from "./points.ts"
import { useStore } from "./store.tsx"
import { ReportTalk, StationPlaces, StationTalk, TrainBoard, MessagesBoard } from "./talk.tsx"
import { ThemeButton } from "./theme.tsx"
import { KINDS, type PresentedReport, type Reaction, type Station, type StoredReaction } from "./types.ts"

const StationMap = dynamic(
  () => import("./map.tsx").then((mod) => mod.StationMap),
  { ssr: false },
)

function initials(name: string): string {
  const letters = name
    .split(/\s+/)
    .filter(Boolean)
    .slice(0, 2)
    .map((part) => part[0] ?? "")
  return letters.join("").toUpperCase() || "?"
}

function factLine(card: PresentedReport): string {
  const bits: string[] = []
  if (card.line) bits.push(card.line)
  if (card.delayMin != null) bits.push(`+${card.delayMin} min`)
  if (card.platform) bits.push(`Gleis ${card.platform}`)
  return bits.join(" · ")
}

function routeKey(route: Route): string {
  if (route.name === "station") return `station:${route.id}`
  if (route.name === "post") return `post:${route.stationId}`
  if (route.name === "messages") return `messages:${route.to}`
  if (route.name === "train") return `train:${route.line}:${route.stationId}`
  return route.name
}

function euro(cents: number, lang: "en" | "de"): string {
  return new Intl.NumberFormat(lang === "de" ? "de-DE" : "en-GB", {
    style: "currency",
    currency: "EUR",
  }).format(cents / 100)
}

function CornerTools() {
  return (
    <div className="corner-tools">
      <LangButton floating />
      <ThemeButton floating />
    </div>
  )
}

export function App({ route }: { route: Route }) {
  const { toast, clearError, ready, phase, bootError, state } = useStore()
  const { t, lang } = useI18n()
  const key = routeKey(route)

  useEffect(() => {
    let title = "Next Stop"
    if (route.name === "station") {
      const station = STATIONS.find((item) => item.id === route.id)
      title = station ? `${station.name} · Next Stop` : t("footer.unknown")
    } else if (route.name === "post") title = t("post.page")
    else if (route.name === "wallet") title = t("wallet.page")
    else if (route.name === "admin") title = t("admin.page")
    else if (route.name === "messages") title = t("messages.page")
    else if (route.name === "train") title = t("train.page", { line: route.line || "Train" })
    document.title = title
  }, [route, t])

  useEffect(() => {
    clearError()
  }, [key, clearError])

  if (bootError) {
    return (
      <>
        <CornerTools />
        <main id="main" className="sheet wrap">
          <p className="eyebrow">{t("brand.tag")}</p>
          <h1 translate="no">Next Stop</h1>
          <p role="alert">{localizeMessage(lang, bootError)}</p>
        </main>
      </>
    )
  }

  if (!ready) {
    return phase === "auth" ? <AuthScreen /> : (
      <>
        <CornerTools />
        <main id="main" className="sheet wrap">
          <p className="eyebrow">{t("brand.tag")}</p>
          <h1 translate="no">Next Stop</h1>
          <p>{t("auth.opening")}</p>
        </main>
      </>
    )
  }

  if (!state.name) return <UsernameScreen />

  return (
    <>
      <a className="skip" href="#main">{t("nav.skip")}</a>
      <Header route={route} />
      <main id="main">
        {route.name === "home" ? <HomePage /> : null}
        {route.name === "station" ? <StationPage id={route.id} /> : null}
        {route.name === "post" ? <PostPage key={route.stationId || "none"} stationId={route.stationId} /> : null}
        {route.name === "wallet" ? <WalletPage /> : null}
        {route.name === "admin" ? <AdminPage /> : null}
        {route.name === "messages" ? <MessagesBoard to={route.to} /> : null}
        {route.name === "train" ? <TrainBoard line={route.line} stationId={route.stationId} /> : null}
      </main>
      <footer className="wrap colophon">{t("footer")}</footer>
      <div id="toast" role="status" aria-live="polite" hidden={!toast}>{toast}</div>
    </>
  )
}

function Header({ route }: { route: Route }) {
  const { state, signOut } = useStore()
  const { t } = useI18n()
  const board = route.name === "home" || route.name === "station"
  const level = levelFor(state.standing)
  return (
    <header className="canopy">
      <div className="wrap canopy-inner">
        <Link className="brand" href="/">
          <span className="brand-mark" aria-hidden="true" />
          <span>
            <strong translate="no">Next Stop</strong>
            <small>{t("brand.tag")}</small>
          </span>
        </Link>
        <nav>
          <Link href="/" aria-current={board ? "page" : undefined}>{t("nav.board")}</Link>
          <Link href="/post" aria-current={route.name === "post" ? "page" : undefined}>{t("nav.post")}</Link>
          <Link href="/messages" aria-current={route.name === "messages" ? "page" : undefined}>{t("nav.messages")}</Link>
          <Link href="/wallet" aria-current={route.name === "wallet" ? "page" : undefined}>{t("nav.wallet")}</Link>
          {state.role === "admin" ? (
            <Link href="/admin" aria-current={route.name === "admin" ? "page" : undefined}>{t("nav.admin")}</Link>
          ) : null}
        </nav>
        <div className="who">
          <span className="who-name">{state.name}</span>
          <small>{state.role === "admin" ? t("role.admin") : t("role.user")}</small>
          <LangButton />
          <ThemeButton />
          <button type="button" className="ghost" data-action="sign-out" onClick={() => void signOut()}>
            {t("signOut")}
          </button>
        </div>
        <Link className="ticket" id="balance" href="/wallet" data-points={state.points} data-standing={state.standing}>
          <span>{t(`level.${level.id}`)}</span>
          <strong>{state.points}</strong>
        </Link>
      </div>
    </header>
  )
}

function AuthScreen() {
  const { error, signIn, signUp } = useStore()
  const { lang, t } = useI18n()
  const [mode, setMode] = useState<"in" | "up">("up")

  async function onSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const data = new FormData(event.currentTarget)
    const email = String(data.get("email") ?? "")
    const password = String(data.get("password") ?? "")
    if (mode === "up") {
      await signUp(email, password, String(data.get("username") ?? ""))
      return
    }
    await signIn(email, password)
  }

  return (
    <>
      <CornerTools />
      <main id="main" className="sheet wrap auth-card">
        <p className="eyebrow">{t("brand.tag")}</p>
        <h1>{mode === "up" ? t("auth.create") : t("auth.signIn")}</h1>
        <p className="lede">
          {mode === "up" ? t("auth.ledeUp", { n: STARTING_POINTS }) : t("auth.ledeIn")}
        </p>
        <form id="auth-form" className="form-grid" onSubmit={onSubmit}>
          <label>
            {t("auth.email")}
            <input id="email" name="email" type="email" autoComplete="email" spellCheck={false} required />
          </label>
          <label>
            {t("auth.password")}
            <input id="password" name="password" type="password" autoComplete={mode === "up" ? "new-password" : "current-password"} required />
          </label>
          {mode === "up" ? (
            <label>
              {t("auth.username")}
              <input id="username" name="username" autoComplete="username" spellCheck={false} maxLength={20} required />
            </label>
          ) : null}
          {error ? <p id="form-error" role="alert">{localizeMessage(lang, error)}</p> : null}
          <button type="submit">{mode === "up" ? t("auth.submitUp") : t("auth.submitIn")}</button>
        </form>
        {mode === "up" ? (
          <button type="button" className="secondary" data-action="show-sign-in" onClick={() => setMode("in")}>
            {t("auth.have")}
          </button>
        ) : (
          <button type="button" className="secondary" data-action="show-sign-up" onClick={() => setMode("up")}>
            {t("auth.need")}
          </button>
        )}
      </main>
    </>
  )
}

function UsernameScreen() {
  const { error, saveName, signOut } = useStore()
  const { lang, t } = useI18n()

  async function onSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const data = new FormData(event.currentTarget)
    await saveName(String(data.get("username") ?? ""))
  }

  return (
    <>
      <CornerTools />
      <main id="main" className="sheet wrap auth-card">
        <p className="eyebrow">{t("brand.tag")}</p>
        <h1>{t("username.title")}</h1>
        <p className="lede">{t("username.lede")}</p>
        <form id="username-form" className="form-grid" onSubmit={onSubmit}>
          <label>
            {t("auth.username")}
            <input id="username" name="username" autoComplete="username" spellCheck={false} maxLength={20} required />
          </label>
          {error ? <p role="alert">{localizeMessage(lang, error)}</p> : null}
          <button type="submit">{t("username.save")}</button>
        </form>
        <button type="button" className="secondary" data-action="sign-out" onClick={() => void signOut()}>
          {t("signOut")}
        </button>
      </main>
    </>
  )
}

function HomePage() {
  const { feed, now } = useStore()
  const { lang, t } = useI18n()
  const [query, setQuery] = useState("")
  const narrowed = query.trim().length > 0
  const listed = useMemo(
    () => listStations(STATIONS, { query, pinned: SEEDED_STATION_IDS }),
    [query],
  )
  const mapped = useMemo(
    () => (narrowed ? filterStations(STATIONS, { query }) : STATIONS),
    [narrowed, query],
  )

  return (
    <div className="wrap">
      <div className="intro">
        <div>
          <h1>{t("home.title")}</h1>
          <p className="lede">{t("home.lede")}</p>
        </div>
        <p className="stats">{t("home.stats", { n: countFresh(feed, now) })}</p>
      </div>
      <div className="home-grid">
        <div className="board-wrap">
          <StationMap stations={mapped} openKey="" fit={narrowed} />
          <p className="fine">{t("home.fine", { n: STATIONS.length.toLocaleString(lang === "de" ? "de-DE" : "en-GB") })}</p>
        </div>
        <div className="list-panel">
          <div className="list-tools">
            <label className="search-label">
              <span className="sr">{t("home.search")}</span>
              <input
                id="search"
                type="search"
                autoComplete="off"
                spellCheck={false}
                enterKeyHint="search"
                placeholder={t("home.searchPh")}
                onInput={(event) => setQuery(event.currentTarget.value)}
              />
            </label>
            <p className="list-hint">
              {narrowed
                ? t("home.onMap", { n: mapped.length.toLocaleString(lang === "de" ? "de-DE" : "en-GB") })
                : t("home.mapHint", { n: STATIONS.length.toLocaleString(lang === "de" ? "de-DE" : "en-GB") })}
            </p>
          </div>
          {listed.length === 0 ? (
            <p className="empty">{t("home.emptySearch")}</p>
          ) : listed.map((station) => {
            const summary = summarizeFeed(station.id, feed, { unlocks: {} } as never, now)
            return (
              <Link key={station.id} className="station-row" href={`/station/${station.id}`} data-station={station.id}>
                <span className="row-main">
                  <span className="pip train">{station.code || "—"}</span>
                  <span className="name">{station.name}</span>
                </span>
                <span className="meta">
                  {station.city}
                  {summary.newestAt ? ` · ${formatAgo(summary.newestAt, now, lang)}` : ""}
                </span>
                <span className="status">{t("home.reports", { n: summary.total })}</span>
              </Link>
            )
          })}
        </div>
      </div>
      <ol className="steps">
        <li>
          <b>{t("home.step1.title")}</b>
          <span>{t("home.step1.body")}</span>
        </li>
        <li>
          <b>{t("home.step2.title")}</b>
          <span>{t("home.step2.body", { base: RULES.basePoints, max: RULES.maxPoints })}</span>
        </li>
        <li>
          <b>{t("home.step3.title")}</b>
          <span>{t("home.step3.body")}</span>
        </li>
      </ol>
    </div>
  )
}

function StationPage({ id }: { id: string }) {
  const station = STATIONS.find((item) => item.id === id)
  if (!station) return <UnknownStation />
  return <StationBoard stationId={station.id} />
}

function UnknownStation() {
  const { t } = useI18n()
  return (
    <section className="sheet wrap">
      <p className="crumb"><Link href="/">{t("station.back")}</Link></p>
      <h1>{t("station.unknown")}</h1>
      <p>{t("station.unknownBody")}</p>
      <p><Link className="button" href="/">{t("station.backButton")}</Link></p>
    </section>
  )
}

function StationBoard({ stationId }: { stationId: string }) {
  const station = STATIONS.find((item) => item.id === stationId)
  const { state, feed, now, error, respond } = useStore()
  const { lang, t } = useI18n()
  if (!station) return <UnknownStation />

  const cards = feedForStation(station.id, feed)
  const lines = [...new Set(cards.map((card) => card.line.trim()).filter((line) => line.length >= 2))]

  return (
    <section className="sheet wrap wide station-sheet">
      <div className="station-head">
        <div>
          <p className="crumb"><Link href="/">{t("station.back")}</Link></p>
          <p className="code">{station.code}</p>
          <h1>{station.name}</h1>
          <p className="meta">{station.city}</p>
        </div>
        <Link className="button" href={`/post?station=${station.id}`}>{t("station.post")}</Link>
      </div>
      {error ? <p role="alert">{localizeMessage(lang, error)}</p> : null}
      <div className="station-layout">
        <div id="feed" className="feed">
          {cards.length === 0 ? <p className="empty">{t("station.empty")}</p> : null}
          {cards.map((card) => (
            <FeedCard
              key={card.id}
              card={card}
              now={now}
              reaction={state.actions[card.id]}
              onReact={(reaction) => { void respond(card.id, reaction) }}
            />
          ))}
        </div>
        <aside className="station-side">
          <StationPlaces lat={station.lat} lon={station.lon} />
          {lines.length > 0 ? (
            <section className="train-links panel">
              <h2>{t("station.trains")}</h2>
              <div className="filters">
                {lines.map((line) => (
                  <Link key={line} href={`/train?line=${encodeURIComponent(line)}&station=${encodeURIComponent(station.id)}`} aria-label={t("station.trainLink", { line })}>
                    {line}
                  </Link>
                ))}
              </div>
            </section>
          ) : null}
        </aside>
      </div>
      <StationTalk stationId={station.id} />
    </section>
  )
}

function voteCopy(reaction: StoredReaction | undefined, t: (key: string) => string): string | null {
  if (reaction === "useful") return t("vote.youUseful")
  if (reaction === "misleading") return t("vote.youMisleading")
  if (reaction === "confirm") return t("vote.youConfirm")
  if (reaction === "resolve") return t("vote.youResolve")
  return null
}

function FeedCard({
  card,
  now,
  reaction,
  onReact,
}: {
  card: PresentedReport
  now: number
  reaction: StoredReaction | undefined
  onReact: (reaction: Reaction) => void
}) {
  const { lang, t } = useI18n()
  const facts = card.locked ? "" : factLine(card)
  const voted = voteCopy(reaction, t)
  return (
    <article
      className={`card${card.own ? " own" : ""}${reaction === "misleading" || reaction === "resolve" ? " resolved" : ""}`}
      data-locked={card.locked ? "true" : "false"}
      data-own={card.own ? "true" : "false"}
      data-sample={card.sample ? "true" : "false"}
    >
      <header>
        <span className="avatar" aria-hidden="true">{initials(card.author)}</span>
        <span className="author">{card.author}</span>
        {card.kind ? <span className={`pill kind-${card.kind}`}>{t(`kind.${card.kind}`)}</span> : null}
        {card.sample ? <span className="pill">{t("card.sample")}</span> : null}
        {card.own ? <span className="pill own">{t("card.yours")}</span> : null}
        <time dateTime={new Date(card.createdAt).toISOString()}>{formatAgo(card.createdAt, now, lang)}</time>
      </header>
      {card.locked ? (
        <p className="lock-note">{t("card.photoUnavailable")}</p>
      ) : (
        <>
          <ReportPhotos urls={card.photoUrls} count={card.photoCount} />
          {facts ? <p className="facts">{facts}</p> : null}
          <p className="body">{card.text}</p>
          <footer className="card-foot">
            <p className="fine">{t("vote.counts", { useful: card.usefulCount, misleading: card.misleadingCount })}</p>
            <div className="card-actions">
              {card.own ? null : voted ? (
                <p className="response">{voted}</p>
              ) : (
                <div className="actions">
                  <button type="button" data-action="react" data-reaction="useful" onClick={() => onReact("useful")}>
                    {t("vote.useful")} · +1
                  </button>
                  <button type="button" className="secondary" data-action="react" data-reaction="misleading" onClick={() => onReact("misleading")}>
                    {t("vote.misleading")}
                  </button>
                </div>
              )}
              {!card.own && !card.sample ? (
                <Link className="quiet-link" href={`/messages?to=${encodeURIComponent(card.author)}`}>{t("card.message")} {card.author}</Link>
              ) : null}
            </div>
            <ReportTalk reportId={card.id} />
          </footer>
        </>
      )}
    </article>
  )
}

function ReportPhotos({ urls, count }: { urls: string[]; count: number }) {
  const { t } = useI18n()
  const [open, setOpen] = useState<number | null>(null)
  const dialog = useRef<HTMLDialogElement>(null)

  useEffect(() => {
    const node = dialog.current
    if (!node) return
    if (open == null) {
      if (node.open) node.close()
      return
    }
    if (!node.open) node.showModal()
  }, [open])

  if (count === 0) return null
  if (urls.length === 0) return <p className="photo-hidden">{t("card.photoUnavailable")}</p>

  return (
    <>
      <div className={`photo-grid count-${Math.min(urls.length, 4)}`}>
        {urls.map((url, index) => (
          <button key={url} type="button" className="photo-tile" onClick={() => setOpen(index)}>
            <img src={url} width={1600} height={1200} loading="lazy" alt={t("card.photo", { n: index + 1, total: urls.length })} />
          </button>
        ))}
      </div>
      <dialog
        ref={dialog}
        className="photo-dialog"
        onClose={() => setOpen(null)}
        onClick={(event) => {
          if (event.target === dialog.current) dialog.current?.close()
        }}
      >
        {open != null && urls[open] ? (
          <img src={urls[open]} width={1600} height={1200} alt={t("card.photo", { n: open + 1, total: urls.length })} />
        ) : null}
        <form method="dialog">
          <button type="submit" className="secondary">{t("card.close")}</button>
        </form>
      </dialog>
    </>
  )
}

function PhotoPreviews({ photos, onRemove }: { photos: File[]; onRemove: (index: number) => void }) {
  const { t } = useI18n()
  const urls = useMemo(() => photos.map((file) => URL.createObjectURL(file)), [photos])
  useEffect(() => () => {
    for (const url of urls) URL.revokeObjectURL(url)
  }, [urls])
  if (photos.length === 0) return null
  return (
    <div className={`photo-grid count-${Math.min(photos.length, 4)}`}>
      {photos.map((file, index) => (
        <figure key={`${file.name}-${file.lastModified}-${index}`} className="photo-preview">
          <img src={urls[index]} width={1600} height={1200} alt="" />
          <button type="button" className="secondary" aria-label={t("card.remove", { n: index + 1 })} onClick={() => onRemove(index)}>
            {t("card.close")}
          </button>
        </figure>
      ))}
    </div>
  )
}

function StationPicker({ defaultId }: { defaultId: string }) {
  const initial = STATIONS.find((station) => station.id === defaultId)
  const hidden = useRef<HTMLInputElement>(null)
  const [text, setText] = useState(initial?.name ?? "")
  const [open, setOpen] = useState(false)
  const matches = text.trim()
    ? filterStations(STATIONS, { query: text })
        .sort((a, b) => b.weight - a.weight || a.name.localeCompare(b.name, "de"))
        .slice(0, 8)
    : []

  function choose(station: Station) {
    if (hidden.current) hidden.current.value = station.id
    setText(station.name)
    setOpen(false)
  }

  return (
    <div className="station-picker">
      <input
        id="station-query"
        type="search"
        value={text}
        autoComplete="off"
        spellCheck={false}
        placeholder="Berlin Hauptbahnhof"
        onChange={(event) => {
          setText(event.currentTarget.value)
          setOpen(true)
          if (hidden.current) hidden.current.value = ""
        }}
        onFocus={() => setOpen(true)}
      />
      <input id="station" name="station" type="hidden" ref={hidden} defaultValue={defaultId} />
      {open && matches.length > 0 ? (
        <ul className="suggestions" role="listbox">
          {matches.map((station) => (
            <li key={station.id}>
              <button type="button" onClick={() => choose(station)}>
                <strong>{station.name}</strong>
                <small>{station.city}{station.code ? ` · ${station.code}` : ""}</small>
              </button>
            </li>
          ))}
        </ul>
      ) : null}
    </div>
  )
}

function PostPage({ stationId }: { stationId: string }) {
  const router = useRouter()
  const { state, error, postReport } = useStore()
  const { lang, t } = useI18n()
  const known = STATIONS.some((station) => station.id === stationId)
  const selected = known ? stationId : BERLIN_HBF
  const [preview, setPreview] = useState(RULES.basePoints)
  const [photos, setPhotos] = useState<File[]>([])
  const [photoNote, setPhotoNote] = useState("")
  const [pending, setPending] = useState(false)
  const [checking, setChecking] = useState(false)
  const [blurFaces, setBlurFaces] = useState(true)
  const [blurAsk, setBlurAsk] = useState(false)

  async function onSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (pending || checking) return
    const data = new FormData(event.currentTarget)
    const nextStation = String(data.get("station") ?? "")
    setPending(true)
    const ok = await postReport({
      name: state.name,
      stationId: nextStation,
      kind: String(data.get("kind") ?? ""),
      line: String(data.get("line") ?? ""),
      delayMin: String(data.get("delay") ?? ""),
      platform: String(data.get("platform") ?? ""),
      note: String(data.get("note") ?? ""),
      photos,
    })
    setPending(false)
    if (ok) router.push(`/station/${encodeURIComponent(nextStation)}`)
  }

  async function onPhotos(event: ChangeEvent<HTMLInputElement>) {
    const picked = [...event.target.files ?? []]
    event.target.value = ""
    const next = [...photos]
    const accepted: File[] = []
    let problem = ""
    setChecking(true)
    setPhotoNote("")
    try {
      for (const file of picked) {
        if (next.length + accepted.length >= RULES.maxPhotos) {
          problem = `Add up to ${RULES.maxPhotos} photos.`
          break
        }
        const fileProblem = photoFileError(file)
        if (fileProblem) {
          problem = fileProblem
          continue
        }
        try {
          accepted.push(await preparePhotoFile(file, { blur: blurFaces }))
        } catch (caught) {
          problem = caught instanceof Error ? caught.message : "This photo could not be checked for faces. It was not added."
        }
      }
    } finally {
      setChecking(false)
    }
    setPhotos([...next, ...accepted])
    setPhotoNote(problem)
  }

  function onInput(event: FormEvent<HTMLFormElement>) {
    const data = new FormData(event.currentTarget)
    setPreview(scoreReport({
      line: String(data.get("line") ?? ""),
      delayMin: String(data.get("delay") ?? ""),
      platform: String(data.get("platform") ?? ""),
    }).points)
  }

  const busyLabel = checking ? (blurFaces ? t("post.blurWorking") : t("post.preparing")) : pending ? t("post.posting") : t("post.submit")

  return (
    <section className="sheet wrap">
      <p className="crumb"><Link href="/">{t("station.back")}</Link></p>
      <h1>{t("post.title")}</h1>
      <p className="lede">
        {t("post.lede", {
          min: RULES.minNote,
          base: RULES.basePoints,
          max: RULES.maxPoints,
          photos: RULES.maxPhotos,
          name: state.name,
        })}
      </p>
      <form id="composer" className="form-grid two" onSubmit={onSubmit} onInput={onInput}>
        <label>
          {t("post.station")}
          <StationPicker defaultId={selected} />
        </label>
        <label>
          {t("post.saw")}
          <select id="kind" name="kind" defaultValue="delay">
            {KINDS.map((kind) => (
              <option key={kind.id} value={kind.id}>{t(`kind.${kind.id}`)}</option>
            ))}
          </select>
        </label>
        <label>
          {t("post.line")}
          <input id="line" name="line" defaultValue="" maxLength={24} autoComplete="off" spellCheck={false} placeholder="ICE 100" />
        </label>
        <label>
          {t("post.delay")}
          <input id="delay" name="delay" defaultValue="" inputMode="numeric" placeholder="0" />
        </label>
        <label>
          {t("post.platform")}
          <input id="platform" name="platform" defaultValue="" maxLength={12} autoComplete="off" spellCheck={false} placeholder="12" />
        </label>
        <label className="span-2">
          {t("post.note")}
          <textarea id="note" name="note" defaultValue="" maxLength={RULES.maxNote} />
        </label>
        <div className="span-2 photo-field">
          <label htmlFor="photos">{t("post.photos")}</label>
          <p className="fine">{t("post.photosFine", { n: RULES.maxPhotos })}</p>
          <label className="check">
            <input
              id="blur-faces"
              type="checkbox"
              checked={blurFaces}
              onChange={(event) => {
                if (event.target.checked) {
                  setBlurFaces(true)
                  setBlurAsk(false)
                  return
                }
                setBlurAsk(true)
              }}
            />
            {t("post.blur")}
          </label>
          {blurAsk ? (
            <div className="notice">
              <p>{t("post.blurAsk")}</p>
              <p className="fine">{t("post.blurAskBody")}</p>
              <div className="actions">
                <button type="button" data-action="confirm-blur-off" onClick={() => { setBlurFaces(false); setBlurAsk(false) }}>
                  {t("post.blurYes")}
                </button>
                <button type="button" className="secondary" data-action="keep-blur" onClick={() => setBlurAsk(false)}>
                  {t("post.blurNo")}
                </button>
              </div>
            </div>
          ) : null}
          {!blurFaces ? <p className="form-note">{t("post.visible")}</p> : null}
          <input
            id="photos"
            name="photos"
            type="file"
            accept="image/jpeg,image/png,image/webp,image/gif"
            multiple
            disabled={checking || pending}
            onChange={(event) => { void onPhotos(event) }}
          />
          <PhotoPreviews photos={photos} onRemove={(index) => {
            setPhotos(photos.filter((_, item) => item !== index))
            setPhotoNote("")
          }} />
          {checking ? <p className="form-note" role="status">{blurFaces ? t("post.blurWorking") : t("post.preparing")}</p> : null}
          {photoNote ? <p className="form-note" role="status">{localizeMessage(lang, photoNote)}</p> : null}
        </div>
        <p id="earn-preview" className="span-2">{t("post.earn", { n: preview })}</p>
        {error ? <p id="form-error" className="span-2" role="alert">{localizeMessage(lang, error)}</p> : null}
        <div className="span-2">
          <button type="submit" disabled={pending || checking}>{busyLabel}</button>
        </div>
      </form>
    </section>
  )
}

function OfferGroup({ where }: { where: "station" | "train" }) {
  const { state, redeem } = useStore()
  const { lang, t } = useI18n()
  const [pending, setPending] = useState("")
  const offers = OFFERS.filter((offer) => offer.where === where)

  return (
    <>
      <h2>{where === "station" ? t("wallet.stationOffers") : t("wallet.trainOffers")}</h2>
      <ul className="offer-grid">
        {offers.map((offer) => (
          <li key={offer.id}>
            <span>
              {t(`offer.${offer.id}`)}
              <small>{t("offer.worth", { cents: euro(offer.cents, lang), points: offer.points })}</small>
            </span>
            {pending === offer.id ? (
              <span className="actions">
                <button
                  type="button"
                  data-action="spend"
                  data-offer={offer.id}
                  onClick={() => {
                    void redeem(offer.id).then((ok) => {
                      if (ok) setPending("")
                    })
                  }}
                >
                  {t("wallet.confirm", { n: offer.points })}
                </button>
                <button type="button" className="secondary" data-action="cancel-spend" onClick={() => setPending("")}>
                  {t("wallet.cancel")}
                </button>
              </span>
            ) : (
              <button
                type="button"
                data-action="ask-spend"
                data-offer={offer.id}
                disabled={state.points < offer.points}
                onClick={() => setPending(offer.id)}
              >
                {t("wallet.spend", { n: offer.points })}
              </button>
            )}
          </li>
        ))}
      </ul>
    </>
  )
}

function WalletPage() {
  const { state, error, saveName, reset } = useStore()
  const { lang, t } = useI18n()
  const [confirming, setConfirming] = useState(false)
  const level = levelFor(state.standing)
  const upcoming = nextLevel(state.standing)

  async function onSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const data = new FormData(event.currentTarget)
    await saveName(String(data.get("name") ?? ""))
  }

  return (
    <section className="sheet wrap">
      <p className="crumb"><Link href="/">{t("station.back")}</Link></p>
      <h1>{t("wallet.title")}</h1>
      <div className="wallet-hero">
        <p className="balance-hero" data-points={state.points}>{state.points}</p>
        <div>
          <p className="lede">
            {upcoming
              ? t("level.next", {
                  name: t(`level.${level.id}`),
                  left: upcoming.min - state.standing,
                  next: t(`level.${upcoming.id}`),
                })
              : t("level.top", { name: t(`level.${level.id}`) })}
          </p>
          <p className="lede">{t("wallet.lede", { who: state.email || state.name, n: STARTING_POINTS })}</p>
        </div>
      </div>
      <OfferGroup where="station" />
      <OfferGroup where="train" />
      <p className="fine">{t("wallet.codeNote")}</p>
      <h2>{t("wallet.vouchers")}</h2>
      {state.vouchers.length === 0 ? <p className="empty">{t("wallet.noVouchers")}</p> : (
        <ul className="voucher-list">
          {state.vouchers.map((voucher) => (
            <li key={voucher.id}>
              <span>{t(`offer.${voucher.offerId}`)}</span>
              <span><code>{voucher.code}</code>{voucher.at ? ` · ${formatClock(voucher.at, lang === "de" ? "de-DE" : "en-GB")}` : ""}</span>
            </li>
          ))}
        </ul>
      )}
      <h2>{t("wallet.ledger")}</h2>
      <ul id="ledger" className="ledger">
        {state.ledger.length === 0 ? <li>{t("wallet.ledgerEmpty")}</li> : state.ledger.map((entry) => {
          const shown = localizeLedger(lang, entry.reason, entry.detail)
          return (
            <li key={entry.id}>
              <span>
                {shown.reason}
                <small>
                  {entry.at ? formatClock(entry.at, lang === "de" ? "de-DE" : "en-GB") : ""}
                  {shown.detail ? ` · ${shown.detail}` : ""}
                </small>
              </span>
              <span className={entry.delta >= 0 ? "delta plus" : "delta minus"}>
                {entry.delta >= 0 ? `+${entry.delta}` : String(entry.delta)}
              </span>
            </li>
          )
        })}
      </ul>
      {error ? <p role="alert">{localizeMessage(lang, error)}</p> : null}
      <section className="account-block">
      <h2>{t("wallet.resetTitle")}</h2>
      <form className="name-form" onSubmit={onSubmit}>
        <label>
          {t("wallet.username")}
          <input id="display-name" name="name" defaultValue={state.name} maxLength={20} autoComplete="username" spellCheck={false} />
        </label>
        <button type="submit">{t("wallet.save")}</button>
      </form>
      {confirming ? (
        <div className="actions">
          <button type="button" data-action="do-reset" onClick={() => {
            void reset().then((ok) => {
              if (ok) setConfirming(false)
            })
          }}>
            {t("wallet.resetDo")}
          </button>
          <button type="button" className="secondary" data-action="cancel-reset" onClick={() => setConfirming(false)}>
            {t("wallet.resetCancel")}
          </button>
        </div>
      ) : (
        <button type="button" className="secondary" data-action="ask-reset" onClick={() => setConfirming(true)}>
          {t("wallet.reset")}
        </button>
      )}
      </section>
    </section>
  )
}

function AdminPage() {
  const { state, accounts, error, loadAccounts, setRole } = useStore()
  const { lang, t } = useI18n()

  useEffect(() => {
    if (state.role === "admin") void loadAccounts()
  }, [state.role, loadAccounts])

  if (state.role !== "admin") {
    return (
      <section className="sheet wrap">
        <p className="crumb"><Link href="/">{t("station.back")}</Link></p>
        <h1>{t("admin.only")}</h1>
        <p>{t("admin.onlyBody")}</p>
      </section>
    )
  }

  return (
    <section className="sheet wrap">
      <p className="crumb"><Link href="/">{t("station.back")}</Link></p>
      <h1>{t("admin.title")}</h1>
      <p className="lede">{t("admin.lede")}</p>
      {error ? <p role="alert">{localizeMessage(lang, error)}</p> : null}
      <ul id="accounts" className="ledger">
        {accounts.length === 0 ? <li>{t("admin.none")}</li> : accounts.map((account) => (
          <li key={account.id}>
            <span>
              {account.username || t("admin.noName")}
              <small>
                {t("admin.meta", {
                  email: account.email || t("admin.noEmail"),
                  points: account.points,
                  level: t(`level.${levelFor(account.standing).id}`),
                  role: account.role,
                })}
              </small>
            </span>
            {account.role === "admin" ? (
              <button type="button" className="secondary" data-action="set-role" data-role="user" data-user={account.id} onClick={() => void setRole(account.id, "user")}>
                {t("admin.makeUser")}
              </button>
            ) : (
              <button type="button" data-action="set-role" data-role="admin" data-user={account.id} onClick={() => void setRole(account.id, "admin")}>
                {t("admin.makeAdmin")}
              </button>
            )}
          </li>
        ))}
      </ul>
    </section>
  )
}
