import assert from "node:assert/strict"
import test from "node:test"
import { BERLIN_HBF, HAMBURG_ALTONA, SEED, SEEDED_STATION_IDS, STATIONS } from "../src/data.ts"
import { parseHash } from "../src/hash.ts"
import {
  RULES,
  addReport,
  applyIncomingVote,
  applyReaction,
  emptyState,
  filterStations,
  freshReportCount,
  isUnlocked,
  listStations,
  loadState,
  materializeSeed,
  presentReport,
  redeemDiscount,
  relativeTime,
  rename,
  scoreReport,
  usernameError,
  sortStations,
} from "../src/logic.ts"
import { padFaceBox, photoPaths } from "../src/photos.ts"
import { placesFromOverpass } from "../src/places.ts"
import { levelFor, nextLevel, threadBodyError, threadTitleError } from "../src/points.ts"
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

test("scoring pays a full report the posted cap", () => {
  assert.deepEqual(scoreReport({ line: "", delayMin: "", platform: "", note: "x" }), {
    points: 8,
    breakdown: ["A report"],
  })
  const full = scoreReport(valid)
  assert.equal(full.points, 12)
  assert.equal(RULES.basePoints, 8)
  assert.equal(RULES.maxPoints, 12)
  assert.deepEqual(full.breakdown, ["A report", "Line named", "Delay or platform"])
})

