"use client"

import { useEffect, useState } from "react"
import { useI18n } from "./i18n.tsx"

export type ThemeName = "light" | "dark"

const STORAGE_KEY = "theme"

export function readTheme(): ThemeName {
  if (typeof document === "undefined") return "light"
  return document.documentElement.dataset.theme === "dark" ? "dark" : "light"
}

export function applyTheme(theme: ThemeName) {
  document.documentElement.dataset.theme = theme
  localStorage.setItem(STORAGE_KEY, theme)
  document.querySelector('meta[name="theme-color"]')?.setAttribute("content", theme === "dark" ? "#121614" : "#dcd9d0")
  window.dispatchEvent(new Event("themechange"))
}

export function useTheme(): ThemeName {
  const [theme, setTheme] = useState<ThemeName>("light")
  useEffect(() => {
    const sync = () => setTheme(readTheme())
    sync()
    window.addEventListener("themechange", sync)
    return () => window.removeEventListener("themechange", sync)
  }, [])
  return theme
}

export function ThemeButton({ floating = false }: { floating?: boolean }) {
  const theme = useTheme()
  const { t } = useI18n()
  return (
    <button
      type="button"
      className={floating ? "ghost theme-floating" : "ghost"}
      data-action="theme"
      aria-pressed={theme === "dark"}
      onClick={() => applyTheme(readTheme() === "dark" ? "light" : "dark")}
    >
      {theme === "dark" ? t("theme.light") : t("theme.dark")}
    </button>
  )
}
