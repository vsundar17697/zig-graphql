import { useSyncExternalStore } from "react"

export type Theme = "system" | "light" | "dark"

const KEY = "pg-gql-console.theme"
const system = window.matchMedia("(prefers-color-scheme: dark)")
const listeners = new Set<() => void>()

const read = (): Theme => {
  const kept = localStorage.getItem(KEY)
  return kept === "light" || kept === "dark" ? kept : "system"
}

function show() {
  const theme = read()
  document.documentElement.classList.toggle("dark", theme === "dark" || (theme === "system" && system.matches))
}

export function setTheme(theme: Theme) {
  localStorage.setItem(KEY, theme)
  show()
  for (const listener of listeners) listener()
}

system.addEventListener("change", show)
show()

export function useTheme() {
  const theme = useSyncExternalStore((changed) => {
    listeners.add(changed)
    return () => listeners.delete(changed)
  }, read)
  return { theme, setTheme }
}
