import type { Metadata, Viewport } from "next"
import { Barlow, Barlow_Condensed } from "next/font/google"
import type { ReactNode } from "react"
import { Providers } from "./providers.tsx"
import "leaflet/dist/leaflet.css"
import "leaflet.markercluster/dist/MarkerCluster.Default.css"
import "../src/styles.css"

const body = Barlow({
  subsets: ["latin", "latin-ext"],
  weight: ["400", "500", "600", "700"],
  variable: "--font-body",
  display: "swap",
})

const board = Barlow_Condensed({
  subsets: ["latin", "latin-ext"],
  weight: ["500", "600", "700"],
  variable: "--font-board",
  display: "swap",
})

export const metadata: Metadata = {
  title: "Next Stop",
  description: "Post what you see on trains in Germany. Earn points for useful notes, and spend them on a discount.",
  icons: { icon: "/favicon.svg" },
}

export const viewport: Viewport = {
  themeColor: "#dcd9d0",
  width: "device-width",
  initialScale: 1,
}

const themeBoot = `(function(){try{var t=localStorage.getItem("theme");if(t!=="light"&&t!=="dark"){t=window.matchMedia("(prefers-color-scheme: dark)").matches?"dark":"light"}document.documentElement.dataset.theme=t;var meta=document.querySelector('meta[name="theme-color"]');if(meta)meta.setAttribute("content",t==="dark"?"#121614":"#dcd9d0");var l=localStorage.getItem("lang");if(l!=="de"&&l!=="en"){l=(navigator.language||"").toLowerCase().indexOf("de")===0?"de":"en"}document.documentElement.lang=l;document.documentElement.dataset.lang=l}catch(e){}})()`

export default function RootLayout({ children }: { children: ReactNode }) {
  return (
    <html lang="en" className={`${body.variable} ${board.variable}`} suppressHydrationWarning>
      <head>
        <script dangerouslySetInnerHTML={{ __html: themeBoot }} />
      </head>
      <body>
        <Providers>{children}</Providers>
        <noscript>
          <p className="noscript">Next Stop needs JavaScript to keep your points in this browser.</p>
        </noscript>
      </body>
    </html>
  )
}
