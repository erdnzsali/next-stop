import { placesFromOverpass } from "../../../src/places.ts"

export const runtime = "nodejs"

const cache = new Map<string, { at: number; body: string }>()
const CACHE_MS = 10 * 60 * 1000

function bad(status: number) {
  return Response.json({ places: [], unavailable: true }, { status })
}

export async function GET(request: Request) {
  const url = new URL(request.url)
  const lat = Number(url.searchParams.get("lat"))
  const lon = Number(url.searchParams.get("lon"))
  if (!Number.isFinite(lat) || !Number.isFinite(lon)) return bad(400)
  if (lat < 47 || lat > 55.2 || lon < 5.5 || lon > 15.2) return bad(400)

  const key = `${lat.toFixed(3)},${lon.toFixed(3)}`
  const cached = cache.get(key)
  if (cached && Date.now() - cached.at < CACHE_MS) {
    return new Response(cached.body, { headers: { "content-type": "application/json" } })
  }

  const query = `
[out:json][timeout:12];
(
  node["amenity"~"^(cafe|restaurant|fast_food|bar|pub|biergarten|food_court)$"](around:400,${lat},${lon});
  way["amenity"~"^(cafe|restaurant|fast_food|bar|pub|biergarten|food_court)$"](around:400,${lat},${lon});
  node["shop"~"^(bakery|convenience|kiosk|pastry|ice_cream|beverages)$"](around:400,${lat},${lon});
  way["shop"~"^(bakery|convenience|kiosk|pastry|ice_cream|beverages)$"](around:400,${lat},${lon});
);
out center 40;
`
  try {
    const response = await fetch("https://overpass-api.de/api/interpreter", {
      method: "POST",
      headers: {
        "content-type": "text/plain;charset=UTF-8",
        "user-agent": "next-stop/0.1 (station food list)",
      },
      body: query,
      signal: AbortSignal.timeout(12000),
    })
    if (!response.ok) return bad(200)
    const payload: unknown = await response.json()
    const elements = payload && typeof payload === "object" && Array.isArray((payload as { elements?: unknown }).elements)
      ? (payload as { elements: Parameters<typeof placesFromOverpass>[0] }).elements
      : []
    const body = JSON.stringify({ places: placesFromOverpass(elements, lat, lon), unavailable: false })
    cache.set(key, { at: Date.now(), body })
    return new Response(body, { headers: { "content-type": "application/json" } })
  } catch {
    return bad(200)
  }
}
