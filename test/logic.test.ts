import assert from "node:assert/strict"
import test from "node:test"
import { BERLIN_HBF, HAMBURG_ALTONA, SEED, SEEDED_STATION_IDS, STATIONS } from "../src/data.ts"
import { parseHash } from "../src/hash.ts"
import {
  RULES,
  addReport,
  applyReaction,
  emptyState,
  filterStations,
  freshReportCount,
  isUnlocked,
  listStations,
  loadState,
  materializeSeed,
  presentReport,
  relativeTime,
  rename,
  scoreReport,
  usernameError,
  sortStations,
  unlockStation,
} from "../src/logic.ts"
import { padFaceBox, photoPaths } from "../src/photos.ts"
import { KINDS } from "../src/types.ts"

const now = 1_700_000_000_000

const valid = {
  name: "Ada M.",
  stationId: BERLIN_HBF,
  kind: "delay",
  line: "ICE 100",
  delayMin: "18",
  platform: "12",
  note: "Board still says plus ten and the doors are shut.",
}

test("scoring pays a full report enough to open one station", () => {
  assert.deepEqual(scoreReport({ line: "", delayMin: "", platform: "", note: "x" }), {
    points: 8,
    breakdown: ["A report"],
  })
  const full = scoreReport(valid)
  assert.equal(full.points, 12)
  assert.deepEqual(full.breakdown, ["A report", "Line named", "Delay or platform"])
  assert.ok(full.points >= RULES.unlockCost)
})

test("posting earns points without mutating the previous state", () => {
  const state = emptyState()
  const result = addReport(state, { ...valid, id: "p1" }, now, STATIONS)
  assert.equal(result.ok, true)
  if (!result.ok) return
  assert.equal(result.earned, 12)
  assert.equal(state.points, 0)
  assert.equal(state.posts.length, 0)
  assert.equal(result.state.points, 12)
  assert.equal(result.state.posts[0]?.text, valid.note)
  assert.equal(result.state.name, "Ada M.")
  assert.equal(result.state.ledger[0]?.reason, "Reported at Berlin Hauptbahnhof")
})

test("rejects thin notes, bad delays, unknown stations, and fast repeats", () => {
  const state = emptyState()
  const short = addReport(state, { ...valid, note: "too short" }, now, STATIONS)
  const delay = addReport(state, { ...valid, delayMin: "18.5" }, now, STATIONS)
  const missing = addReport(state, { ...valid, stationId: "nope" }, now, STATIONS)
  const kind = addReport(state, { ...valid, kind: "nope" }, now, STATIONS)
  assert.equal(short.ok, false)
  assert.equal(delay.ok, false)
  assert.equal(missing.ok, false)
  assert.equal(kind.ok, false)
  if (short.ok || delay.ok || missing.ok || kind.ok) return
  assert.match(short.error, /12 characters/)
  assert.match(delay.error, /whole number/)
  assert.match(missing.error, /station/i)
  assert.match(kind.error, /what you saw/i)
  const first = addReport(state, valid, now, STATIONS)
  assert.equal(first.ok, true)
  if (!first.ok) return
  const second = addReport(first.state, { ...valid, id: "p2" }, now + 1000, STATIONS)
  assert.equal(second.ok, false)
  if (second.ok) return
  assert.match(second.error, /few seconds/)
  assert.equal(second.state.points, 12)
})

test("the ledger keeps the newest 100 entries", () => {
  let state = emptyState()
  for (let i = 0; i < 105; i += 1) {
    const result = addReport(
      state,
      { ...valid, id: `p${i}`, note: `Report number ${i} is long enough.` },
      now + i * 20_000,
      STATIONS,
    )
    assert.equal(result.ok, true)
    if (!result.ok) return
    state = result.state
  }
  assert.equal(state.posts.length, 105)
  assert.equal(state.ledger.length, 100)
  assert.equal(state.ledger[0]?.reason, "Reported at Berlin Hauptbahnhof")
})

