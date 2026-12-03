export type Place = {
  id: string
  name: string
  kind: string
  meters: number
}

const KINDS = new Set([
  "cafe",
  "restaurant",
  "fast_food",
  "bar",
  "pub",
  "biergarten",
  "food_court",
  "bakery",
  "convenience",
  "kiosk",
  "pastry",
  "ice_cream",
  "beverages",
])

type OverpassElement = {
  type?: string
  id?: number
  lat?: number
  lon?: number
  center?: { lat?: number; lon?: number }
  tags?: Record<string, string>
}

function metersBetween(lat: number, lon: number, otherLat: number, otherLon: number): number {
  const radius = 6371000
  const from = (lat * Math.PI) / 180
  const to = (otherLat * Math.PI) / 180
  const dLat = ((otherLat - lat) * Math.PI) / 180
  const dLon = ((otherLon - lon) * Math.PI) / 180
  const step = Math.sin(dLat / 2) ** 2 + Math.cos(from) * Math.cos(to) * Math.sin(dLon / 2) ** 2
  return Math.round(2 * radius * Math.asin(Math.min(1, Math.sqrt(step))))
}

function kindOf(tags: Record<string, string>): string | null {
  const amenity = tags.amenity ?? ""
  const shop = tags.shop ?? ""
  if (KINDS.has(amenity)) return amenity
  if (KINDS.has(shop)) return shop
  return null
}

export function placesFromOverpass(
  elements: readonly OverpassElement[],
  lat: number,
  lon: number,
  limit = 12,
): Place[] {
  const places: Place[] = []
  const seen = new Set<string>()
  for (const element of elements) {
    const tags = element.tags ?? {}
    const kind = kindOf(tags)
    const name = (tags.name || tags.brand || "").trim()
    const placeLat = element.lat ?? element.center?.lat
    const placeLon = element.lon ?? element.center?.lon
    if (!kind || !name || placeLat == null || placeLon == null) continue
    const key = `${name.toLowerCase()}|${kind}`
    if (seen.has(key)) continue
    seen.add(key)
    places.push({
      id: `${element.type ?? "node"}-${element.id ?? places.length}`,
      name,
      kind,
      meters: metersBetween(lat, lon, placeLat, placeLon),
    })
  }
  return places.sort((a, b) => a.meters - b.meters || a.name.localeCompare(b.name, "de")).slice(0, limit)
}
