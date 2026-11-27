import type { Metadata, Viewport } from "next"
import type { ReactNode } from "react"
import { Providers } from "./providers.tsx"
import "leaflet/dist/leaflet.css"
import "leaflet.markercluster/dist/MarkerCluster.Default.css"
import "../src/styles.css"

export const metadata: Metadata = {
  title: "Next Stop",
  description: "Post what you see on trains in Germany. Earn points, then spend them to read recent station reports.",
  icons: { icon: "/favicon.svg" },
}

export const viewport: Viewport = {
  themeColor: "#241f1a",
  width: "device-width",
  initialScale: 1,
}

const themeBoot = `(function(){try{var t=localStorage.getItem("theme");if(t!=="light"&&t!=="dark"){t=window.matchMedia("(prefers-color-scheme: dark)").matches?"dark":"light"}document.documentElement.dataset.theme=t}catch(e){}})()`

export default function RootLayout({ children }: { children: ReactNode }) {
  return (
    <html lang="en" suppressHydrationWarning>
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
