"use client"

import dynamic from "next/dynamic"
import Link from "next/link"
import { useRouter } from "next/navigation"
import { useEffect, useMemo, useRef, useState, type ChangeEvent, type FormEvent } from "react"
import { BERLIN_HBF, SEEDED_STATION_IDS, STATIONS } from "./data.ts"
import type { Route } from "./hash.ts"
import {
  RULES,
  STARTING_POINTS,
  UNLOCK_MINUTES,
  activeUnlocks,
  countFresh,
  feedForStation,
  filterStations,
  formatClock,
  kindById,
  listStations,
  relativeTime,
  scoreReport,
  summarizeFeed,
} from "./logic.ts"
import { photoFileError, preparePhotoFile } from "./photos.ts"
import { useStore } from "./store.tsx"
import { ThemeButton } from "./theme.tsx"
import { KINDS, type PresentedReport, type Reaction, type Station, type StationFilter } from "./types.ts"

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
  return route.name
}

function pageTitle(route: Route): string {
  if (route.name === "station") {
    const station = STATIONS.find((item) => item.id === route.id)
    return station ? `${station.name} · Next Stop` : "Unknown station · Next Stop"
  }
  if (route.name === "post") return "Post a report · Next Stop"
  if (route.name === "wallet") return "Your account · Next Stop"
  if (route.name === "admin") return "Accounts · Next Stop"
  return "Next Stop"
}

export function App({ route }: { route: Route }) {
  const { toast, clearError, ready, phase, bootError, state } = useStore()
  const key = routeKey(route)

  useEffect(() => {
    document.title = pageTitle(route)
  }, [route])

  useEffect(() => {
    clearError()
  }, [key, clearError])

  if (bootError) {
    return (
      <>
        <ThemeButton floating />
        <main id="main" className="sheet wrap">
          <p className="eyebrow">Trains in Germany</p>
          <h1>Next Stop</h1>
          <p role="alert">{bootError}</p>
        </main>
      </>
    )
  }

  if (!ready) {
    return phase === "auth" ? <AuthScreen /> : (
      <>
        <ThemeButton floating />
        <main id="main" className="sheet wrap">
          <p className="eyebrow">Trains in Germany</p>
          <h1>Next Stop</h1>
          <p>Opening the board…</p>
        </main>
      </>
    )
  }

  if (!state.name) return <UsernameScreen />

  return (
    <>
      <a className="skip" href="#main">Skip to content</a>
      <Header route={route} />
      <main id="main">
        {route.name === "home" ? <HomePage /> : null}
        {route.name === "station" ? <StationPage id={route.id} /> : null}
        {route.name === "post" ? <PostPage key={route.stationId || "none"} stationId={route.stationId} /> : null}
        {route.name === "wallet" ? <WalletPage /> : null}
        {route.name === "admin" ? <AdminPage /> : null}
      </main>
      <footer className="wrap colophon">
        Sample notes are fiction, not live departures. Reports you post are shared.
        Points and open stations stay with your account. This board lists trains only.
      </footer>
      <div id="toast" role="status" hidden={!toast}>{toast}</div>
    </>
  )
}

function Header({ route }: { route: Route }) {
  const { state, signOut } = useStore()
  const board = route.name === "home" || route.name === "station"
  return (
    <header className="canopy">
      <div className="wrap canopy-inner">
        <Link className="brand" href="/">
          <span className="brand-mark" aria-hidden="true" />
          <span>
            <strong>Next Stop</strong>
            <small>Trains in Germany</small>
          </span>
        </Link>
        <nav>
          <Link href="/" aria-current={board ? "page" : undefined}>Board</Link>
          <Link href="/post" aria-current={route.name === "post" ? "page" : undefined}>Post</Link>
          <Link href="/wallet" aria-current={route.name === "wallet" ? "page" : undefined}>Wallet</Link>
          {state.role === "admin" ? (
            <Link href="/admin" aria-current={route.name === "admin" ? "page" : undefined}>Admin</Link>
          ) : null}
        </nav>
        <div className="who">
          <span>{state.name}</span>
          <small>{state.role === "admin" ? "Admin" : "User"}</small>
          <ThemeButton />
          <button type="button" className="ghost" data-action="sign-out" onClick={() => void signOut()}>
            Sign out
          </button>
        </div>
        <Link className="ticket" id="balance" href="/wallet" data-points={state.points}>
          <span>Points</span>
          <strong>{state.points}</strong>
        </Link>
      </div>
    </header>
  )
}

