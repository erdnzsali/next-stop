"use client"

import { useRouter } from "next/navigation"
import { useEffect, useLayoutEffect, useRef, useState } from "react"
import * as L from "leaflet"
import { MarkerClusterGroup } from "leaflet.markercluster"
import { useI18n } from "./i18n.tsx"
import type { Station } from "./types.ts"
import type { ThemeName } from "./theme.tsx"

const GERMANY_CENTER: L.LatLngExpression = [51.2, 10.4]
const GERMANY_ZOOM = 6
const STATION_CREDIT = 'Stations <a href="https://github.com/derhuerst/db-stations">db-stations</a> / Deutsche Bahn'

function basemap(theme: ThemeName) {
  if (theme === "dark") {
    // Esri canvas tiles are {z}/{y}/{x}. Zoom 17 and above is a "not yet available" tile, so scale 16.
    const options = { maxNativeZoom: 16, maxZoom: 19 }
    return L.layerGroup([
      L.tileLayer(
        "https://server.arcgisonline.com/ArcGIS/rest/services/Canvas/World_Dark_Gray_Base/MapServer/tile/{z}/{y}/{x}",
        {
          ...options,
          attribution: `Tiles &copy; Esri, HERE, Garmin, <a href="https://www.openstreetmap.org/copyright">OpenStreetMap</a> contributors, and the GIS user community · ${STATION_CREDIT}`,
        },
      ),
      L.tileLayer(
        "https://server.arcgisonline.com/ArcGIS/rest/services/Canvas/World_Dark_Gray_Reference/MapServer/tile/{z}/{y}/{x}",
        options,
      ),
    ])
  }
  return L.layerGroup([
    L.tileLayer("https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png", {
      attribution: `&copy; <a href="https://www.openstreetmap.org/copyright">OpenStreetMap</a> · ${STATION_CREDIT}`,
      maxZoom: 19,
    }),
  ])
}

const stationIcon = L.divIcon({
  className: "station-dot",
  iconSize: [12, 12],
  iconAnchor: [6, 6],
})

const openIcon = L.divIcon({
  className: "station-dot open",
  iconSize: [12, 12],
  iconAnchor: [6, 6],
})

export function StationMap({
  stations,
  openKey,
  fit,
}: {
  stations: readonly Station[]
  openKey: string
  fit: boolean
}) {
  const router = useRouter()
  const { t } = useI18n()
  const hostRef = useRef<HTMLDivElement>(null)
  const mapRef = useRef<L.Map | null>(null)
  const tilesRef = useRef<L.LayerGroup | null>(null)
  const clusterRef = useRef<MarkerClusterGroup | null>(null)
  const [theme, setTheme] = useState<ThemeName>(() => {
    if (typeof document === "undefined") return "light"
    return document.documentElement.dataset.theme === "dark" ? "dark" : "light"
  })
  const stationKey = fit ? stations.map((station) => station.id).join(",") : "all"

  useLayoutEffect(() => {
    const host = hostRef.current
    if (!host) return
    const map = L.map(host, { scrollWheelZoom: true }).setView(GERMANY_CENTER, GERMANY_ZOOM)
    mapRef.current = map
    const onResize = () => map.invalidateSize()
    window.addEventListener("resize", onResize)
    const timer = window.setTimeout(onResize, 0)
    return () => {
      window.removeEventListener("resize", onResize)
      window.clearTimeout(timer)
      clusterRef.current = null
      tilesRef.current = null
      map.remove()
      mapRef.current = null
    }
  }, [])

  useEffect(() => {
    const sync = () => setTheme(document.documentElement.dataset.theme === "dark" ? "dark" : "light")
    sync()
    window.addEventListener("themechange", sync)
    return () => window.removeEventListener("themechange", sync)
  }, [])

  useEffect(() => {
    const map = mapRef.current
    if (!map) return
    if (tilesRef.current) map.removeLayer(tilesRef.current)
    const layer = basemap(theme)
    layer.addTo(map)
    tilesRef.current = layer
  }, [theme])

  useEffect(() => {
    const map = mapRef.current
    if (!map) return
    if (clusterRef.current) {
      map.removeLayer(clusterRef.current as unknown as L.Layer)
      clusterRef.current = null
    }
    const open = new Set(openKey ? openKey.split(",") : [])
    const group = new MarkerClusterGroup({
      showCoverageOnHover: false,
      maxClusterRadius: 46,
      spiderfyOnMaxZoom: true,
    })
    group.addLayers(
      stations.map((station) => {
        const marker = L.marker([station.lat, station.lon], {
          icon: open.has(station.id) ? openIcon : stationIcon,
          title: station.name,
          keyboard: false,
        })
        marker.on("click", () => {
          router.push(`/station/${encodeURIComponent(station.id)}`)
        })
        return marker
      }),
    )
    // The cluster package types its own Leaflet copy, so Layer is not identical here.
    map.addLayer(group as unknown as L.Layer)
    clusterRef.current = group
  }, [stationKey, openKey, stations, router])

  useEffect(() => {
    const map = mapRef.current
    if (!map) return
    const shown = stations
    if (!fit || shown.length === 0) {
      map.setView(GERMANY_CENTER, GERMANY_ZOOM)
      return
    }
    const only = shown[0]
    if (shown.length === 1 && only) {
      map.setView([only.lat, only.lon], 14)
      return
    }
    map.fitBounds(
      L.latLngBounds(shown.map((station) => [station.lat, station.lon])),
      { padding: [28, 28], maxZoom: 12 },
    )
  }, [fit, stationKey, stations])

  return (
    <div
      ref={hostRef}
      className="map-frame"
      data-map="stations"
      role="region"
      aria-label={t("map.label")}
    />
  )
}
