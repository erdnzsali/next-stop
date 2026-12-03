import { createContext, useCallback, useContext, useEffect, useRef, useState, type ReactNode } from "react"
import { STATIONS } from "./data.ts"
import { readLang, translate } from "./i18n.tsx"
import { RULES, cleanUsername, emptyState, usernameError, validateReport } from "./logic.ts"
import { PHOTO_BUCKET, compressPhoto, photoFileError, photoPaths, reportPhotoPath, signReportPhotos } from "./photos.ts"
import { supabase } from "./supabase.ts"
import type { AccountRow, AppState, KindId, LedgerEntry, PresentedReport, Reaction, ReportInput, Role, StoredReaction, ThreadPost, ThreadScope, ThreadSummary, ThreadTopic, Voucher } from "./types.ts"
import { KINDS } from "./types.ts"

type Board = {
  ok?: boolean
  error?: string
  earned?: number
  name?: string
  email?: string
  role?: string
  points?: number
  standing?: number
  code?: string
  threadId?: string
  threads?: unknown
  posts?: unknown
  vouchers?: Voucher[]
  lastPostAt?: number
  accounts?: unknown[]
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
  redeem: (offerId: string) => Promise<boolean>
  respond: (reportId: string, reaction: Reaction) => Promise<boolean>
  listThreads: (scope: "station" | "train", stationId: string, line: string, topic: string) => Promise<ThreadSummary[] | null>
  openThread: (input: { scope: "station" | "train"; stationId: string; line: string; topic: string; title: string; body: string }) => Promise<string | null>
  loadThread: (threadId: string) => Promise<ThreadPost[] | null>
  replyThread: (threadId: string, body: string) => Promise<boolean>
  reportReplies: (reportId: string) => Promise<ThreadPost[] | null>
  replyReport: (reportId: string, body: string) => Promise<boolean>
  listMessages: () => Promise<ThreadSummary[] | null>
  openDirect: (username: string, body: string) => Promise<string | null>
  phase: "loading" | "auth" | "board"
  accounts: AccountRow[]
  saveName: (name: string) => Promise<boolean>
  reset: () => Promise<boolean>
  signIn: (email: string, password: string) => Promise<boolean>
  signUp: (email: string, password: string, username: string) => Promise<boolean>
  signOut: () => Promise<void>
  loadAccounts: () => Promise<void>
  setRole: (userId: string, role: Role) => Promise<boolean>
  clearError: () => void
}

const StoreContext = createContext<StoreValue | null>(null)

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object"
}

function explain(message: string): string {
  if (/email not confirmed|confirm your email/i.test(message)) {
    return "Turn off Confirm email in Supabase: Authentication, then Providers, then Email. Then sign in."
  }
  if (/already registered|already been registered/i.test(message)) {
    return "That email already has an account. Sign in instead."
  }
  if (/permission denied for table reports|my_board|schema cache|could not find the function|PGRST202|Bucket not found|row-level security|report-photos/i.test(message)) {
    return "Run supabase/schema.sql in the Supabase SQL editor, then refresh."
  }
  return message
}

function readPresented(value: unknown): PresentedReport | null {
  if (!isRecord(value) || typeof value.id !== "string" || typeof value.stationId !== "string") return null
  const locked = value.locked !== false
  const kind = KINDS.find((item) => item.id === value.kind)?.id ?? null
  const photoCount = typeof value.photoCount === "number"
    ? Math.max(0, Math.min(RULES.maxPhotos, Math.trunc(value.photoCount)))
    : 0
  const base = {
    id: value.id,
    stationId: value.stationId,
    author: typeof value.author === "string" ? value.author : "Traveler",
    createdAt: typeof value.createdAt === "number" ? value.createdAt : Date.now(),
    own: value.own === true,
    sample: value.sample === true,
    photoCount,
    photoUrls: [] as string[],
    usefulCount: typeof value.usefulCount === "number" ? Math.max(0, Math.trunc(value.usefulCount)) : 0,
    misleadingCount: typeof value.misleadingCount === "number" ? Math.max(0, Math.trunc(value.misleadingCount)) : 0,
  }
  if (locked && !base.own) {
    return { ...base, locked: true, kind: null, line: "", delayMin: null, platform: "", text: "", photos: [] }
  }
  return {
    ...base,
    locked: false,
    kind: kind as KindId | null,
    line: typeof value.line === "string" ? value.line : "",
    delayMin: typeof value.delayMin === "number" ? value.delayMin : null,
    platform: typeof value.platform === "string" ? value.platform : "",
    text: typeof value.text === "string" ? value.text : "",
    photos: photoPaths(value.photos),
  }
}

