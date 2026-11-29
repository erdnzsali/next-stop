import {
  KINDS,
  type AppState,
  type Failure,
  type KindId,
  type LedgerEntry,
  type PresentedReport,
  type Reaction,
  type Report,
  type ReportInput,
  type Result,
  type SeedReport,
  type Station,
  type StationFilter,
} from "./types.ts"

export const UNLOCK_MINUTES = 30
export const STARTING_POINTS = 30

export const RULES = {
  unlockCost: 8,
  unlockMs: UNLOCK_MINUTES * 60 * 1000,
  cooldownMs: 15 * 1000,
  minNote: 12,
  maxNote: 280,
  minName: 2,
  maxName: 24,
  basePoints: 8,
  bonusLine: 2,
  bonusDetail: 2,
  maxPoints: 12,
  ledgerLimit: 100,
  maxPhotos: 4,
  maxPhotoBytes: 12 * 1024 * 1024,
  photoEdge: 1600,
  photoQuality: 0.82,
}

export function kindById(id: string | null): (typeof KINDS)[number] | null {
  return KINDS.find((kind) => kind.id === id) ?? null
}

export function emptyState(): AppState {
  return {
    version: 1,
    name: "",
    email: "",
    role: "user",
    points: 0,
    ledger: [],
    unlocks: {},
    posts: [],
    actions: {},
    lastPostAt: 0,
  }
}

export function cleanUsername(value: unknown): string {
  return String(value ?? "").trim().toLowerCase()
}

export function usernameError(value: string): string | null {
  if (!/^[a-z0-9_]{3,20}$/.test(value)) {
    return "Use 3 to 20 letters, numbers, or underscores."
  }
  return null
}

export function cleanName(name: unknown): string {
  return String(name ?? "")
    .replace(/[\u0000-\u001F]/g, "")
    .replace(/\s+/g, " ")
    .trim()
}

export function relativeTime(createdAt: number, now: number): string {
  const minutes = Math.floor(Math.max(0, now - createdAt) / 60000)
  if (minutes < 1) return "just now"
  if (minutes < 60) return `${minutes} min ago`
  const hours = Math.floor(minutes / 60)
  if (hours < 24) return `${hours} h ago`
  return `${Math.floor(hours / 24)} d ago`
}

export function formatClock(timestamp: number): string {
  return new Intl.DateTimeFormat("en-GB", {
    hour: "2-digit",
    minute: "2-digit",
  }).format(new Date(timestamp))
}

export function scoreReport(input: ReportInput): { points: number; breakdown: string[] } {
  let points = RULES.basePoints
  const breakdown = ["A report"]
  if (String(input.line ?? "").trim().length >= 2) {
    points += RULES.bonusLine
    breakdown.push("Line named")
  }
  const delayRaw = input.delayMin
  const hasDelay = delayRaw !== "" && delayRaw != null && Number.isFinite(Number(delayRaw))
  const hasPlatform = String(input.platform ?? "").trim().length > 0
  if (hasDelay || hasPlatform) {
    points += RULES.bonusDetail
    breakdown.push("Delay or platform")
  }
  return { points: Math.min(points, RULES.maxPoints), breakdown }
}

export function validateReport(
  input: ReportInput,
  state: AppState,
  now: number,
  stations: readonly Station[],
): string | null {
  const name = cleanName(input.name || state.name || "")
  if (name.length < RULES.minName || name.length > RULES.maxName) {
    return `Use a name between ${RULES.minName} and ${RULES.maxName} characters.`
  }
  if (!stations.some((station) => station.id === input.stationId)) return "Choose a station."
  if (!KINDS.some((kind) => kind.id === input.kind)) return "Choose what you saw."
  const note = String(input.note ?? "").trim()
  if (note.length < RULES.minNote) return `Add a note of at least ${RULES.minNote} characters.`
  if (note.length > RULES.maxNote) return `Keep the note under ${RULES.maxNote} characters.`
  if (String(input.line ?? "").trim().length > 24) return "Keep the line name short."
  if (String(input.platform ?? "").trim().length > 12) return "Keep the platform short."
  if (input.delayMin !== "" && input.delayMin != null) {
    const delay = Number(input.delayMin)
    if (!Number.isInteger(delay) || delay < 0 || delay > 400) {
      return "Delay minutes should be a whole number from 0 to 400."
    }
  }
  if (state.lastPostAt && now - state.lastPostAt < RULES.cooldownMs) {
    return "Wait a few seconds before the next report."
  }
  const photoCount = input.photoCount ?? 0
  if (!Number.isInteger(photoCount) || photoCount < 0 || photoCount > RULES.maxPhotos) {
    return `Add up to ${RULES.maxPhotos} photos.`
  }
  return null
}

