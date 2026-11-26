import { useEffect, useState, type FormEvent } from "react"
import { CITY_ANCHORS, LABEL_CITIES, STATIONS } from "./data.ts"
import type { Route } from "./hash.ts"
import {
  RULES,
  UNLOCK_HOURS,
  activeUnlocks,
  countFresh,
  feedForStation,
  filterStations,
  formatClock,
  isUnlocked,
  kindById,
  layoutDots,
  relativeTime,
  scoreReport,
  sortStations,
  summarizeFeed,
} from "./logic.ts"
import { useRoute } from "./route.ts"
import { useStore } from "./store.tsx"
import { KINDS, type PresentedReport, type Reaction, type StationFilter } from "./types.ts"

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
  if (route.name === "wallet") return "Your points · Next Stop"
  return "Next Stop"
}

export function App() {
  const route = useRoute()
  const { toast, clearError, ready, bootError } = useStore()
  const key = routeKey(route)

  useEffect(() => {
    document.title = pageTitle(route)
  }, [route])

  useEffect(() => {
    clearError()
  }, [key, clearError])

  if (bootError || !ready) {
    return (
      <main id="main" className="sheet wrap">
        <p className="eyebrow">Trains in Germany</p>
        <h1>Next Stop</h1>
        <p role="alert">{bootError || "Opening the board…"}</p>
      </main>
    )
  }

  return (
    <>
      <a className="skip" href="#main">Skip to content</a>
      <Header route={route} />
      <main id="main">
        {route.name === "home" ? <HomePage /> : null}
        {route.name === "station" ? <StationPage id={route.id} /> : null}
        {route.name === "post" ? <PostPage key={route.stationId || "none"} stationId={route.stationId} /> : null}
        {route.name === "wallet" ? <WalletPage /> : null}
      </main>
      <footer className="wrap colophon">
        Sample notes are fiction, not live departures. Reports you post are shared.
        Points and open stations stay with this browser. This board lists trains only.
      </footer>
      <div id="toast" role="status" hidden={!toast}>{toast}</div>
    </>
  )
}

function Header({ route }: { route: Route }) {
  const { state } = useStore()
  const board = route.name === "home" || route.name === "station"
  return (
    <header className="canopy">
      <div className="wrap canopy-inner">
        <a className="brand" href="#/">
          <span className="brand-mark" aria-hidden="true" />
          <span>
            <strong>Next Stop</strong>
            <small>Trains in Germany</small>
          </span>
        </a>
        <nav>
          <a href="#/" aria-current={board ? "page" : undefined}>Board</a>
          <a href="#/post" aria-current={route.name === "post" ? "page" : undefined}>Post</a>
          <a href="#/wallet" aria-current={route.name === "wallet" ? "page" : undefined}>Wallet</a>
        </nav>
        <a className="ticket" id="balance" href="#/wallet" data-points={state.points}>
          <span>Points</span>
          <strong>{state.points}</strong>
        </a>
      </div>
    </header>
  )
}