function AuthScreen() {
  const { error, signIn, signUp } = useStore()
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
      <ThemeButton floating />
      <main id="main" className="sheet wrap auth-card">
      <p className="eyebrow">Trains in Germany</p>
      <h1>{mode === "up" ? "Create an account" : "Sign in"}</h1>
      <p className="lede">
        {mode === "up"
          ? `A new account starts with ${STARTING_POINTS} points. The first account is the admin.`
          : "Use the email and password for your account."}
      </p>
      <form id="auth-form" className="form-grid" onSubmit={onSubmit}>
        <label>
          Email
          <input id="email" name="email" type="email" autoComplete="email" required />
        </label>
        <label>
          Password
          <input id="password" name="password" type="password" autoComplete={mode === "up" ? "new-password" : "current-password"} required />
        </label>
        {mode === "up" ? (
          <label>
            Username
            <input id="username" name="username" autoComplete="username" maxLength={20} required />
          </label>
        ) : null}
        {error ? <p id="form-error" role="alert">{error}</p> : null}
        <button type="submit">{mode === "up" ? "Create account" : "Sign in"}</button>
      </form>
      {mode === "up" ? (
        <button type="button" className="secondary" data-action="show-sign-in" onClick={() => setMode("in")}>
          I already have an account
        </button>
      ) : (
        <button type="button" className="secondary" data-action="show-sign-up" onClick={() => setMode("up")}>
          Create an account
        </button>
      )}
      </main>
    </>
  )
}

function UsernameScreen() {
  const { error, saveName, signOut } = useStore()

  async function onSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const data = new FormData(event.currentTarget)
    await saveName(String(data.get("username") ?? ""))
  }

  return (
    <>
      <ThemeButton floating />
      <main id="main" className="sheet wrap auth-card">
      <p className="eyebrow">Trains in Germany</p>
      <h1>Choose a username</h1>
      <p className="lede">This name appears on the reports you post. Use 3 to 20 letters, numbers, or underscores.</p>
      <form id="username-form" className="form-grid" onSubmit={onSubmit}>
        <label>
          Username
          <input id="username" name="username" autoComplete="username" maxLength={20} required />
        </label>
        {error ? <p role="alert">{error}</p> : null}
        <button type="submit">Save username</button>
      </form>
      <button type="button" className="secondary" data-action="sign-out" onClick={() => void signOut()}>
        Sign out
      </button>
      </main>
    </>
  )
}