test("unlock spends points once and expires", () => {
  const posted = addReport(emptyState(), { ...valid, id: "p1" }, now, STATIONS)
  const poor = unlockStation(emptyState(), BERLIN_HBF, now, STATIONS)
  assert.equal(poor.ok, false)
  assert.equal(poor.state.points, 0)
  assert.equal(posted.ok, true)
  if (!posted.ok) return

  const opened = unlockStation(posted.state, BERLIN_HBF, now, STATIONS)
  assert.equal(opened.ok, true)
  if (!opened.ok) return
  assert.equal(opened.state.points, 4)
  assert.equal(posted.state.points, 12)
  assert.equal(opened.state.ledger[0]?.detail, "30 minutes of reports")
  assert.equal(RULES.unlockMs, 30 * 60 * 1000)
  assert.equal(isUnlocked(opened.state, BERLIN_HBF, now + 1000), true)
  assert.equal(isUnlocked(opened.state, BERLIN_HBF, now + RULES.unlockMs), false)

  const again = unlockStation(opened.state, BERLIN_HBF, now + 1000, STATIONS)
  assert.equal(again.ok, false)
  assert.equal(again.state.points, 4)
  const unknown = unlockStation(opened.state, "missing", now, STATIONS)
  assert.equal(unknown.ok, false)
  if (unknown.ok) return
  assert.match(unknown.error, /Unknown/)
})

test("reactions pay once, only on someone else's open report", () => {
  const posted = addReport(emptyState(), { ...valid, id: "mine" }, now, STATIONS)
  const sample = materializeSeed(SEED, now).find((report) => report.id === "seed-berlin-hbf-1")
  assert.equal(posted.ok, true)
  if (!posted.ok) return
  const own = applyReaction(posted.state, posted.state.posts[0] ?? null, "confirm", now, STATIONS)
  const closed = applyReaction(posted.state, sample ?? null, "confirm", now, STATIONS)
  assert.equal(own.ok, false)
  assert.equal(closed.ok, false)
  if (own.ok || closed.ok) return
  assert.match(own.error, /someone else/)
  assert.match(closed.error, /Open this station/)

  const opened = unlockStation(posted.state, BERLIN_HBF, now, STATIONS)
  assert.equal(opened.ok, true)
  if (!opened.ok) return
  const confirmed = applyReaction(opened.state, sample ?? null, "confirm", now + 10, STATIONS)
  assert.equal(confirmed.ok, true)
  if (!confirmed.ok) return
  assert.equal(confirmed.earned, 2)
  assert.equal(confirmed.state.points, 6)
  const repeat = applyReaction(confirmed.state, sample ?? null, "resolve", now + 20, STATIONS)
  assert.equal(repeat.ok, false)
  if (repeat.ok) return
  assert.match(repeat.error, /already responded/)
  assert.equal(repeat.state.points, 6)
})

test("a face box grows and stays inside the photo", () => {
  assert.deepEqual(
    padFaceBox({ originX: 100, originY: 80, width: 40, height: 50 }, 200, 200),
    { originX: 84, originY: 60, width: 72, height: 90 },
  )
  const edge = padFaceBox({ originX: 0, originY: 0, width: 20, height: 20 }, 30, 30)
  assert.equal(edge.originX, 0)
  assert.equal(edge.originY, 0)
  assert.ok(edge.originX + edge.width <= 30)
  assert.ok(edge.originY + edge.height <= 30)
})

test("photo paths stay inside a report folder", () => {
  const path = "11111111-1111-4111-8111-111111111111/22222222-2222-4222-8222-222222222222/0.jpg"
  assert.deepEqual(photoPaths([path, "../secret.jpg", "https://example.com/0.jpg", path.replace("/0.jpg", "/4.jpg")]), [path])
})

test("a report can carry up to four photos, and a lock hides them", () => {
  const state = emptyState()
  const posted = addReport(state, { ...valid, photoCount: 2 }, now, STATIONS)
  assert.equal(posted.ok, true)
  if (!posted.ok) return
  assert.equal(posted.state.posts[0]?.photoCount, 2)
  const tooMany = addReport(state, { ...valid, photoCount: 5 }, now, STATIONS)
  assert.equal(tooMany.ok, false)
  if (tooMany.ok) return
  assert.match(tooMany.error, /4 photos/)
  const sample = materializeSeed(SEED, now).find((report) => report.line === "ICE 573")
  assert.ok(sample)
  if (!sample) return
  const hidden = presentReport({ ...sample, photoCount: 3 }, false)
  assert.equal(hidden.locked, true)
  assert.equal(hidden.photoCount, 3)
  assert.deepEqual(hidden.photos, [])
  assert.equal(hidden.text, "")
})

