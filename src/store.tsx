import { createContext, useCallback, useContext, useEffect, useState, type ReactNode } from "react"
import { SEED, STATIONS } from "./data.ts"
import {
  UNLOCK_HOURS,
  addReport,
  applyReaction,
  emptyState,
  loadState,
  rename,
  stationReports,
  unlockStation,
} from "./logic.ts"
import type { AppState, Reaction, ReportInput } from "./types.ts"

export const STORAGE_KEY = "next-stop.v1"

type StoreValue = {
  state: AppState
  now: number
  toast: string
  error: string
  postReport: (input: ReportInput) => boolean
  openStation: (stationId: string) => boolean
  respond: (stationId: string, reportId: string, reaction: Reaction) => boolean
  saveName: (name: string) => boolean
  reset: () => void
  clearError: () => void
}

const StoreContext = createContext<StoreValue | null>(null)

function readStored(): AppState {
  try {
    return loadState(localStorage.getItem(STORAGE_KEY))
  } catch {
    return emptyState()
  }
}

function persist(next: AppState) {
  try {
    localStorage.setItem(STORAGE_KEY, JSON.stringify(next))
  } catch {
    // The board still works for this visit when storage is blocked.
  }
}

export function StoreProvider({ children }: { children: ReactNode }) {
  const [state, setState] = useState<AppState>(readStored)
  const [now, setNow] = useState(() => Date.now())
  const [toast, setToast] = useState("")
  const [error, setError] = useState("")

  useEffect(() => {
    persist(state)
  }, [state])

  useEffect(() => {
    if (!toast) return
    const id = window.setTimeout(() => setToast(""), 4200)
    return () => window.clearTimeout(id)
  }, [toast])

  useEffect(() => {
    const id = window.setInterval(() => setNow(Date.now()), 30_000)
    return () => window.clearInterval(id)
  }, [])

  const clearError = useCallback(() => setError(""), [])

  function commit(next: AppState, message: string) {
    persist(next)
    setState(next)
    setNow(Date.now())
    setError("")
    setToast(message)
  }

  function postReport(input: ReportInput): boolean {
    const at = Date.now()
    const result = addReport(state, { ...input, id: `user-${crypto.randomUUID()}` }, at, STATIONS)
    if (!result.ok) {
      setError(result.error)
      return false
    }
    commit(result.state, `You earned ${result.earned} points.`)
    return true
  }

  function openStation(stationId: string): boolean {
    const at = Date.now()
    const result = unlockStation(state, stationId, at, STATIONS)
    if (!result.ok) {
      setError(result.error)
      return false
    }
    commit(result.state, `Opened for ${UNLOCK_HOURS} hours.`)
    return true
  }

  function respond(stationId: string, reportId: string, reaction: Reaction): boolean {
    const at = Date.now()
    const report = stationReports(stationId, SEED, state, at).find((item) => item.id === reportId) ?? null
    const result = applyReaction(state, report, reaction, at, STATIONS)
    if (!result.ok) {
      setError(result.error)
      return false
    }
    const verb = reaction === "confirm" ? "Confirmed" : "Marked resolved"
    commit(result.state, `${verb}. +${result.earned} points.`)
    return true
  }

  function saveName(name: string): boolean {
    const result = rename(state, name)
    if (!result.ok) {
      setError(result.error)
      return false
    }
    commit(result.state, "Name saved.")
    return true
  }

  function reset() {
    commit(emptyState(), "This browser is reset.")
  }

  const value: StoreValue = {
    state,
    now,
    toast,
    error,
    postReport,
    openStation,
    respond,
    saveName,
    reset,
    clearError,
  }

  return <StoreContext.Provider value={value}>{children}</StoreContext.Provider>
}

export function useStore(): StoreValue {
  const value = useContext(StoreContext)
  if (!value) throw new Error("useStore must be used within StoreProvider")
  return value
}