function HomePage() {
  const { state, feed, now } = useStore()
  const [query, setQuery] = useState("")
  const [filter, setFilter] = useState<StationFilter>("all")
  const openKey = Object.entries(state.unlocks)
    .filter((entry): entry is [string, number] => typeof entry[1] === "number" && entry[1] > now)
    .map(([id]) => id)
    .sort()
    .join(",")
  const narrowed = query.trim().length > 0 || filter === "open"
  const listed = useMemo(
    () => listStations(STATIONS, {
      query,
      filter,
      isOpen: (id) => openKey.split(",").includes(id),
      pinned: SEEDED_STATION_IDS,
    }),
    [query, filter, openKey],
  )
  const mapped = useMemo(
    () => (narrowed
      ? filterStations(STATIONS, {
          query,
          filter,
          isOpen: (id) => openKey.split(",").includes(id),
        })
      : STATIONS),
    [narrowed, query, filter, openKey],
  )
  const openCount = activeUnlocks(state, now).length

  return (
    <div className="wrap">
      <div className="intro">
        <div>
          <p className="eyebrow">Trains in Germany</p>
          <h1>See what changed at the station.</h1>
          <p className="lede">
            People on the train post delays, platforms, and crowds. A report earns points.
            Points open that station's recent notes for {UNLOCK_MINUTES} minutes.
          </p>
        </div>
      </div>
      <ol className="steps">
        <li>
          <b>Open a station</b>
          <span>Spend {RULES.unlockCost} points to read its reports for {UNLOCK_MINUTES} minutes.</span>
        </li>
        <li>
          <b>Post what you saw</b>
          <span>A report earns {RULES.basePoints} points, {RULES.maxPoints} with a line and a gleis or a delay.</span>
        </li>
        <li>
          <b>Spend them here</b>
          <span>One full report is enough to open one station.</span>
        </li>
      </ol>
      <p className="stats">
        {countFresh(feed, now)} reports in the last 90 minutes · {openCount} open on this browser
      </p>
      <div className="home-grid">
        <div className="board-wrap">
          <StationMap stations={mapped} openKey={openKey} fit={narrowed} />
          <p className="fine">
            {STATIONS.length.toLocaleString("en-GB")} stations from Deutsche Bahn open data.
            The green ring is a station you have open.
          </p>
        </div>
        <div className="list-panel">
          <div className="list-tools">
            <label className="search-label">
              <span className="sr">Search stations</span>
              <input
                id="search"
                type="search"
                placeholder="Search a station, city, or code"
                onInput={(event) => setQuery(event.currentTarget.value)}
              />
            </label>
            <div className="filters">
              <button type="button" data-filter="all" aria-pressed={filter === "all"} onClick={() => setFilter("all")}>
                All
              </button>
              <button type="button" data-filter="open" aria-pressed={filter === "open"} onClick={() => setFilter("open")}>
                Open
              </button>
            </div>
          </div>
          <p className="list-hint">
            {narrowed
              ? `${mapped.length.toLocaleString("en-GB")} on the map`
              : `${STATIONS.length.toLocaleString("en-GB")} stations on the map. Search to find any stop.`}
          </p>
          {listed.length === 0 ? (
            <p className="empty">
              {filter === "open" && !query.trim()
                ? "No stations are open on this browser yet."
                : "No stations match that search."}
            </p>
          ) : listed.map((station) => {
            const summary = summarizeFeed(station.id, feed, state, now)
            return (
              <Link key={station.id} className="station-row" href={`/station/${station.id}`} data-station={station.id}>
                <span className="row-main">
                  <span className="pip train">{station.code || "—"}</span>
                  <span className="name">{station.name}</span>
                </span>
                <span className="meta">
                  {station.city}
                  {summary.newestAt ? ` · ${relativeTime(summary.newestAt, now)}` : ""}
                </span>
                <span className={summary.open ? "status open" : "status"}>
                  {summary.open ? "Open" : `${summary.total} reports`}
                </span>
              </Link>
            )
          })}
        </div>
      </div>
    </div>
  )
}

function StationPage({ id }: { id: string }) {
  const station = STATIONS.find((item) => item.id === id)
  if (!station) return <UnknownStation />
  return <StationBoard stationId={station.id} />
}

function UnknownStation() {
  return (
    <section className="sheet wrap">
      <p className="crumb"><Link href="/">All stations</Link></p>
      <h1>Unknown station</h1>
      <p>That stop is not on this train board.</p>
      <p><Link className="button" href="/">Back to the board</Link></p>
    </section>
  )
}

