"use client"

import { useRouter } from "next/navigation"
import { useEffect, useLayoutEffect, useRef } from "react"
import * as L from "leaflet"
import { MarkerClusterGroup } from "leaflet.markercluster"
import type { Station } from "./types.ts"

const GERMANY_CENTER: L.LatLngExpression = [51.2, 10.4]
const GERMANY_ZOOM = 6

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
  const hostRef = useRef<HTMLDivElement>(null)
  const mapRef = useRef<L.Map | null>(null)
  const clusterRef = useRef<MarkerClusterGroup | null>(null)
  const stationKey = fit ? stations.map((station) => station.id).join(",") : "all"

  useLayoutEffect(() => {
    const host = hostRef.current
    if (!host) return
    const map = L.map(host, { scrollWheelZoom: true }).setView(GERMANY_CENTER, GERMANY_ZOOM)
    L.tileLayer("https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png", {
      attribution:
        '&copy; <a href="https://www.openstreetmap.org/copyright">OpenStreetMap</a> · Stations <a href="https://github.com/derhuerst/db-stations">db-stations</a> / Deutsche Bahn',
      maxZoom: 19,
    }).addTo(map)
    mapRef.current = map
    const onResize = () => map.invalidateSize()
    window.addEventListener("resize", onResize)
    const timer = window.setTimeout(onResize, 0)
    return () => {
      window.removeEventListener("resize", onResize)
      window.clearTimeout(timer)
      clusterRef.current = null
      map.remove()
      mapRef.current = null
    }
  }, [])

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
      aria-label="Map of train stations in Germany"
    />
  )
}
