export type Route =
  | { name: "home" }
  | { name: "station"; id: string }
  | { name: "post"; stationId: string }
  | { name: "wallet" }
  | { name: "admin" }
  | { name: "messages"; to: string }
  | { name: "train"; line: string; stationId: string }

export function parseHash(hash: string): Route {
  const raw = hash.replace(/^#/, "")
  const queryAt = raw.indexOf("?")
  const path = queryAt === -1 ? raw : raw.slice(0, queryAt)
  const query = queryAt === -1 ? "" : raw.slice(queryAt + 1)
  const parts = path.split("/").filter(Boolean)
  if (parts[0] === "station" && parts[1]) {
    return { name: "station", id: decodeURIComponent(parts[1]) }
  }
  if (parts[0] === "post") {
    return { name: "post", stationId: new URLSearchParams(query).get("station") ?? "" }
  }
  if (parts[0] === "wallet") return { name: "wallet" }
  if (parts[0] === "admin") return { name: "admin" }
  if (parts[0] === "messages") {
    return { name: "messages", to: new URLSearchParams(query).get("to") ?? "" }
  }
  if (parts[0] === "train") {
    const params = new URLSearchParams(query)
    return {
      name: "train",
      line: params.get("line") ?? "",
      stationId: params.get("station") ?? "",
    }
  }
  return { name: "home" }
}