function StationBoard({ stationId }: { stationId: string }) {
  const station = STATIONS.find((item) => item.id === stationId)
  const { state, feed, now, error, openStation, respond } = useStore()
  const [confirming, setConfirming] = useState(false)
  if (!station) return <UnknownStation />

  const summary = summarizeFeed(station.id, feed, state, now)
  const open = summary.open
  const cards = feedForStation(station.id, feed)
  const until = state.unlocks[station.id]
  const canAfford = state.points >= RULES.unlockCost

  return (
    <section className="sheet wrap">
      <div className="station-head">
        <div>
          <p className="crumb"><Link href="/">All stations</Link></p>
          <p className="code">{station.code}</p>
          <h1>{station.name}</h1>
          <p className="meta">{station.city}</p>
        </div>
        <Link className="button" href={`/post?station=${station.id}`}>Post what you saw</Link>
      </div>
      {!open && summary.others > 0 ? (
        <div className="unlock-bar">
          <p>
            {summary.others} {summary.others === 1 ? "report" : "reports"} on this board.
            Sample notes are not live departures. You have {state.points} {state.points === 1 ? "point" : "points"}.
          </p>
          {confirming ? (
            <div className="actions">
              <button
                type="button"
                data-action="spend"
                onClick={() => {
                  void openStation(station.id).then((ok) => {
                    if (ok) setConfirming(false)
                  })
                }}
              >
                Spend {RULES.unlockCost} points
              </button>
              <button type="button" className="secondary" data-action="cancel-unlock" onClick={() => setConfirming(false)}>
                Cancel
              </button>
            </div>
          ) : (
            <button
              type="button"
              data-action="ask-unlock"
              disabled={!canAfford}
              onClick={() => setConfirming(true)}
            >
              Open for {RULES.unlockCost} points
            </button>
          )}
          {error ? <p role="alert">{error}</p> : null}
        </div>
      ) : null}
      {open && typeof until === "number" ? (
        <p className="fine">Open until {formatClock(until)}. Sample notes are not live departures.</p>
      ) : null}
      <div id="feed" className="feed">
        {cards.length === 0 ? <p className="empty">No reports on this station yet.</p> : null}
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
    </section>
  )
}

function FeedCard({
  card,
  now,
  reaction,
  onReact,
}: {
  card: PresentedReport
  now: number
  reaction: Reaction | undefined
  onReact: (reaction: Reaction) => void
}) {
  const facts = card.locked ? "" : factLine(card)
  const kind = card.locked ? null : kindById(card.kind)
  return (
    <article
      className={`card${card.own ? " own" : ""}${reaction === "resolve" ? " resolved" : ""}`}
      data-locked={card.locked ? "true" : "false"}
      data-own={card.own ? "true" : "false"}
      data-sample={card.sample ? "true" : "false"}
    >
      <header>
        <span className="avatar" aria-hidden="true">{initials(card.author)}</span>
        <span className="author">{card.author}</span>
        {kind ? <span className={`pill kind-${kind.id}`}>{kind.label}</span> : null}
        {card.sample ? <span className="pill">Sample</span> : null}
        {card.own ? <span className="pill own">Yours</span> : null}
        <time dateTime={new Date(card.createdAt).toISOString()}>{relativeTime(card.createdAt, now)}</time>
      </header>
      {card.locked ? (
        <>
          {card.photoCount > 0 ? (
            <p className="photo-hidden">
              {card.photoCount === 1 ? "1 photo" : `${card.photoCount} photos`} hidden
            </p>
          ) : null}
          <div className="redacted" aria-hidden="true"><span /><span /><span /></div>
          <p className="lock-note">The line, the gleis, the note, and any photos stay hidden until you open this station.</p>
        </>
      ) : (
        <>
          <ReportPhotos urls={card.photoUrls} count={card.photoCount} />
          {facts ? <p className="facts">{facts}</p> : null}
          <p className="body">{card.text}</p>
          {card.own ? null : reaction === "confirm" ? (
            <p className="response">You confirmed this.</p>
          ) : reaction === "resolve" ? (
            <p className="response">You marked this resolved.</p>
          ) : (
            <div className="actions">
              <button type="button" data-action="react" data-reaction="confirm" onClick={() => onReact("confirm")}>
                Confirm · +2
              </button>
              <button type="button" className="secondary" data-action="react" data-reaction="resolve" onClick={() => onReact("resolve")}>
                Resolved · +1
              </button>
            </div>
          )}
        </>
      )}
    </article>
  )
}