function applyBoard(board: Board): { state: AppState; feed: PresentedReport[] } {
  const unlocks: Record<string, number> = {}
  for (const item of board.unlocks ?? []) {
    if (item.stationId && typeof item.until === "number") unlocks[item.stationId] = item.until
  }
  const actions: AppState["actions"] = {}
  for (const item of board.actions ?? []) {
    if (
      item.reportId
      && (item.reaction === "confirm" || item.reaction === "resolve" || item.reaction === "useful" || item.reaction === "misleading")
    ) {
      actions[item.reportId] = item.reaction as StoredReaction
    }
  }
  const vouchers = (board.vouchers ?? []).flatMap((entry) => {
    if (!entry || typeof entry.id !== "string" || typeof entry.code !== "string") return []
    return [{
      id: entry.id,
      offerId: typeof entry.offerId === "string" ? entry.offerId : "",
      code: entry.code,
      points: typeof entry.points === "number" ? entry.points : 0,
      at: typeof entry.at === "number" ? entry.at : 0,
    }]
  })
  const ledger = (board.ledger ?? []).filter((entry) => entry && typeof entry.id === "string").slice(0, RULES.ledgerLimit)
  return {
    state: {
      version: 1,
      name: typeof board.name === "string" ? board.name : "",
      email: typeof board.email === "string" ? board.email : "",
      role: board.role === "admin" ? "admin" : "user",
      points: typeof board.points === "number" ? Math.max(0, Math.trunc(board.points)) : 0,
      standing: typeof board.standing === "number" ? Math.max(0, Math.trunc(board.standing)) : 0,
      ledger,
      unlocks,
      posts: [],
      actions,
      vouchers,
      lastPostAt: typeof board.lastPostAt === "number" ? board.lastPostAt : 0,
    },
    feed: (board.reports ?? []).flatMap((report) => {
      const parsed = readPresented(report)
      return parsed ? [parsed] : []
    }),
  }
}

function parseAccounts(value: unknown): AccountRow[] {
  if (!Array.isArray(value)) return []
  return value.flatMap((item) => {
    if (!item || typeof item !== "object") return []
    const row = item as Record<string, unknown>
    if (typeof row.id !== "string") return []
    const role: Role = row.role === "admin" ? "admin" : "user"
    return [{
      id: row.id,
      username: typeof row.username === "string" ? row.username : "",
      email: typeof row.email === "string" ? row.email : "",
      role,
      points: typeof row.points === "number" ? row.points : 0,
      standing: typeof row.standing === "number" ? row.standing : 0,
    }]
  })
}

async function sessionUser() {
  if (!supabase) throw new Error("Add NEXT_PUBLIC_SUPABASE_URL and NEXT_PUBLIC_SUPABASE_ANON_KEY, then redeploy.")
  const existing = await supabase.auth.getSession()
  if (existing.error) throw existing.error
  const user = existing.data.session?.user
  if (user?.is_anonymous) {
    await supabase.auth.signOut()
    return null
  }
  return user ?? null
}