test("locked reports omit the useful fields", () => {
  const sample = materializeSeed(SEED, now).find((report) => report.line === "ICE 573")
  assert.ok(sample)
  if (!sample) return
  const hidden = presentReport(sample, false)
  assert.equal(hidden.locked, true)
  assert.equal(hidden.text, "")
  assert.equal(hidden.line, "")
  assert.equal(hidden.platform, "")
  assert.equal(hidden.delayMin, null)
  assert.equal(hidden.kind, null)
  assert.match(presentReport(sample, true).text, /late inbound set/)
  const own = presentReport({ ...sample, own: true, sample: false, text: "mine" }, false)
  assert.equal(own.locked, false)
  assert.equal(own.text, "mine")
})

test("seed reports point at real stations and keep their secrets stable", () => {
  const before = structuredClone(SEED)
  materializeSeed(SEED, now)
  assert.deepEqual(SEED, before)
  const ids = new Set<string>()
  for (const report of SEED) {
    assert.equal(ids.has(report.id), false)
    ids.add(report.id)
    assert.ok(STATIONS.some((station) => station.id === report.stationId), report.stationId)
    assert.ok(KINDS.some((kind) => kind.id === report.kind), report.kind)
    assert.ok(report.minutesAgo > 0)
    assert.ok(report.text.trim().length >= 12)
  }
  assert.equal(SEED.filter((report) => report.line === "ICE 573").length, 1)
  assert.equal(SEED.some((report) => report.text.includes("late inbound set")), true)
  const stationIds = new Set(STATIONS.map((station) => station.id))
  assert.equal(stationIds.size, STATIONS.length)
})

test("stations are the Deutsche Bahn list and sit in Germany", () => {
  assert.ok(STATIONS.length > 5000)
  const berlin = STATIONS.find((station) => station.id === BERLIN_HBF)
  assert.equal(berlin?.name, "Berlin Hauptbahnhof")
  assert.equal(berlin?.code, "BHBF")
  assert.ok(berlin)
  if (!berlin) return
  assert.ok(Math.abs(berlin.lat - 52.525592) < 0.001)
  assert.ok(Math.abs(berlin.lon - 13.369545) < 0.001)
  for (const station of STATIONS) {
    assert.ok(station.lat >= 47 && station.lat <= 55.2, station.name)
    assert.ok(station.lon >= 5.5 && station.lon <= 15.2, station.name)
  }
  for (const report of SEED) {
    assert.equal(/flixbus/i.test(`${report.text} ${report.line ?? ""}`), false, report.id)
  }
  assert.equal(filterStations(STATIONS, { query: "qqqqqqqq" }).length, 0)
  assert.ok(filterStations(STATIONS, { query: "zob" }).some((station) => /zoblitz/i.test(station.name)))
  assert.deepEqual(
    filterStations(STATIONS, { query: "altona" }).map((station) => station.id),
    [HAMBURG_ALTONA],
  )
  assert.ok(filterStations(STATIONS, { query: "bhbf" }).some((station) => station.id === BERLIN_HBF))
  assert.ok(filterStations(STATIONS, { query: "munchen" }).some((station) => station.name === "München Hbf"))
  assert.equal(filterStations(STATIONS, { filter: "open", isOpen: (id) => id === BERLIN_HBF }).length, 1)

  const sorted = sortStations(STATIONS)
  assert.notEqual(sorted, STATIONS)
  for (let index = 1; index < sorted.length; index += 1) {
    const prev = sorted[index - 1]
    const curr = sorted[index]
    if (!prev || !curr) continue
    const order = prev.city.localeCompare(curr.city, "de") || prev.name.localeCompare(curr.name, "de")
    assert.ok(order <= 0)
  }

  const home = listStations(STATIONS, { pinned: SEEDED_STATION_IDS })
  assert.ok(home.length <= 48)
  for (const id of SEEDED_STATION_IDS) {
    assert.ok(home.some((station) => station.id === id), id)
  }
})