function ReportPhotos({ urls, count }: { urls: string[]; count: number }) {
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
  if (urls.length === 0) return <p className="photo-hidden">Photo unavailable</p>

  return (
    <>
      <div className={`photo-grid count-${Math.min(urls.length, 4)}`}>
        {urls.map((url, index) => (
          <button
            key={url}
            type="button"
            className="photo-tile"
            onClick={() => setOpen(index)}
          >
            <img src={url} alt={`Photo ${index + 1} of ${urls.length} from this report`} />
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
          <img src={urls[open]} alt={`Photo ${open + 1} of ${urls.length} from this report`} />
        ) : null}
        <form method="dialog">
          <button type="submit" className="secondary">Close</button>
        </form>
      </dialog>
    </>
  )
}

function PhotoPreviews({ photos, onRemove }: { photos: File[]; onRemove: (index: number) => void }) {
  const urls = useMemo(() => photos.map((file) => URL.createObjectURL(file)), [photos])
  useEffect(() => () => {
    for (const url of urls) URL.revokeObjectURL(url)
  }, [urls])
  if (photos.length === 0) return null
  return (
    <div className={`photo-grid count-${Math.min(photos.length, 4)}`}>
      {photos.map((file, index) => (
        <figure key={`${file.name}-${file.lastModified}-${index}`} className="photo-preview">
          <img src={urls[index]} alt="" />
          <button type="button" className="secondary" aria-label={`Remove photo ${index + 1}`} onClick={() => onRemove(index)}>
            Remove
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
  const known = STATIONS.some((station) => station.id === stationId)
  const selected = known ? stationId : BERLIN_HBF
  const [preview, setPreview] = useState(RULES.basePoints)
  const [photos, setPhotos] = useState<File[]>([])
  const [photoNote, setPhotoNote] = useState("")
  const [pending, setPending] = useState(false)
  const [checking, setChecking] = useState(false)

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
          accepted.push(await preparePhotoFile(file))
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

  return (
    <section className="sheet wrap">
      <p className="crumb"><Link href="/">All stations</Link></p>
      <h1>Post a report</h1>
      <p className="lede">
        Say what you can see from the platform. A note needs at least {RULES.minNote} characters.
        Naming the line, and a delay or a gleis, raises it from {RULES.basePoints} to {RULES.maxPoints} points.
        You can add up to {RULES.maxPhotos} photos. Faces are blurred on this device before a photo is uploaded.
        The note and the photos stay hidden until that station is open.
        It is posted as {state.name}.
      </p>
      <form id="composer" className="form-grid two" onSubmit={onSubmit} onInput={onInput}>
        <label>
          Station
          <StationPicker defaultId={selected} />
        </label>
        <label>
          What you saw
          <select id="kind" name="kind" defaultValue="delay">
            {KINDS.map((kind) => (
              <option key={kind.id} value={kind.id}>{kind.label}</option>
            ))}
          </select>
        </label>
        <label>
          Line
          <input id="line" name="line" defaultValue="" maxLength={24} placeholder="ICE 100" />
        </label>
        <label>
          Delay minutes
          <input id="delay" name="delay" defaultValue="" inputMode="numeric" placeholder="0" />
        </label>
        <label>
          Platform
          <input id="platform" name="platform" defaultValue="" maxLength={12} placeholder="12" />
        </label>
        <label className="span-2">
          Note
          <textarea id="note" name="note" defaultValue="" maxLength={RULES.maxNote} />
        </label>
        <div className="span-2 photo-field">
          <label htmlFor="photos">Photos</label>
          <p className="fine">Optional. JPEG, PNG, WebP, or GIF. Up to {RULES.maxPhotos}. Faces are blurred before upload.</p>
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
          {checking ? <p className="form-note" role="status">Blurring faces…</p> : null}
          {photoNote ? <p className="form-note" role="status">{photoNote}</p> : null}
        </div>
        <p id="earn-preview" className="span-2">This report earns {preview} points.</p>
        {error ? <p id="form-error" className="span-2" role="alert">{error}</p> : null}
        <div className="span-2">
          <button type="submit" disabled={pending || checking}>
            {checking ? "Blurring faces…" : pending ? "Posting…" : "Post report"}
          </button>
        </div>
      </form>
    </section>
  )
}

function WalletPage() {
  const { state, now, error, saveName, reset } = useStore()
  const [confirming, setConfirming] = useState(false)
  const open = activeUnlocks(state, now)
    .map((item) => ({ ...item, station: STATIONS.find((station) => station.id === item.stationId) }))
    .filter((item) => item.station)

  async function onSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const data = new FormData(event.currentTarget)
    await saveName(String(data.get("name") ?? ""))
  }

  return (
    <section className="sheet wrap">
      <p className="crumb"><Link href="/">All stations</Link></p>
      <h1>Your account</h1>
      <p className="balance-hero" data-points={state.points}>{state.points}</p>
      <p className="lede">
        Signed in as {state.email || state.name}. New accounts start with {STARTING_POINTS} points.
        Opening a station costs {RULES.unlockCost} and lasts {UNLOCK_MINUTES} minutes.
        Confirming someone else's report earns 2. Marking one resolved earns 1.
      </p>
      <form className="name-form" onSubmit={onSubmit}>
        <label>
          Username
          <input id="display-name" name="name" defaultValue={state.name} maxLength={20} autoComplete="username" />
        </label>
        <button type="submit">Save username</button>
      </form>
      {error ? <p role="alert">{error}</p> : null}
      <h2>Open stations</h2>
      {open.length === 0 ? <p className="empty">No station is open right now.</p> : (
        <ul className="plain">
          {open.map((item) => (
            <li key={item.stationId}>
              <Link href={`/station/${item.stationId}`}>{item.station?.name}</Link>
              {" · "}until {formatClock(item.until)}
            </li>
          ))}
        </ul>
      )}
      <h2>Ledger</h2>
      <ul id="ledger" className="ledger">
        {state.ledger.length === 0 ? <li>No points yet. A report is the way in.</li> : state.ledger.map((entry) => (
          <li key={entry.id}>
            <span>
              {entry.reason}
              <small>
                {entry.at ? formatClock(entry.at) : ""}
                {entry.detail ? ` · ${entry.detail}` : ""}
              </small>
            </span>
            <span className={entry.delta >= 0 ? "delta plus" : "delta minus"}>
              {entry.delta >= 0 ? `+${entry.delta}` : String(entry.delta)}
            </span>
          </li>
        ))}
      </ul>
      <h2>This account</h2>
      {confirming ? (
        <div className="actions">
          <button type="button" data-action="do-reset" onClick={() => {
            void reset().then((ok) => {
              if (ok) setConfirming(false)
            })
          }}>
            Erase your points and posts
          </button>
          <button type="button" className="secondary" data-action="cancel-reset" onClick={() => setConfirming(false)}>
            Cancel
          </button>
        </div>
      ) : (
        <button type="button" className="secondary" data-action="ask-reset" onClick={() => setConfirming(true)}>
          Reset points and posts
        </button>
      )}
    </section>
  )
}

function AdminPage() {
  const { state, accounts, error, loadAccounts, setRole } = useStore()

  useEffect(() => {
    if (state.role === "admin") void loadAccounts()
  }, [state.role, loadAccounts])

  if (state.role !== "admin") {
    return (
      <section className="sheet wrap">
        <p className="crumb"><Link href="/">All stations</Link></p>
        <h1>Admins only</h1>
        <p>This page lists accounts. Your role is user.</p>
      </section>
    )
  }

  return (
    <section className="sheet wrap">
      <p className="crumb"><Link href="/">All stations</Link></p>
      <h1>Accounts</h1>
      <p className="lede">Make someone an admin or a regular user. Usernames stay on their reports.</p>
      {error ? <p role="alert">{error}</p> : null}
      <ul id="accounts" className="ledger">
        {accounts.length === 0 ? <li>No accounts yet.</li> : accounts.map((account) => (
          <li key={account.id}>
            <span>
              {account.username || "No username"}
              <small>
                {account.email || "No email"}
                {` · ${account.points} points · ${account.role}`}
              </small>
            </span>
            {account.role === "admin" ? (
              <button type="button" className="secondary" data-action="set-role" data-role="user" data-user={account.id} onClick={() => void setRole(account.id, "user")}>
                Make user
              </button>
            ) : (
              <button type="button" data-action="set-role" data-role="admin" data-user={account.id} onClick={() => void setRole(account.id, "admin")}>
                Make admin
              </button>
            )}
          </li>
        ))}
      </ul>
    </section>
  )
}
