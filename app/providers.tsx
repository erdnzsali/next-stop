"use client"

import { useEffect, type ReactNode } from "react"
import { usePathname, useRouter } from "next/navigation"
import { StoreProvider } from "../src/store.tsx"

function LegacyHashRedirect() {
  const pathname = usePathname()
  const router = useRouter()

  useEffect(() => {
    const hash = window.location.hash
    if (!hash.startsWith("#/")) return
    router.replace(hash.slice(1))
  }, [pathname, router])

  return null
}

export function Providers({ children }: { children: ReactNode }) {
  return (
    <StoreProvider>
      <LegacyHashRedirect />
      {children}
    </StoreProvider>
  )
}
