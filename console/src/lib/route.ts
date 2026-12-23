import { useSyncExternalStore } from "react"

/** `#/data/post` is page `data` with detail `post`: a reload or a link comes back to it. */
export interface Route {
  page: string
  detail: string
}

export function parseRoute(hash: string): Route {
  const [page = "", ...rest] = hash.replace(/^#\/?/, "").split("/")
  try {
    return { page, detail: decodeURIComponent(rest.join("/")) }
  } catch {
    return { page, detail: "" }
  }
}

export const href = (page: string, detail = "") => `#/${page}${detail && `/${encodeURIComponent(detail)}`}`

export function go(page: string, detail = "") {
  window.location.hash = href(page, detail)
}

export function useRoute(): Route {
  const hash = useSyncExternalStore(
    (changed) => {
      window.addEventListener("hashchange", changed)
      return () => window.removeEventListener("hashchange", changed)
    },
    () => window.location.hash,
  )
  return parseRoute(hash)
}