function pushLedger(state: AppState, entry: LedgerEntry): void {
  state.ledger.unshift(entry)
  state.ledger = state.ledger.slice(0, RULES.ledgerLimit)
}

function fail(state: AppState, error: string): Failure {
  return { ok: false, error, state }
}

export function addReport(
  state: AppState,
  input: ReportInput,
  now: number,
  stations: readonly Station[],
): Result<{ report: Report; earned: number }> {
  const error = validateReport(input, state, now, stations)
  if (error) return fail(state, error)
  const station = stations.find((item) => item.id === input.stationId)
  if (!station) return fail(state, "Choose a station.")
  const name = cleanName(input.name || state.name || "")
  const earned = scoreReport(input)
  const delayRaw = input.delayMin
  const report: Report = {
    id: input.id || `user-${now}`,
    stationId: station.id,
    author: name,
    kind: input.kind as KindId,
    line: String(input.line ?? "").trim(),
    delayMin: delayRaw === "" || delayRaw == null ? null : Number(delayRaw),
    platform: String(input.platform ?? "").trim(),
    text: String(input.note ?? "").trim(),
    createdAt: now,
    own: true,
    sample: false,
    photoCount: input.photoCount ?? 0,
  }
  const next = structuredClone(state)
  next.name = name
  next.points += earned.points
  next.lastPostAt = now
  next.posts.unshift(report)
  pushLedger(next, {
    id: `led-${report.id}`,
    at: now,
    delta: earned.points,
    reason: `Reported at ${station.name}`,
    detail: earned.breakdown.join(" · "),
  })
  return { ok: true, state: next, report, earned: earned.points }
}

export function isUnlocked(state: AppState, stationId: string, now: number): boolean {
  const until = state.unlocks[stationId]
  return typeof until === "number" && until > now
}

export function unlockStation(
  state: AppState,
  stationId: string,
  now: number,
  stations: readonly Station[],
): Result<{ until: number }> {
  const station = stations.find((item) => item.id === stationId)
  if (!station) return fail(state, "Unknown station.")
  if (isUnlocked(state, stationId, now)) return fail(state, "This station is already open.")
  if (state.points < RULES.unlockCost) {
    return fail(state, `You need ${RULES.unlockCost - state.points} more points.`)
  }
  const next = structuredClone(state)
  next.points -= RULES.unlockCost
  const until = now + RULES.unlockMs
  next.unlocks = { ...next.unlocks, [stationId]: until }
  pushLedger(next, {
    id: `led-open-${stationId}-${now}`,
    at: now,
    delta: -RULES.unlockCost,
    reason: `Opened ${station.name}`,
    detail: `${UNLOCK_MINUTES} minutes of reports`,
  })
  return { ok: true, state: next, until }
}

export function materializeSeed(seed: readonly SeedReport[], now: number): Report[] {
  return seed.map((item) => ({
    id: item.id,
    stationId: item.stationId,
    author: item.author,
    kind: item.kind,
    line: item.line ?? "",
    delayMin: item.delayMin ?? null,
    platform: item.platform ?? "",
    text: item.text,
    createdAt: now - item.minutesAgo * 60 * 1000,
    own: false,
    sample: true,
    photoCount: 0,
  }))
}

export function stationReports(
  stationId: string,
  seed: readonly SeedReport[],
  state: AppState,
  now: number,
): Report[] {
  return [
    ...state.posts.filter((report) => report.stationId === stationId),
    ...materializeSeed(seed, now).filter((report) => report.stationId === stationId),
  ].sort((a, b) => b.createdAt - a.createdAt || a.id.localeCompare(b.id))
}

export function summarizeStation(
  stationId: string,
  seed: readonly SeedReport[],
  state: AppState,
  now: number,
): { total: number; others: number; own: number; newestAt: number | null; open: boolean } {
  const reports = stationReports(stationId, seed, state, now)
  const others = reports.filter((report) => !report.own).length
  return {
    total: reports.length,
    others,
    own: reports.length - others,
    newestAt: reports[0]?.createdAt ?? null,
    open: isUnlocked(state, stationId, now),
  }
}