async function callBoard(fn: string, args?: Record<string, string>): Promise<Board> {
  if (!supabase) throw new Error("Add NEXT_PUBLIC_SUPABASE_URL and NEXT_PUBLIC_SUPABASE_ANON_KEY, then redeploy.")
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
  const [phase, setPhase] = useState<"loading" | "auth" | "board">("loading")
  const [accounts, setAccounts] = useState<AccountRow[]>([])
  const [bootError, setBootError] = useState("")
  const ticket = useRef(0)
  const busy = useRef(0)
  const boardGen = useRef(0)
  const posting = useRef(false)

  const acceptBoard = useCallback(async (board: Board) => {
    const generation = ++boardGen.current
    const next = applyBoard(board)
    const feedWithPhotos = supabase ? await signReportPhotos(supabase, next.feed) : next.feed
    if (generation !== boardGen.current) return
    setState(next.state)
    setFeed(feedWithPhotos)
    setNow(Date.now())
  }, [])

  const refresh = useCallback(async (quiet: boolean) => {
    if (quiet && busy.current > 0) return
    const id = ++ticket.current
    try {
      const user = await sessionUser()
      if (!user) {
        if (id !== ticket.current) return
        setPhase("auth")
        setReady(false)
        setBootError("")
        return
      }
      const board = await callBoard("my_board")
      if (id !== ticket.current || busy.current > 0) return
      if (board.ok === false) throw new Error(board.error || "The board could not be opened.")
      await acceptBoard(board)
      setPhase("board")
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
      const user = await sessionUser()
      if (!user) {
        setPhase("auth")
        setReady(false)
        setError("Sign in again.")
        return false
      }
      const result = await callBoard(fn, args)
      const board = result.board ?? result
      if (result.ok === false || board.ok === false) {
        setError(result.error || board.error || "That did not work.")
        return false
      }
      ticket.current += 1
      await acceptBoard(board)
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

  async function removeUploaded(paths: string[]) {
    if (!supabase || paths.length === 0) return
    await supabase.storage.from(PHOTO_BUCKET).remove(paths)
  }

  async function postReport(input: ReportInput): Promise<boolean> {
    if (posting.current) return false
    const files = input.photos ?? []
    const localError = validateReport({ ...input, photoCount: files.length }, state, Date.now(), STATIONS)
    if (localError) {
      setError(localError)
      return false
    }
    for (const file of files) {
      const problem = photoFileError(file)
      if (problem) {
        setError(problem)
        return false
      }
    }
    posting.current = true
    const uploaded: string[] = []
    let posted = false
    try {
      const args: Record<string, string> = {
        p_station_id: String(input.stationId ?? ""),
        p_kind: String(input.kind ?? ""),
        p_line: String(input.line ?? ""),
        p_delay_min: input.delayMin == null ? "" : String(input.delayMin),
        p_platform: String(input.platform ?? ""),
        p_note: String(input.note ?? ""),
        p_author_name: String(input.name ?? ""),
      }
      if (files.length > 0) {
        if (!supabase) throw new Error("Add NEXT_PUBLIC_SUPABASE_URL and NEXT_PUBLIC_SUPABASE_ANON_KEY, then redeploy.")
        const user = await sessionUser()
        if (!user) {
          setPhase("auth")
          setReady(false)
          setError("Sign in again.")
          return false
        }
        const reportId = crypto.randomUUID()
        const prepared: Blob[] = []
        for (const file of files) prepared.push(await compressPhoto(file))
        for (let index = 0; index < prepared.length; index += 1) {
          const path = reportPhotoPath(user.id, reportId, index)
          const saved = await supabase.storage.from(PHOTO_BUCKET).upload(path, prepared[index], {
            contentType: "image/jpeg",
            upsert: false,
          })
          if (saved.error) throw new Error(explain(saved.error.message))
          uploaded.push(path)
        }
        args.p_report_id = reportId
        args.p_photo_count = String(files.length)
      }
      posted = await mutate("post_report", args, (board) => translate(readLang(), "toast.earned", { n: board.earned ?? 0 }))
      return posted
    } catch (caught) {
      setError(explain(caught instanceof Error ? caught.message : "That photo could not be posted."))
      return false
    } finally {
      if (!posted) {
        try {
          await removeUploaded(uploaded)
        } catch {
          // The report was not saved. A leftover photo is removed on the next reset.
        }
      }
      posting.current = false
    }
  }

  function redeem(offerId: string): Promise<boolean> {
    return mutate("redeem_discount", { p_offer_id: offerId }, (board) => (
      translate(readLang(), "toast.discount", { code: board.code ?? "" })
    ))
  }

  function respond(reportId: string, reaction: Reaction): Promise<boolean> {
    return mutate("react_to_report", { p_report_id: reportId, p_reaction: reaction }, (board) => {
      if (reaction === "misleading") return translate(readLang(), "toast.misleading")
      const earned = board.earned ?? 0
      if (earned <= 0) return translate(readLang(), "toast.usefulSample")
      return translate(readLang(), "toast.useful", { n: earned })
    })
  }

  function isTopic(value: string): value is ThreadTopic {
    return value === "delay" || value === "shop" || value === "odd" || value === "general" || value === "direct"
  }

  function isScope(value: string): value is ThreadScope {
    return value === "report" || value === "train" || value === "station" || value === "direct"
  }

  function readThreads(value: unknown): ThreadSummary[] {
    if (!Array.isArray(value)) return []
    return value.flatMap((item) => {
      if (!isRecord(item) || typeof item.id !== "string") return []
      const scope = typeof item.scope === "string" && isScope(item.scope) ? item.scope : "station"
      const topic = typeof item.topic === "string" && isTopic(item.topic) ? item.topic : "general"
      return [{
        id: item.id,
        scope,
        stationId: typeof item.stationId === "string" ? item.stationId : "",
        reportId: typeof item.reportId === "string" ? item.reportId : "",
        line: typeof item.line === "string" ? item.line : "",
        topic,
        title: typeof item.title === "string" ? item.title : "",
        author: typeof item.author === "string" ? item.author : "",
        createdAt: typeof item.createdAt === "number" ? item.createdAt : 0,
        updatedAt: typeof item.updatedAt === "number" ? item.updatedAt : 0,
        replies: typeof item.replies === "number" ? item.replies : 0,
      }]
    })
  }

  function readPosts(value: unknown): ThreadPost[] {
    if (!Array.isArray(value)) return []
    return value.flatMap((item) => {
      if (!isRecord(item) || typeof item.id !== "string") return []
      return [{
        id: item.id,
        author: typeof item.author === "string" ? item.author : "",
        body: typeof item.body === "string" ? item.body : "",
        createdAt: typeof item.createdAt === "number" ? item.createdAt : 0,
        own: item.own === true,
      }]
    })
  }

  async function readTalk(fn: string, args?: Record<string, string>): Promise<Record<string, unknown> | null> {
    try {
      const user = await sessionUser()
      if (!user) {
        setPhase("auth")
        setReady(false)
        setError("Sign in again.")
        return null
      }
      const result = await callBoard(fn, args)
      if (result.ok === false) {
        setError(result.error || "That thread could not be opened.")
        return null
      }
      setError("")
      return result
    } catch (caught) {
      setError(explain(caught instanceof Error ? caught.message : "That thread could not be opened."))
      return null
    }
  }

  async function listThreads(scope: "station" | "train", stationId: string, line: string, topic: string): Promise<ThreadSummary[] | null> {
    const result = await readTalk("list_threads", {
      p_scope: scope,
      p_station_id: stationId,
      p_line: line,
      p_topic: topic,
    })
    return result ? readThreads(result.threads) : null
  }

  async function openThread(input: { scope: "station" | "train"; stationId: string; line: string; topic: string; title: string; body: string }): Promise<string | null> {
    const result = await readTalk("open_thread", {
      p_scope: input.scope,
      p_station_id: input.stationId,
      p_line: input.line,
      p_topic: input.topic,
      p_title: input.title,
      p_body: input.body,
    })
    if (!result) return null
    setToast(translate(readLang(), "toast.thread"))
    return typeof result.threadId === "string" ? result.threadId : ""
  }

  async function loadThread(threadId: string): Promise<ThreadPost[] | null> {
    const result = await readTalk("thread_page", { p_thread_id: threadId })
    return result ? readPosts(result.posts) : null
  }

  async function replyThread(threadId: string, body: string): Promise<boolean> {
    const result = await readTalk("reply_thread", { p_thread_id: threadId, p_body: body })
    if (!result) return false
    setToast(translate(readLang(), "toast.reply"))
    return true
  }

  async function reportReplies(reportId: string): Promise<ThreadPost[] | null> {
    const result = await readTalk("report_replies", { p_report_id: reportId })
    return result ? readPosts(result.posts) : null
  }

  async function replyReport(reportId: string, body: string): Promise<boolean> {
    const result = await readTalk("reply_report", { p_report_id: reportId, p_body: body })
    if (!result) return false
    setToast(translate(readLang(), "toast.reply"))
    return true
  }

  async function listMessages(): Promise<ThreadSummary[] | null> {
    const result = await readTalk("list_messages")
    return result ? readThreads(result.threads) : null
  }

  async function openDirect(username: string, body: string): Promise<string | null> {
    const result = await readTalk("open_direct", { p_username: username, p_body: body })
    if (!result) return null
    setToast(translate(readLang(), "toast.direct"))
    return typeof result.threadId === "string" ? result.threadId : ""
  }

  function saveName(name: string): Promise<boolean> {
    const handle = cleanUsername(name)
    const problem = usernameError(handle)
    if (problem) {
      setError(problem)
      return Promise.resolve(false)
    }
    return mutate("save_name", { p_author_name: handle }, () => translate(readLang(), "toast.username"))
  }

  function reset(): Promise<boolean> {
    return mutate("reset_account", undefined, () => translate(readLang(), "toast.reset"))
  }

  async function signIn(email: string, password: string): Promise<boolean> {
    if (!supabase) {
      setError("Add NEXT_PUBLIC_SUPABASE_URL and NEXT_PUBLIC_SUPABASE_ANON_KEY, then redeploy.")
      return false
    }
    const { error: authError } = await supabase.auth.signInWithPassword({
      email: email.trim(),
      password,
    })
    if (authError) {
      setError(explain(authError.message))
      return false
    }
    setError("")
    await refresh(false)
    return true
  }

  async function signUp(email: string, password: string, username: string): Promise<boolean> {
    if (!supabase) {
      setError("Add NEXT_PUBLIC_SUPABASE_URL and NEXT_PUBLIC_SUPABASE_ANON_KEY, then redeploy.")
      return false
    }
    const handle = cleanUsername(username)
    const problem = usernameError(handle)
    if (problem) {
      setError(problem)
      return false
    }
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email.trim())) {
      setError("Enter a valid email.")
      return false
    }
    if (password.length < 6) {
      setError("Use a password of at least 6 characters.")
      return false
    }
    const created = await supabase.auth.signUp({
      email: email.trim(),
      password,
      options: { data: { username: handle } },
    })
    if (created.error) {
      setError(explain(created.error.message))
      return false
    }
    if (!created.data.session) {
      const signed = await supabase.auth.signInWithPassword({ email: email.trim(), password })
      if (signed.error) {
        setError(explain(signed.error.message))
        return false
      }
    }
    setError("")
    await refresh(false)
    return true
  }

  async function signOut(): Promise<void> {
    if (supabase) await supabase.auth.signOut()
    setState(emptyState())
    setFeed([])
    setAccounts([])
    setReady(false)
    setPhase("auth")
    setError("")
  }

  const loadAccounts = useCallback(async (): Promise<void> => {
    try {
      const result = await callBoard("list_accounts")
      if (result.ok === false) {
        setError(result.error || "Admins only.")
        setAccounts([])
        return
      }
      setAccounts(parseAccounts(result.accounts))
      setError("")
    } catch (caught) {
      setError(explain(caught instanceof Error ? caught.message : "The account list failed."))
    }
  }, [])

  async function setRole(userId: string, role: Role): Promise<boolean> {
    try {
      const result = await callBoard("set_account_role", { p_user_id: userId, p_role: role })
      if (result.ok === false) {
        setError(result.error || "That role change failed.")
        return false
      }
      setAccounts(parseAccounts(result.accounts))
      if (result.board && result.board.ok !== false) await acceptBoard(result.board)
      setError("")
      setToast(translate(readLang(), role === "admin" ? "toast.admin" : "toast.user"))
      return true
    } catch (caught) {
      setError(explain(caught instanceof Error ? caught.message : "That role change failed."))
      return false
    }
  }

  const value: StoreValue = {
    state,
    feed,
    now,
    toast,
    error,
    ready,
    phase,
    accounts,
    bootError,
    postReport,
    redeem,
    respond,
    listThreads,
    openThread,
    loadThread,
    replyThread,
    reportReplies,
    replyReport,
    listMessages,
    openDirect,
    saveName,
    reset,
    signIn,
    signUp,
    signOut,
    loadAccounts,
    setRole,
    clearError,
  }

  return <StoreContext.Provider value={value}>{children}</StoreContext.Provider>
}

export function useStore(): StoreValue {
  const value = useContext(StoreContext)
  if (!value) throw new Error("useStore must be used within StoreProvider")
  return value
}
