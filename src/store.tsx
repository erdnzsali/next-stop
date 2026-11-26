import { createContext, useCallback, useContext, useEffect, useRef, useState, type ReactNode } from "react"
import { STATIONS } from "./data.ts"
import { RULES, UNLOCK_HOURS, emptyState, validateReport } from "./logic.ts"
import { supabase } from "./supabase.ts"
import type { AppState, KindId, LedgerEntry, PresentedReport, Reaction, ReportInput } from "./types.ts"
import { KINDS } from "./types.ts"

type Board = {
  ok?: boolean
  error?: string
  earned?: number
  name?: string
  points?: number
  lastPostAt?: number
  ledger?: LedgerEntry[]
  unlocks?: { stationId?: string; until?: number }[]
  actions?: { reportId?: string; reaction?: string }[]
  reports?: PresentedReport[]
  board?: Board
}

type StoreValue = {
  state: AppState
  feed: PresentedReport[]
  now: number
  toast: string
  error: string
  ready: boolean
  bootError: string
  postReport: (input: ReportInput) => Promise<boolean>
  openStation: (stationId: string) => Promise<boolean>
  respond: (reportId: string, reaction: Reaction) => Promise<boolean>
  saveName: (name: string) => Promise<boolean>
  reset: () => Promise<boolean>
  clearError: () => void
}

const StoreContext = createContext<StoreValue | null>(null)

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object"
}

function explain(message: string): string {
  if (/anonymous/i.test(message)) {
    return "Turn on anonymous sign-ins in Supabase: Authentication, then Providers, then Anonymous."
  }
  if (/my_board|schema cache|could not find the function|PGRST202/i.test(message)) {
    return "Run supabase/schema.sql in the Supabase SQL editor, then refresh."
  }
  return message
}

function readPresented(value: unknown): PresentedReport | null {
  if (!isRecord(value) || typeof value.id !== "string" || typeof value.stationId !== "string") return null
  const locked = value.locked !== false
  const kind = KINDS.find((item) => item.id === value.kind)?.id ?? null
  const base = {
    id: value.id,
    stationId: value.stationId,
    author: typeof value.author === "string" ? value.author : "Traveler",
    createdAt: typeof value.createdAt === "number" ? value.createdAt : Date.now(),
    own: value.own === true,
    sample: value.sample === true,
  }
  if (locked && !base.own) {
    return { ...base, locked: true, kind: null, line: "", delayMin: null, platform: "", text: "" }
  }
  return {
    ...base,
    locked: false,
    kind: kind as KindId | null,
    line: typeof value.line === "string" ? value.line : "",
    delayMin: typeof value.delayMin === "number" ? value.delayMin : null,
    platform: typeof value.platform === "string" ? value.platform : "",
    text: typeof value.text === "string" ? value.text : "",
  }
}

function applyBoard(board: Board): { state: AppState; feed: PresentedReport[] } {
  const unlocks: Record<string, number> = {}
  for (const item of board.unlocks ?? []) {
    if (item.stationId && typeof item.until === "number") unlocks[item.stationId] = item.until
  }
  const actions: AppState["actions"] = {}
  for (const item of board.actions ?? []) {
    if (item.reportId && (item.reaction === "confirm" || item.reaction === "resolve")) {
      actions[item.reportId] = item.reaction
    }
  }
  const ledger = (board.ledger ?? []).filter((entry) => entry && typeof entry.id === "string").slice(0, RULES.ledgerLimit)
  return {
    state: {
      version: 1,
      name: typeof board.name === "string" ? board.name : "",
      points: typeof board.points === "number" ? Math.max(0, Math.trunc(board.points)) : 0,
      ledger,
      unlocks,
      posts: [],
      actions,
      lastPostAt: typeof board.lastPostAt === "number" ? board.lastPostAt : 0,
    },
    feed: (board.reports ?? []).flatMap((report) => {
      const parsed = readPresented(report)
      return parsed ? [parsed] : []
    }),
  }
}

async function ensureSession() {
  if (!supabase) throw new Error("Add VITE_SUPABASE_URL and VITE_SUPABASE_ANON_KEY, then redeploy.")
  const existing = await supabase.auth.getSession()
  if (existing.error) throw existing.error
  if (existing.data.session) return
  const created = await supabase.auth.signInAnonymously()
  if (created.error) throw created.error
  if (!created.data.session) throw new Error("Sign in failed. Refresh and try again.")
}