test("fresh count, relative time, rename, and storage", () => {
  const seed = [{
    id: "a",
    stationId: BERLIN_HBF,
    author: "A",
    kind: "delay" as const,
    minutesAgo: 10,
    text: "123456789012",
    line: "",
    platform: "",
  }]
  const state = emptyState()
  state.posts.push({
    id: "u",
    stationId: BERLIN_HBF,
    author: "Ada",
    kind: "delay",
    line: "",
    delayMin: null,
    platform: "",
    text: "123456789012",
    createdAt: now - 1000,
    own: true,
    sample: false,
    photoCount: 0,
  })
  assert.equal(freshReportCount(seed, state, now), 2)
  const older = state.posts[0]
  assert.ok(older)
  older.createdAt = now - 3 * 60 * 60 * 1000
  assert.equal(freshReportCount(seed, state, now), 1)
  assert.equal(relativeTime(now, now), "just now")
  assert.equal(relativeTime(now - 5 * 60000, now), "5 min ago")
  assert.equal(relativeTime(now - 2 * 3600000, now), "2 h ago")
  assert.equal(relativeTime(now - 3 * 86400000, now), "3 d ago")

  const renamed = rename(emptyState(), "  Ada   M. ")
  assert.equal(renamed.ok, true)
  if (renamed.ok) assert.equal(renamed.state.name, "Ada M.")
  assert.equal(rename(emptyState(), "A").ok, false)

  const saved = addReport(emptyState(), { ...valid, id: "p1" }, now, STATIONS)
  assert.equal(saved.ok, true)
  if (!saved.ok) return
  const loaded = loadState(JSON.stringify(saved.state))
  assert.equal(loaded.points, 12)
  assert.equal(loaded.posts[0]?.line, "ICE 100")
  assert.equal(loadState("{").points, 0)
  assert.equal(loadState(JSON.stringify({ version: 2 })).name, "")
  const dirty = {
    ...saved.state,
    posts: [{ id: "x", stationId: "berlin-hbf", kind: "bus", text: "nope" }],
  }
  assert.equal(loadState(JSON.stringify(dirty)).posts.length, 0)
})

test("routes stay on the board, a station, a post, or the wallet", () => {
  assert.deepEqual(parseHash(""), { name: "home" })
  assert.deepEqual(parseHash("#/"), { name: "home" })
  assert.deepEqual(parseHash("#/nope"), { name: "home" })
  assert.deepEqual(parseHash("#/station/berlin-hbf"), { name: "station", id: "berlin-hbf" })
  assert.deepEqual(parseHash("#/post?station=hamburg-altona"), { name: "post", stationId: "hamburg-altona" })
  assert.deepEqual(parseHash("#/wallet"), { name: "wallet" })
  assert.deepEqual(parseHash("#/admin"), { name: "admin" })
  assert.deepEqual(parseHash("/"), { name: "home" })
  assert.deepEqual(parseHash("/nope"), { name: "home" })
  assert.deepEqual(parseHash("/station/berlin-hbf"), { name: "station", id: "berlin-hbf" })
  assert.deepEqual(parseHash("/post?station=hamburg-altona"), { name: "post", stationId: "hamburg-altona" })
  assert.deepEqual(parseHash("/wallet"), { name: "wallet" })
  assert.deepEqual(parseHash("/admin"), { name: "admin" })
})

test("usernames are short lowercase handles", () => {
  assert.equal(usernameError("ada"), null)
  assert.equal(usernameError("ada_m"), null)
  assert.equal(usernameError("ab"), "Use 3 to 20 letters, numbers, or underscores.")
  assert.equal(usernameError("Ada M."), "Use 3 to 20 letters, numbers, or underscores.")
  assert.equal(usernameError("a".repeat(21)), "Use 3 to 20 letters, numbers, or underscores.")
})
