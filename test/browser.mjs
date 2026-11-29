import { spawn } from "node:child_process"
import { existsSync, rmSync, writeFileSync } from "node:fs"
import net from "node:net"
import { dirname, resolve } from "node:path"
import { fileURLToPath } from "node:url"

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..")
const chromeBin = ["/snap/bin/chromium", "/usr/bin/chromium", "/usr/bin/chromium-browser"].find((path) => existsSync(path))
if (!chromeBin) {
  console.error("No Chromium binary found")
  process.exit(1)
}

const secret = "late inbound set"
const hamburgSecret = "First two coaches are packed"
const ownNote = "Hello <img src=x onerror=alert(1)> there now"
const shots = []
let serverLog = ""

function freePort() {
  return new Promise((resolvePort, reject) => {
    const server = net.createServer()
    server.listen(0, "127.0.0.1", () => {
      const address = server.address()
      const port = typeof address === "object" && address ? address.port : 0
      server.close((error) => (error ? reject(error) : resolvePort(port)))
    })
  })
}

class Cdp {
  constructor(wsUrl) {
    this.ws = new WebSocket(wsUrl)
    this.next = 0
    this.pending = new Map()
    this.errors = []
    this.opened = new Promise((resolveOpen, rejectOpen) => {
      this.ws.addEventListener("open", resolveOpen)
      this.ws.addEventListener("error", () => rejectOpen(new Error("Chrome websocket failed")))
    })
    this.ws.addEventListener("message", (event) => {
      const message = JSON.parse(event.data)
      if (message.method === "Runtime.exceptionThrown") {
        const details = message.params.exceptionDetails
        this.errors.push(details.exception?.description || details.text || "page exception")
      }
      if (message.method === "Runtime.consoleAPICalled" && message.params.type === "error") {
        this.errors.push(message.params.args.map((arg) => arg.value || arg.description || "").join(" "))
      }
      if (message.id && this.pending.has(message.id)) {
        const pending = this.pending.get(message.id)
        this.pending.delete(message.id)
        if (message.error) pending.reject(new Error(message.error.message))
        else pending.resolve(message.result)
      }
    })
  }

  async send(method, params = {}) {
    await this.opened
    const id = ++this.next
    this.ws.send(JSON.stringify({ id, method, params }))
    return new Promise((resolveResult, rejectResult) => {
      this.pending.set(id, { resolve: resolveResult, reject: rejectResult })
    })
  }
}

let server
let chrome
let cdp
let profile = ""

function safeKill(child, signal = "SIGTERM") {
  if (!child?.pid) return
  try {
    process.kill(child.pid, signal)
  } catch {
    // The preview server may already be gone.
  }
}

let shuttingDown = false

async function shutdown(code) {
  if (shuttingDown) return
  shuttingDown = true
  clearTimeout(timer)
  if (cdp) {
    await Promise.race([
      cdp.send("Browser.close").catch(() => {}),
      new Promise((resolveClose) => setTimeout(resolveClose, 1500)),
    ])
    try { cdp.ws.close() } catch { /* socket already closed */ }
    cdp = undefined
  }
  safeKill(server, "SIGTERM")
  await new Promise((resolveWait) => setTimeout(resolveWait, 400))
  safeKill(server, "SIGKILL")
  if (profile) rmSync(profile, { recursive: true, force: true })
  process.exit(code)
}

async function evaluate(expression) {
  try {
    const response = await cdp.send("Runtime.evaluate", {
      expression,
      returnByValue: true,
      awaitPromise: true,
    })
    if (response.exceptionDetails) {
      const text = `${response.exceptionDetails.text || ""} ${response.exceptionDetails.exception?.description || ""}`
      if (/context|destroyed|navigation/i.test(text)) return undefined
      throw new Error(text.trim() || "evaluate failed")
    }
    return response.result?.value
  } catch (error) {
    if (/context|destroyed|navigation/i.test(String(error))) return undefined
    throw error
  }
}

async function waitFor(expression, label = expression) {
  const start = Date.now()
  while (Date.now() - start < 15000) {
    if (await evaluate(`Boolean(${expression})`)) return
    await new Promise((resolveWait) => setTimeout(resolveWait, 40))
  }
  const text = await evaluate("document.body ? document.body.innerText.slice(0, 700) : ''")
  throw new Error(`Timed out waiting for ${label}\n${text}`)
}