function HomePage() {
  const { state, feed, now } = useStore()
  const [query, setQuery] = useState("")
  const [filter, setFilter] = useState<StationFilter>("all")
  const shown = sortStations(filterStations(STATIONS, {
    query,
    filter,
    isOpen: (id) => isUnlocked(state, id, now),
  }))
  const visible = new Set(shown.map((station) => station.id))
  const dots = layoutDots(STATIONS, CITY_ANCHORS)
  const openCount = activeUnlocks(state, now).length

  return (
    <div className="wrap">
      <div className="intro">
        <div>
          <p className="eyebrow">Trains in Germany</p>
          <h1>See what changed at the station.</h1>
          <p className="lede">
            People on the train post delays, platforms, and crowds. A report earns points.
            Points open that station's recent notes for {UNLOCK_HOURS} hours.
          </p>
        </div>
      </div>
      <ol className="steps">
        <li>
          <b>Open a station</b>
          <span>Spend {RULES.unlockCost} points to read its reports for {UNLOCK_HOURS} hours.</span>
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
          <div className="board">
            <p className="watermark" aria-hidden="true">Deutschland</p>
            {LABEL_CITIES.map((city) => {
              const anchor = CITY_ANCHORS[city]
              if (!anchor) return null
              return (
                <span
                  key={city}
                  className="city-label"
                  style={{ left: `${anchor.x}%`, top: `${anchor.y}%` }}
                >
                  {city}
                </span>
              )
            })}
            {dots.map((dot) => {
              const open = isUnlocked(state, dot.id, now)
              const dim = !visible.has(dot.id)
              return (
                <button
                  key={dot.id}
                  type="button"
                  className={`dot${open ? " open" : ""}${dim ? " dim" : ""}`}
                  style={{ left: `${dot.x}%`, top: `${dot.y}%` }}
                  data-goto={dot.id}
                  aria-label={`${dot.name}, ${dot.city}`}
                  onClick={() => {
                    location.hash = `#/station/${dot.id}`
                  }}
                />
              )
            })}
            <div className="legend">
              <span><span className="swatch train" /> Train</span>
              <span><span className="swatch open" /> Open</span>
            </div>
          </div>
          <p className="fine">A schematic of the network, not a map to scale.</p>
        </div>
        <div className="list-panel">
          <div className="list-tools">
            <label className="search-label">
              <span className="sr">Search stations</span>
              <input
                id="search"
                type="search"
                placeholder="Search a station or city"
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
          {shown.length === 0 ? (
            <p className="empty">
              {filter === "open" && !query.trim()
                ? "No stations are open on this browser yet."
                : "No stations match that search."}
            </p>
          ) : shown.map((station) => {
            const summary = summarizeFeed(station.id, feed, state, now)
            return (
              <a key={station.id} className="station-row" href={`#/station/${station.id}`} data-station={station.id}>
                <span className="row-main">
                  <span className="pip train">{station.code}</span>
                  <span className="name">{station.name}</span>
                </span>
                <span className="meta">
                  {station.city} · {station.modes.join(" ")}
                  {summary.newestAt ? ` · ${relativeTime(summary.newestAt, now)}` : ""}
                </span>
                <span className={summary.open ? "status open" : "status"}>
                  {summary.open ? "Open" : `${summary.total} reports`}
                </span>
              </a>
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
      <p className="crumb"><a href="#/">All stations</a></p>
      <h1>Unknown station</h1>
      <p>That stop is not on this train board.</p>
      <p><a className="button" href="#/">Back to the board</a></p>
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
          <p className="crumb"><a href="#/">All stations</a></p>
          <p className="code">{station.code}</p>
          <h1>{station.name}</h1>
          <p className="meta">{station.city}</p>
        </div>
        <a className="button" href={`#/post?station=${station.id}`}>Post what you saw</a>
      </div>
      <div className="actions">
        {station.modes.map((mode) => <span key={mode} className="pip train">{mode}</span>)}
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
          <div className="redacted" aria-hidden="true"><span /><span /><span /></div>
          <p className="lock-note">The line, the gleis, and the note stay hidden until you open this station.</p>
        </>
      ) : (
        <>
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

function PostPage({ stationId }: { stationId: string }) {
  const { state, error, postReport } = useStore()
  const known = STATIONS.some((station) => station.id === stationId)
  const selected = known ? stationId : "berlin-hbf"
  const [preview, setPreview] = useState(RULES.basePoints)

  async function onSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const data = new FormData(event.currentTarget)
    const nextStation = String(data.get("station") ?? "")
    const ok = await postReport({
      name: String(data.get("name") ?? ""),
      stationId: nextStation,
      kind: String(data.get("kind") ?? ""),
      line: String(data.get("line") ?? ""),
      delayMin: String(data.get("delay") ?? ""),
      platform: String(data.get("platform") ?? ""),
      note: String(data.get("note") ?? ""),
    })
    if (ok) location.hash = `#/station/${encodeURIComponent(nextStation)}`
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
      <p className="crumb"><a href="#/">All stations</a></p>
      <h1>Post a report</h1>
      <p className="lede">
        Say what you can see from the platform. A note needs at least {RULES.minNote} characters.
        Naming the line, and a delay or a gleis, raises it from {RULES.basePoints} to {RULES.maxPoints} points.
        The note stays hidden until that station is open.
      </p>
      <form id="composer" className="form-grid two" onSubmit={onSubmit} onInput={onInput}>
        <label className="span-2">
          Your name
          <input id="name" name="name" defaultValue={state.name} maxLength={RULES.maxName} autoComplete="nickname" />
        </label>
        <label>
          Station
          <select id="station" name="station" defaultValue={selected}>
            {sortStations(STATIONS).map((station) => (
              <option key={station.id} value={station.id}>{station.name}</option>
            ))}
          </select>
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
        <p id="earn-preview" className="span-2">This report earns {preview} points.</p>
        {error ? <p id="form-error" className="span-2" role="alert">{error}</p> : null}
        <div className="span-2">
          <button type="submit">Post report</button>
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
      <p className="crumb"><a href="#/">All stations</a></p>
      <h1>Your points</h1>
      <p className="balance-hero" data-points={state.points}>{state.points}</p>
      <p className="lede">
        Points stay with this browser. Reports you post are shared.
        Opening a station costs {RULES.unlockCost} and lasts {UNLOCK_HOURS} hours.
        Confirming someone else's report earns 2. Marking one resolved earns 1.
      </p>
      <form className="name-form" onSubmit={onSubmit}>
        <label>
          Name on reports
          <input id="display-name" name="name" defaultValue={state.name} maxLength={RULES.maxName} autoComplete="nickname" />
        </label>
        <button type="submit">Save name</button>
      </form>
      {error ? <p role="alert">{error}</p> : null}
      <h2>Open stations</h2>
      {open.length === 0 ? <p className="empty">No station is open right now.</p> : (
        <ul className="plain">
          {open.map((item) => (
            <li key={item.stationId}>
              <a href={`#/station/${item.stationId}`}>{item.station?.name}</a>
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
      <h2>This browser</h2>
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
          Reset this browser
        </button>
      )}
    </section>
  )
}