export function feedForStation(stationId: string, feed: readonly PresentedReport[]): PresentedReport[] {
  return feed
    .filter((report) => report.stationId === stationId)
    .slice()
    .sort((a, b) => b.createdAt - a.createdAt || a.id.localeCompare(b.id))
}

export function summarizeFeed(
  stationId: string,
  feed: readonly PresentedReport[],
  state: AppState,
  now: number,
): { total: number; others: number; own: number; newestAt: number | null; open: boolean } {
  const reports = feedForStation(stationId, feed)
  const others = reports.filter((report) => !report.own).length
  return {
    total: reports.length,
    others,
    own: reports.length - others,
    newestAt: reports[0]?.createdAt ?? null,
    open: isUnlocked(state, stationId, now),
  }
}

export function countFresh(
  feed: readonly { createdAt: number }[],
  now: number,
  windowMs = 90 * 60 * 1000,
): number {
  return feed.filter((report) => now - report.createdAt <= windowMs && report.createdAt <= now).length
}

export function presentReport(report: Report, reveal: boolean): PresentedReport {
  const photoCount = report.photoCount ?? 0
  const shown = {
    photoCount,
    photos: [] as string[],
    photoUrls: [] as string[],
  }
  if (reveal || report.own) return { ...report, ...shown, locked: false }
  return {
    id: report.id,
    stationId: report.stationId,
    author: report.author,
    createdAt: report.createdAt,
    own: false,
    sample: report.sample,
    kind: null,
    line: "",
    delayMin: null,
    platform: "",
    text: "",
    locked: true,
    ...shown,
  }
}

export function applyReaction(
  state: AppState,
  report: Report | null,
  reaction: string,
  now: number,
  stations: readonly Station[],
): Result<{ earned: number }> {
  if (!report || report.own) return fail(state, "You can only respond to someone else's report.")
  if (state.actions[report.id]) return fail(state, "You already responded to this report.")
  if (reaction !== "confirm" && reaction !== "resolve") return fail(state, "Unknown response.")
  if (!isUnlocked(state, report.stationId, now)) {
    return fail(state, "Open this station before responding.")
  }
  const station = stations.find((item) => item.id === report.stationId)
  const chosen = reaction as Reaction
  const delta = chosen === "confirm" ? 2 : 1
  const next = structuredClone(state)
  next.actions = { ...next.actions, [report.id]: chosen }
  next.points += delta
  const place = station ? station.name : "a station"
  pushLedger(next, {
    id: `led-${chosen}-${report.id}`,
    at: now,
    delta,
    reason: chosen === "confirm" ? `Confirmed a report at ${place}` : `Marked a report resolved at ${place}`,
    detail: "",
  })
  return { ok: true, state: next, earned: delta }
}

export function rename(state: AppState, name: string): Result<{ name: string }> {
  const clean = cleanName(name)
  if (clean.length < RULES.minName || clean.length > RULES.maxName) {
    return fail(state, `Use a name between ${RULES.minName} and ${RULES.maxName} characters.`)
  }
  const next = structuredClone(state)
  next.name = clean
  return { ok: true, state: next, name: clean }
}

export function activeUnlocks(state: AppState, now: number): { stationId: string; until: number }[] {
  return Object.entries(state.unlocks)
    .filter((entry): entry is [string, number] => typeof entry[1] === "number" && entry[1] > now)
    .map(([stationId, until]) => ({ stationId, until }))
    .sort((a, b) => a.until - b.until)
}

export function freshReportCount(
  seed: readonly SeedReport[],
  state: AppState,
  now: number,
  windowMs = 90 * 60 * 1000,
): number {
  return [...materializeSeed(seed, now), ...state.posts].filter(
    (report) => now - report.createdAt <= windowMs,
  ).length
}

export const FEATURED_LIMIT = 36
export const LIST_LIMIT = 48

export function sortStations(stations: readonly Station[]): Station[] {
  return [...stations].sort(
    (a, b) => a.city.localeCompare(b.city, "de") || a.name.localeCompare(b.name, "de"),
  )
}

function fold(value: string): string {
  return value
    .toLowerCase()
    .replaceAll("ä", "a")
    .replaceAll("ö", "o")
    .replaceAll("ü", "u")
    .replaceAll("ß", "ss")
}