async function click(selector) {
  const found = await evaluate(`(() => {
    const el = document.querySelector(${JSON.stringify(selector)})
    if (!el) return false
    el.click()
    return true
  })()`)
  if (!found) throw new Error(`Missing ${selector}`)
}

async function shot(name) {
  const { data } = await cdp.send("Page.captureScreenshot", { format: "png" })
  const path = `/tmp/next-stop-${name}.png`
  writeFileSync(path, Buffer.from(data, "base64"))
  shots.push(path)
}

async function overflow() {
  const info = await evaluate("({ sw: document.documentElement.scrollWidth, cw: document.documentElement.clientWidth })")
  if (info.sw > info.cw + 1) throw new Error(`Horizontal overflow ${info.sw} > ${info.cw}`)
}

async function setViewport(width, height) {
  await cdp.send("Emulation.setDeviceMetricsOverride", {
    width,
    height,
    deviceScaleFactor: 1,
    mobile: width < 700,
  })
}

async function waitForPreview(url) {
  for (let attempt = 0; attempt < 80; attempt += 1) {
    try {
      const response = await fetch(url)
      if (response.ok) return
    } catch {
      // The preview process is still binding the port.
    }
    await new Promise((resolveWait) => setTimeout(resolveWait, 150))
  }
  throw new Error(`Preview did not start\n${serverLog.slice(-2000)}`)
}