test("posting earns points without mutating the previous state", () => {
  const state = emptyState()
  const result = addReport(state, { ...valid, id: "p1" }, now, STATIONS)
  assert.equal(result.ok, true)
  if (!result.ok) return
  assert.equal(result.earned, 12)
  assert.equal(state.points, 0)
  assert.equal(state.standing, 0)
  assert.equal(state.posts.length, 0)
  assert.equal(result.state.points, 12)
  assert.equal(result.state.standing, 12)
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

test("a discount spends wallet points and leaves standing", () => {
  let state = emptyState()
  for (let i = 0; i < 3; i += 1) {
    const posted = addReport(
      state,
      { ...valid, id: `p${i}` },
      now + i * 20_000,
      STATIONS,
    )
    assert.equal(posted.ok, true)
    if (!posted.ok) return
    state = posted.state
  }
  assert.equal(state.points, 36)
  assert.equal(state.standing, 36)
  assert.equal(isUnlocked(state, BERLIN_HBF, now), true)

  const poor = redeemDiscount(emptyState(), "coffee", now, "AB12CD34")
  assert.equal(poor.ok, false)
  assert.equal(poor.state.points, 0)
  const unknown = redeemDiscount(state, "nope", now, "AB12CD34")
  assert.equal(unknown.ok, false)
  if (unknown.ok) return
  assert.match(unknown.error, /Unknown discount/)
  const short = redeemDiscount(state, "coffee", now, "abc")
  assert.equal(short.ok, false)
  if (short.ok) return
  assert.match(short.error, /not ready/)

  const spent = redeemDiscount(state, "coffee", now + 80_000, "ab12cd34")
  assert.equal(spent.ok, true)
  if (!spent.ok) return
  assert.equal(spent.spent, 25)
  assert.equal(spent.code, "AB12CD34")
  assert.equal(spent.state.points, 11)
  assert.equal(spent.state.standing, 36)
  assert.equal(state.points, 36)
  assert.equal(spent.state.ledger[0]?.reason, "Redeemed a discount")
  assert.equal(spent.state.ledger[0]?.detail, "coffee · AB12CD34")
  assert.equal(spent.state.vouchers[0]?.code, "AB12CD34")
  const again = redeemDiscount(spent.state, "coffee", now + 90_000, "ZZZZZZZZ")
  assert.equal(again.ok, false)
  if (again.ok) return
  assert.match(again.error, /more points/)
  assert.equal(again.state.points, 11)
})

test("useful votes pay once, and a sample vote pays nothing", () => {
  const posted = addReport(emptyState(), { ...valid, id: "mine" }, now, STATIONS)
  const sample = materializeSeed(SEED, now).find((report) => report.id === "seed-berlin-hbf-1")
  assert.equal(posted.ok, true)
  assert.ok(sample)
  if (!posted.ok || !sample) return
  const own = applyReaction(posted.state, posted.state.posts[0] ?? null, "useful", now, STATIONS)
  assert.equal(own.ok, false)
  if (own.ok) return
  assert.match(own.error, /someone else/)

  const marked = applyReaction(posted.state, sample, "useful", now + 10, STATIONS)
  assert.equal(marked.ok, true)
  if (!marked.ok) return
  assert.equal(marked.earned, 0)
  assert.equal(marked.state.points, 12)
  assert.equal(marked.state.standing, 12)
  assert.equal(marked.state.actions[sample.id], "useful")
  const repeat = applyReaction(marked.state, sample, "misleading", now + 20, STATIONS)
  assert.equal(repeat.ok, false)
  if (repeat.ok) return
  assert.match(repeat.error, /already responded/)
  assert.equal(repeat.state.points, 12)

  const other = { ...sample, id: "other-1", sample: false, own: false }
  const useful = applyReaction(posted.state, other, "useful", now + 30, STATIONS)
  assert.equal(useful.ok, true)
  if (!useful.ok) return
  assert.equal(useful.earned, 1)
  assert.equal(useful.state.points, 13)
  assert.equal(useful.state.standing, 13)
  assert.equal(useful.state.ledger[0]?.reason, "Useful vote")
  const dislike = applyReaction(posted.state, other, "misleading", now + 40, STATIONS)
  assert.equal(dislike.ok, true)
  if (!dislike.ok) return
  assert.equal(dislike.earned, 0)
  assert.equal(dislike.state.points, 12)
  assert.equal(dislike.state.standing, 12)
})

test("incoming votes move standing and stop at zero", () => {
  const start = emptyState()
  start.points = 5
  start.standing = 5
  const useful = applyIncomingVote(start, "useful", { useful: 0, misleading: 0 }, now, "Berlin Hauptbahnhof")
  assert.equal(useful.ok, true)
  if (!useful.ok) return
  assert.equal(useful.earned, 1)
  assert.equal(useful.state.points, 6)
  assert.equal(useful.state.standing, 6)
  assert.equal(useful.state.ledger[0]?.reason, "A useful vote on your report")

  const capped = applyIncomingVote(start, "useful", { useful: 10, misleading: 0 }, now, "Berlin Hauptbahnhof")
  assert.equal(capped.ok, true)
  if (!capped.ok) return
  assert.equal(capped.earned, 0)
  assert.equal(capped.state.points, 5)
  assert.equal(capped.state.ledger.length, 0)

  const hit = applyIncomingVote(start, "misleading", { useful: 0, misleading: 0 }, now, "Berlin Hauptbahnhof")
  assert.equal(hit.ok, true)
  if (!hit.ok) return
  assert.equal(hit.earned, -2)
  assert.equal(hit.state.points, 3)
  assert.equal(hit.state.standing, 3)
  assert.equal(hit.state.ledger[0]?.reason, "A misleading vote on your report")

  const low = emptyState()
  low.points = 1
  low.standing = 1
  const floored = applyIncomingVote(low, "misleading", { useful: 0, misleading: 9 }, now, "Berlin Hauptbahnhof")
  assert.equal(floored.ok, true)
  if (!floored.ok) return
  assert.equal(floored.state.points, 0)
  assert.equal(floored.state.standing, 0)
  assert.equal(floored.earned, -1)
  const full = applyIncomingVote(low, "misleading", { useful: 0, misleading: 10 }, now, "Berlin Hauptbahnhof")
  assert.equal(full.ok, true)
  if (!full.ok) return
  assert.equal(full.earned, 0)
  assert.equal(full.state.points, 1)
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

test("a report can carry up to four photos, and the note stays readable", () => {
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
  const shown = presentReport({ ...sample, photoCount: 3 })
  assert.equal(shown.locked, false)
  assert.equal(shown.photoCount, 3)
  assert.match(shown.text, /late inbound set/)
  assert.equal(shown.line, "ICE 573")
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
  assert.equal(loaded.standing, 12)
  assert.equal(loaded.posts[0]?.line, "ICE 100")
  assert.equal(loadState("{").points, 0)
  assert.equal(loadState(JSON.stringify({ version: 2 })).name, "")
  const dirty = {
    ...saved.state,
    posts: [{ id: "x", stationId: "berlin-hbf", kind: "bus", text: "nope" }],
  }
  assert.equal(loadState(JSON.stringify(dirty)).posts.length, 0)
})

test("levels follow standing, and a thread needs a real title", () => {
  assert.equal(levelFor(0).id, "new")
  assert.equal(levelFor(49).id, "new")
  assert.equal(levelFor(50).id, "regular")
  assert.equal(levelFor(149).id, "regular")
  assert.equal(levelFor(150).id, "commuter")
  assert.equal(levelFor(400).id, "expert")
  assert.equal(levelFor(1000).id, "voice")
  assert.equal(levelFor(2500).id, "captain")
  assert.equal(nextLevel(0)?.id, "regular")
  assert.equal(nextLevel(2499)?.min, 2500)
  assert.equal(nextLevel(2500), null)
  assert.match(threadTitleError("ab") ?? "", /4 characters/)
  assert.match(threadTitleError("a".repeat(81)) ?? "", /80 characters/)
  assert.equal(threadTitleError("Shop closed"), null)
  assert.match(threadBodyError("a") ?? "", /2 characters/)
  assert.equal(threadBodyError("ok"), null)
})

test("nearby places keep the closest named café", () => {
  const places = placesFromOverpass([
    { type: "node", id: 1, lat: 52.526, lon: 13.37, tags: { amenity: "cafe", name: "Kaffee" } },
    { type: "node", id: 2, lat: 52.5261, lon: 13.3702, tags: { amenity: "cafe", name: "Kaffee" } },
    { type: "node", id: 3, lat: 52.53, lon: 13.37, tags: { shop: "bakery", name: "Brot" } },
    { type: "node", id: 4, lat: 52.526, lon: 13.37, tags: { amenity: "cafe" } },
  ], 52.525592, 13.369545)
  assert.equal(places.length, 2)
  assert.equal(places[0]?.name, "Kaffee")
  assert.equal(places[0]?.kind, "cafe")
  assert.equal(places[1]?.name, "Brot")
  assert.ok((places[0]?.meters ?? 0) < (places[1]?.meters ?? 0))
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
  assert.deepEqual(parseHash("/messages?to=ada"), { name: "messages", to: "ada" })
  assert.deepEqual(parseHash("#/messages?to=ada"), { name: "messages", to: "ada" })
  assert.deepEqual(parseHash("/train?line=ICE%20100&station=8011160"), {
    name: "train",
    line: "ICE 100",
    stationId: "8011160",
  })
})

test("usernames are short lowercase handles", () => {
  assert.equal(usernameError("ada"), null)
  assert.equal(usernameError("ada_m"), null)
  assert.equal(usernameError("ab"), "Use 3 to 20 letters, numbers, or underscores.")
  assert.equal(usernameError("Ada M."), "Use 3 to 20 letters, numbers, or underscores.")
  assert.equal(usernameError("a".repeat(21)), "Use 3 to 20 letters, numbers, or underscores.")
})