export function filterStations(
  stations: readonly Station[],
  options: { query?: string; filter?: StationFilter; isOpen?: (id: string) => boolean } = {},
): Station[] {
  const needle = fold(String(options.query ?? "").trim())
  const filter = options.filter ?? "all"
  const isOpen = options.isOpen ?? (() => false)
  return stations.filter((station) => {
    if (filter === "open" && !isOpen(station.id)) return false
    if (!needle) return true
    const hay = fold(`${station.name} ${station.city} ${station.code}`)
    return hay.includes(needle)
  })
}

function byWeight(stations: readonly Station[]): Station[] {
  return [...stations].sort(
    (a, b) => b.weight - a.weight || a.name.localeCompare(b.name, "de"),
  )
}

export function listStations(
  stations: readonly Station[],
  options: {
    query?: string
    filter?: StationFilter
    isOpen?: (id: string) => boolean
    pinned?: readonly string[]
  } = {},
): Station[] {
  const query = String(options.query ?? "").trim()
  const matched = filterStations(stations, options)
  if (query || options.filter === "open") return byWeight(matched).slice(0, 40)
  const picked = byWeight(stations).slice(0, FEATURED_LIMIT)
  const seen = new Set(picked.map((station) => station.id))
  const byId = new Map(stations.map((station) => [station.id, station]))
  for (const id of options.pinned ?? []) {
    if (picked.length >= LIST_LIMIT) break
    const station = byId.get(id)
    if (!station || seen.has(id)) continue
    picked.push(station)
    seen.add(id)
  }
  return sortStations(picked)
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object"
}

function loadReport(value: unknown): Report | null {
  if (!isRecord(value) || typeof value.id !== "string" || typeof value.stationId !== "string") return null
  const kind = KINDS.find((item) => item.id === value.kind)?.id
  if (!kind) return null
  return {
    id: value.id,
    stationId: value.stationId,
    author: typeof value.author === "string" ? value.author : "Traveler",
    kind,
    line: typeof value.line === "string" ? value.line : "",
    delayMin: typeof value.delayMin === "number" ? value.delayMin : null,
    platform: typeof value.platform === "string" ? value.platform : "",
    text: typeof value.text === "string" ? value.text : "",
    createdAt: typeof value.createdAt === "number" ? value.createdAt : Date.now(),
    own: value.own !== false,
    sample: value.sample === true,
    photoCount: typeof value.photoCount === "number"
      ? Math.max(0, Math.min(RULES.maxPhotos, Math.trunc(value.photoCount)))
      : 0,
  }
}

export function loadState(raw: string | null): AppState {
  if (!raw) return emptyState()
  try {
    const parsed: unknown = JSON.parse(raw)
    if (!isRecord(parsed) || parsed.version !== 1) return emptyState()
    const unlocks: Record<string, number> = {}
    if (isRecord(parsed.unlocks)) {
      for (const [id, until] of Object.entries(parsed.unlocks)) {
        if (typeof until === "number") unlocks[id] = until
      }
    }
    const actions: AppState["actions"] = {}
    if (isRecord(parsed.actions)) {
      for (const [id, reaction] of Object.entries(parsed.actions)) {
        if (reaction === "confirm" || reaction === "resolve") actions[id] = reaction
      }
    }
    const ledger = Array.isArray(parsed.ledger)
      ? parsed.ledger.filter(isRecord).slice(0, RULES.ledgerLimit).map((entry) => ({
          id: typeof entry.id === "string" ? entry.id : "ledger",
          at: typeof entry.at === "number" ? entry.at : 0,
          delta: typeof entry.delta === "number" ? entry.delta : 0,
          reason: typeof entry.reason === "string" ? entry.reason : "",
          detail: typeof entry.detail === "string" ? entry.detail : "",
        }))
      : []
    return {
      version: 1,
      name: typeof parsed.name === "string" ? cleanName(parsed.name).slice(0, RULES.maxName) : "",
      email: typeof parsed.email === "string" ? parsed.email : "",
      role: parsed.role === "admin" ? "admin" : "user",
      points: typeof parsed.points === "number" && Number.isFinite(parsed.points)
        ? Math.max(0, Math.trunc(parsed.points))
        : 0,
      ledger,
      unlocks,
      posts: Array.isArray(parsed.posts)
        ? parsed.posts.flatMap((post) => {
            const report = loadReport(post)
            return report ? [report] : []
          })
        : [],
      actions,
      lastPostAt: typeof parsed.lastPostAt === "number" ? parsed.lastPostAt : 0,
    }
  } catch {
    return emptyState()
  }
}