async function callBoard(fn: string, args?: Record<string, string>): Promise<Board> {
  if (!supabase) throw new Error("Add VITE_SUPABASE_URL and VITE_SUPABASE_ANON_KEY, then redeploy.")
  const { data, error } = args ? await supabase.rpc(fn, args) : await supabase.rpc(fn)
  if (error) throw new Error(explain(error.message))
  if (!isRecord(data)) throw new Error("The board returned an unexpected response.")
  return data as Board
}

export function StoreProvider({ children }: { children: ReactNode }) {
  const [state, setState] = useState<AppState>(emptyState)
  const [feed, setFeed] = useState<PresentedReport[]>([])
  const [now, setNow] = useState(() => Date.now())
  const [toast, setToast] = useState("")
  const [error, setError] = useState("")
  const [ready, setReady] = useState(false)
  const [bootError, setBootError] = useState("")
  const ticket = useRef(0)
  const busy = useRef(0)

  const acceptBoard = useCallback((board: Board) => {
    const next = applyBoard(board)
    setState(next.state)
    setFeed(next.feed)
    setNow(Date.now())
  }, [])

  const refresh = useCallback(async (quiet: boolean) => {
    if (quiet && busy.current > 0) return
    const id = ++ticket.current
    try {
      await ensureSession()
      const board = await callBoard("my_board")
      if (id !== ticket.current || busy.current > 0) return
      if (board.ok === false) throw new Error(board.error || "The board could not be opened.")
      acceptBoard(board)
      setReady(true)
      setBootError("")
    } catch (caught) {
      if (id !== ticket.current) return
      const message = explain(caught instanceof Error ? caught.message : "The board could not be opened.")
      if (quiet) setError(message)
      else setBootError(message)
    }
  }, [acceptBoard])

  useEffect(() => {
    void refresh(false)
  }, [refresh])

  useEffect(() => {
    if (!toast) return
    const id = window.setTimeout(() => setToast(""), 4200)
    return () => window.clearTimeout(id)
  }, [toast])

  useEffect(() => {
    const id = window.setInterval(() => {
      setNow(Date.now())
      void refresh(true)
    }, 30_000)
    return () => window.clearInterval(id)
  }, [refresh])

  const clearError = useCallback(() => setError(""), [])

  async function mutate(fn: string, args: Record<string, string> | undefined, success: (board: Board) => string): Promise<boolean> {
    busy.current += 1
    try {
      await ensureSession()
      const result = await callBoard(fn, args)
      const board = result.board ?? result
      if (result.ok === false || board.ok === false) {
        setError(result.error || board.error || "That did not work.")
        return false
      }
      ticket.current += 1
      acceptBoard(board)
      setError("")
      setToast(success(result))
      return true
    } catch (caught) {
      setError(explain(caught instanceof Error ? caught.message : "That did not work."))
      return false
    } finally {
      busy.current -= 1
    }
  }

  async function postReport(input: ReportInput): Promise<boolean> {
    const localError = validateReport(input, state, Date.now(), STATIONS)
    if (localError) {
      setError(localError)
      return false
    }
    return mutate("post_report", {
      p_station_id: String(input.stationId ?? ""),
      p_kind: String(input.kind ?? ""),
      p_line: String(input.line ?? ""),
      p_delay_min: input.delayMin == null ? "" : String(input.delayMin),
      p_platform: String(input.platform ?? ""),
      p_note: String(input.note ?? ""),
      p_author_name: String(input.name ?? ""),
    }, (board) => `You earned ${board.earned ?? 0} points.`)
  }

  function openStation(stationId: string): Promise<boolean> {
    return mutate("unlock_station", { p_station_id: stationId }, () => `Opened for ${UNLOCK_HOURS} hours.`)
  }

  function respond(reportId: string, reaction: Reaction): Promise<boolean> {
    return mutate("react_to_report", { p_report_id: reportId, p_reaction: reaction }, (board) => {
      const verb = reaction === "confirm" ? "Confirmed" : "Marked resolved"
      return `${verb}. +${board.earned ?? 0} points.`
    })
  }

  function saveName(name: string): Promise<boolean> {
    return mutate("save_name", { p_author_name: name }, () => "Name saved.")
  }

  function reset(): Promise<boolean> {
    return mutate("reset_account", undefined, () => "Your points and posts are erased.")
  }

  const value: StoreValue = {
    state,
    feed,
    now,
    toast,
    error,
    ready,
    bootError,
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
