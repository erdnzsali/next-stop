import type { LevelId, OfferId, OfferWhere, ThreadTopic } from "./types.ts"

export const LEVELS: readonly { id: LevelId; min: number }[] = [
  { id: "new", min: 0 },
  { id: "regular", min: 50 },
  { id: "commuter", min: 150 },
  { id: "expert", min: 400 },
  { id: "voice", min: 1000 },
  { id: "captain", min: 2500 },
]

export const VOTE = {
  usefulAuthor: 1,
  usefulVoter: 1,
  usefulCap: 10,
  misleadingAuthor: 2,
  misleadingCap: 10,
} as const

export type Offer = {
  id: OfferId
  where: OfferWhere
  points: number
  cents: number
}

export const OFFERS: readonly Offer[] = [
  { id: "coffee", where: "station", points: 25, cents: 50 },
  { id: "bakery", where: "station", points: 25, cents: 50 },
  { id: "kiosk", where: "station", points: 25, cents: 50 },
  { id: "snack", where: "station", points: 50, cents: 100 },
  { id: "train-coffee", where: "train", points: 50, cents: 100 },
  { id: "train-snack", where: "train", points: 75, cents: 150 },
]

export const TALK = {
  minTitle: 4,
  maxTitle: 80,
  minBody: 2,
  maxBody: 500,
  topics: ["delay", "shop", "odd", "general"] as const satisfies readonly ThreadTopic[],
}

export function levelFor(standing: number): { id: LevelId; min: number } {
  const score = Number.isFinite(standing) ? Math.max(0, Math.trunc(standing)) : 0
  let current: { id: LevelId; min: number } = LEVELS[0] ?? { id: "new", min: 0 }
  for (const level of LEVELS) {
    if (score >= level.min) current = level
  }
  return current
}

export function nextLevel(standing: number): { id: LevelId; min: number } | null {
  const score = Number.isFinite(standing) ? Math.max(0, Math.trunc(standing)) : 0
  return LEVELS.find((level) => level.min > score) ?? null
}

export function offerById(id: string): Offer | null {
  return OFFERS.find((offer) => offer.id === id) ?? null
}

export function authorVoteDelta(
  reaction: "useful" | "misleading",
  counts: { useful: number; misleading: number },
): number {
  if (reaction === "useful") {
    return counts.useful >= VOTE.usefulCap ? 0 : VOTE.usefulAuthor
  }
  return counts.misleading >= VOTE.misleadingCap ? 0 : -VOTE.misleadingAuthor
}

export function clampPoints(current: number, delta: number): { next: number; applied: number } {
  const next = Math.max(0, current + delta)
  return { next, applied: next - current }
}

export function cleanThreadTitle(value: unknown): string {
  return String(value ?? "").replace(/\s+/g, " ").trim()
}

export function cleanThreadBody(value: unknown): string {
  return String(value ?? "").replace(/\r\n/g, "\n").trim()
}

export function threadTitleError(value: string): string | null {
  if (value.length < TALK.minTitle) return `Use a title of at least ${TALK.minTitle} characters.`
  if (value.length > TALK.maxTitle) return `Keep the title under ${TALK.maxTitle} characters.`
  return null
}

export function threadBodyError(value: string): string | null {
  if (value.length < TALK.minBody) return `Write at least ${TALK.minBody} characters.`
  if (value.length > TALK.maxBody) return `Keep it under ${TALK.maxBody} characters.`
  return null
}

export function threadTopic(value: string): ThreadTopic | null {
  if (value === "delay" || value === "shop" || value === "odd" || value === "general" || value === "direct") {
    return value
  }
  return null
}