async function main() {
  const port = await freePort()
  const debugPort = await freePort()
  const nextBin = resolve(root, "node_modules/.bin/next")
  server = spawn(nextBin, ["start", "--hostname", "127.0.0.1", "--port", String(port)], {
    cwd: root,
    stdio: ["ignore", "pipe", "pipe"],
  })
  server.on("error", (error) => {
    serverLog += `${error.message}\n`
  })
  server.stdout.on("data", (chunk) => { serverLog += chunk })
  server.stderr.on("data", (chunk) => { serverLog += chunk })
  const url = `http://127.0.0.1:${port}/`
  await waitForPreview(url)

  async function go(path) {
    await cdp.send("Page.navigate", { url: new URL(path, url).href })
  }

  profile = `/tmp/next-stop-chrome-${debugPort}`
  chrome = spawn(chromeBin, [
    "--headless=new",
    "--disable-gpu",
    "--no-sandbox",
    "--disable-dev-shm-usage",
    `--remote-debugging-port=${debugPort}`,
    `--user-data-dir=${profile}`,
    "--noerrdialogs",
    "--no-first-run",
    "--ozone-platform=headless",
    "about:blank",
  ], { stdio: "ignore" })
  chrome.on("error", () => {})

  let version
  for (let attempt = 0; attempt < 80; attempt += 1) {
    try {
      const response = await fetch(`http://127.0.0.1:${debugPort}/json/version`)
      if (response.ok) {
        version = await response.json()
        break
      }
    } catch {
      await new Promise((resolveWait) => setTimeout(resolveWait, 150))
    }
  }
  if (!version) throw new Error("Chromium did not open a debugging port")

  const targets = await (await fetch(`http://127.0.0.1:${debugPort}/json`)).json()
  const page = targets.find((target) => target.type === "page")
  cdp = new Cdp(page.webSocketDebuggerUrl)
  await cdp.send("Page.enable")
  await cdp.send("Runtime.enable")
  await cdp.send("Console.enable")
  await setViewport(1280, 800)
  await cdp.send("Page.navigate", { url })
  await waitFor("document.querySelector('#auth-form, #balance, [role=\"alert\"]')", "app shell")
  await evaluate("localStorage.clear()")
  await cdp.send("Page.reload", { ignoreCache: true })
  await waitFor("document.querySelector('#auth-form')", "sign up")
  await evaluate(`(() => {
    localStorage.setItem("theme", "light")
    document.documentElement.dataset.theme = "light"
    window.dispatchEvent(new Event("themechange"))
  })()`)
  await waitFor("document.querySelector('[data-action=\"theme\"]').textContent === 'Dark'", "dark control")
  await click('[data-action="theme"]')
  await waitFor("document.documentElement.dataset.theme === 'dark'", "dark theme")
  const darkBg = await evaluate("getComputedStyle(document.body).backgroundColor")
  if (darkBg === "rgb(230, 222, 206)") throw new Error("Dark mode kept the paper background")
  await click('[data-action="theme"]')
  await waitFor("document.documentElement.dataset.theme === 'light'", "light theme")
  const stamp = Date.now().toString(36).slice(-8)
  const username = `ada${stamp}`.slice(0, 20)
  const email = `${username}@gmail.com`
  await evaluate(`(() => {
    const set = (id, value) => { document.getElementById(id).value = value }
    set("email", ${JSON.stringify(email)})
    set("password", "station-30")
    set("username", ${JSON.stringify(username)})
    document.querySelector("#auth-form").requestSubmit()
  })()`)
  await waitFor("document.querySelector('#balance')?.dataset.points === '30'", "fresh balance")

  await waitFor("document.querySelector('[data-map=\"stations\"] .leaflet-container, [data-map=\"stations\"].leaflet-container')", "map")
  await waitFor("document.querySelector('.marker-cluster, .station-dot')", "map stations")
  const stationCount = await evaluate("document.querySelectorAll('[data-station]').length")
  if (stationCount < 36 || stationCount > 48) throw new Error(`Expected the major-station list, saw ${stationCount}`)
  const homeText = await evaluate("document.body.innerText")
  if (!homeText.includes("30 minutes")) throw new Error("Home does not say the unlock lasts 30 minutes")
  if (homeText.includes("6 hours")) throw new Error("Home still says six hours")
  if (/\bFlixBus\b/.test(homeText)) throw new Error("Home board mentions FlixBus")
  const attribution = await evaluate("document.querySelector('.leaflet-control-attribution')?.textContent || ''")
  if (!attribution.includes("OpenStreetMap")) throw new Error("Map is missing the OpenStreetMap attribution")
  await overflow()
  await shot("home")

  await click('a[data-station="8002549"]')
  await waitFor("document.querySelector('h1')?.textContent === 'Hamburg Hbf'", "Hamburg from the list")
  await click('a[href="/"]')
  await waitFor("document.querySelector('[data-station=\"8011160\"]')", "home list")
  await click('a[data-station="8011160"]')
  await waitFor("document.querySelector('h1')?.textContent === 'Berlin Hauptbahnhof'", "Berlin station")
  const lockedText = await evaluate("document.body.innerText")
  if (lockedText.includes(secret) || lockedText.includes("ICE 573")) {
    throw new Error("Locked station exposed report details")
  }
  const lockedCount = await evaluate("document.querySelectorAll('[data-locked=\"true\"]').length")
  if (lockedCount < 1) throw new Error("Expected locked cards")
  const disabled = await evaluate("document.querySelector('[data-action=\"ask-unlock\"]').disabled")
  if (disabled) throw new Error("Unlock should be available with the starting 30 points")
  await shot("locked")

  await click('a[href="/post?station=8011160"]')
  await waitFor("document.querySelector('#composer')", "composer")
  const photoInput = await evaluate("document.querySelector('#photos')?.type || ''")
  if (photoInput !== "file") throw new Error("Composer is missing the photo picker")
  await evaluate(`(() => {
    const set = (id, value) => { document.getElementById(id).value = value }
    set("station", "8011160")
    set("kind", "delay")
    set("line", "ICE 100")
    set("delay", "18")
    set("platform", "12")
    set("note", ${JSON.stringify(ownNote)})
    document.querySelector("#composer").requestSubmit()
  })()`)
  await waitFor("document.querySelector('[data-own=\"true\"] .body')", "own report")
  const own = await evaluate("document.querySelector('[data-own=\"true\"] .body').textContent")
  if (!own.includes("<img")) throw new Error("Own note was not shown as text")
  if (await evaluate("Boolean(document.querySelector('#feed img'))")) {
    throw new Error("Report HTML was injected")
  }
  if ((await evaluate("document.body.innerText")).includes(secret)) {
    throw new Error("Posting revealed other reports")
  }
  const earned = await evaluate("document.querySelector('#balance').dataset.points")
  if (earned !== "42") throw new Error(`Expected 42 points, saw ${earned}`)
  if (await evaluate("document.querySelector('[data-action=\"ask-unlock\"]').disabled")) {
    throw new Error("Unlock should be available after a full report")
  }

  await click('[data-action="ask-unlock"]')
  await waitFor("document.querySelector('[data-action=\"spend\"]')", "spend confirm")
  await click('[data-action="spend"]')
  await waitFor(`document.body.innerText.includes(${JSON.stringify(secret)})`, "unlocked text")
  const afterSpend = await evaluate("document.querySelector('#balance').dataset.points")
  if (afterSpend !== "34") throw new Error(`Expected 34 points after unlock, saw ${afterSpend}`)
  if ((await evaluate("document.body.innerText")).includes("ICE 573") === false) {
    throw new Error("Unlocked station hid the line")
  }
  await shot("open")

  await click('[data-reaction="confirm"]')
  await waitFor("document.body.innerText.includes('You confirmed this')", "confirmation")
  if ((await evaluate("document.querySelector('#balance').dataset.points")) !== "36") {
    throw new Error("Confirming a report should add 2 points")
  }

  await cdp.send("Page.reload", { ignoreCache: true })
  await waitFor(`document.body.innerText.includes(${JSON.stringify(secret)})`, "persisted unlock")
  if ((await evaluate("document.querySelector('#balance').dataset.points")) !== "36") {
    throw new Error("Points did not persist")
  }
  if (!(await evaluate("document.body.innerText.includes('You confirmed this')"))) {
    throw new Error("Confirmation did not persist")
  }

  await go("/station/8002549")
  await waitFor("document.querySelector('h1')?.textContent === 'Hamburg Hbf'", "second station")
  if ((await evaluate("document.body.innerText")).includes(hamburgSecret)) {
    throw new Error("A station you cannot afford revealed a locked report")
  }
  if (await evaluate("document.querySelector('[data-action=\"ask-unlock\"]').disabled")) {
    throw new Error("The next station should still be affordable")
  }

  await go("/station/berlin-zob")
  await waitFor("document.querySelector('h1')?.textContent === 'Unknown station'", "removed bus stop")
  if (await evaluate("document.querySelector('[data-action=\"ask-unlock\"]')")) {
    throw new Error("An unknown stop should not offer an unlock")
  }
  const unknownText = await evaluate("document.body.innerText")
  if (/\bBus\b|\bZOB\b|FlixBus/.test(unknownText) || unknownText.includes(secret)) {
    throw new Error("Unknown stop exposed a bus label or a locked report")
  }

  await go("/")
  await waitFor("document.querySelector('#search')", "search")
  await evaluate(`(() => {
    const input = document.querySelector("#search")
    input.value = "qqqqqqqq"
    input.dispatchEvent(new Event("input", { bubbles: true }))
  })()`)
  await waitFor("document.querySelectorAll('[data-station]').length === 0", "empty filter")
  await evaluate(`(() => {
    const input = document.querySelector("#search")
    input.value = "altona"
    input.dispatchEvent(new Event("input", { bubbles: true }))
  })()`)
  await waitFor("[...document.querySelectorAll('[data-station]')].map((el) => el.dataset.station).join() === '8002553'", "altona filter")

  await go("/wallet")
  await waitFor("document.querySelector('#ledger')", "ledger")
  const wallet = await evaluate("document.body.innerText")
  if (!wallet.includes("Reported at Berlin Hauptbahnhof") || !wallet.includes("Opened Berlin Hauptbahnhof")) {
    throw new Error("Ledger is missing the earn and spend entries")
  }
  await click('[data-action="ask-reset"]')
  await waitFor("document.querySelector('[data-action=\"cancel-reset\"]')", "reset confirm")
  await click('[data-action="cancel-reset"]')
  if ((await evaluate("document.querySelector('.balance-hero').dataset.points")) !== "36") {
    throw new Error("Canceling reset changed the balance")
  }

  await setViewport(390, 844)
  for (const path of ["/", "/station/8011160", "/post?station=8011160", "/wallet"]) {
    await go(path)
    await waitFor("document.querySelector('#balance')", path)
    await new Promise((resolveWait) => setTimeout(resolveWait, 50))
    await overflow()
  }
  await go("/")
  await waitFor("document.querySelector('#search')", "mobile home")
  await shot("mobile")

  await go("/wallet")
  await waitFor("document.querySelector('[data-action=\"ask-reset\"]')", "cleanup reset")
  await click('[data-action="ask-reset"]')
  await waitFor("document.querySelector('[data-action=\"do-reset\"]')", "cleanup confirm")
  await click('[data-action="do-reset"]')
  await waitFor("document.querySelector('#balance')?.dataset.points === '30'", "cleaned balance")

  const serious = cdp.errors.filter((error) => !/favicon/i.test(error))
  if (serious.length) throw new Error(`Page errors:\n${serious.join("\n")}`)
  console.log(`Browser checks passed. Screenshots: ${shots.join(", ")}`)
}

const timer = setTimeout(() => {
  console.error("Browser test timed out")
  void shutdown(1)
}, 90000)

main()
  .then(() => shutdown(0))
  .catch((error) => {
    console.error(error)
    if (serverLog) console.error(serverLog.slice(-2000))
    return shutdown(1)
  })
