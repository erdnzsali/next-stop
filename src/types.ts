export const KINDS = [
  { id: "delay", label: "Delay" },
  { id: "cancelled", label: "Cancelled" },
  { id: "platform", label: "Platform change" },
  { id: "crowded", label: "Crowded" },
  { id: "disruption", label: "Disruption" },
  { id: "replacement", label: "Rail replacement" },
  { id: "access", label: "Step-free access" },
  { id: "on-time", label: "On time" },
  { id: "quiet", label: "Quiet" },
] as const

export type KindId = (typeof KINDS)[number]["id"]
export type Reaction = "useful" | "misleading"
export type StoredReaction = Reaction | "confirm" | "resolve"
export type StationFilter = "all" | "open"
export type Role = "user" | "admin"
export type LevelId = "new" | "regular" | "commuter" | "expert" | "voice" | "captain"
export type OfferId = "coffee" | "bakery" | "kiosk" | "snack" | "train-coffee" | "train-snack"
export type OfferWhere = "station" | "train"
export type ThreadScope = "report" | "train" | "station" | "direct"
export type ThreadTopic = "delay" | "shop" | "odd" | "general" | "direct"

export type AccountRow = {
  id: string
  username: string
  email: string
  role: Role
  points: number
  standing: number
}

export type Station = {
  id: string
  name: string
  city: string
  code: string
  lat: number
  lon: number
  weight: number
}

export type SeedReport = {
  id: string
  stationId: string
  author: string
  kind: KindId
  minutesAgo: number
  text: string
  line?: string
  delayMin?: number | null
  platform?: string
}

export type Report = {
  id: string
  stationId: string
  author: string
  kind: KindId
  line: string
  delayMin: number | null
  platform: string
  text: string
  createdAt: number
  own: boolean
  sample: boolean
  photoCount: number
}

export type PresentedReport = {
  id: string
  stationId: string
  author: string
  createdAt: number
  own: boolean
  sample: boolean
  locked: boolean
  kind: KindId | null
  line: string
  delayMin: number | null
  platform: string
  text: string
  photoCount: number
  photos: string[]
  photoUrls: string[]
  usefulCount: number
  misleadingCount: number
}

export type Voucher = {
  id: string
  offerId: string
  code: string
  points: number
  at: number
}

export type ThreadSummary = {
  id: string
  scope: ThreadScope
  stationId: string
  reportId: string
  line: string
  topic: ThreadTopic
  title: string
  author: string
  createdAt: number
  updatedAt: number
  replies: number
}

export type ThreadPost = {
  id: string
  author: string
  body: string
  createdAt: number
  own: boolean
}

export type LedgerEntry = {
  id: string
  at: number
  delta: number
  reason: string
  detail: string
}

export type AppState = {
  version: 1
  name: string
  email: string
  role: Role
  points: number
  standing: number
  ledger: LedgerEntry[]
  unlocks: Record<string, number>
  posts: Report[]
  actions: Record<string, StoredReaction>
  vouchers: Voucher[]
  lastPostAt: number
}

export type ReportInput = {
  id?: string
  name?: string
  stationId?: string
  kind?: string
  line?: string
  delayMin?: string | number | null
  platform?: string
  note?: string
  photoCount?: number
  photos?: File[]
}

export type Failure = { ok: false; error: string; state: AppState }
export type Success<T> = { ok: true; state: AppState } & T
export type Result<T> = Success<T> | Failure
