import { createContext, useCallback, useContext, useEffect, useMemo, useState, type ReactNode } from "react"
import { useConnection } from "@/features/connection/connection-context"
import type { Metadata } from "@/features/permissions/policy"
import { manage } from "@/lib/management"
import { messageOf } from "@/lib/utils"

/** What the management listener says of the revision it serves. */
export interface Revision {
  release: string
  revision: string
  draining: boolean
  /** How the database differs from what the revision was made for. */
  drift: "none" | "additive" | "breaking"
}

export type ProjectState =
  | { status: "loading" }
  | { status: "error"; message: string }
  | { status: "ready"; active: Revision; text: string; metadata: Metadata }

interface ProjectValue {
  state: ProjectState
  /** The metadata as it is being edited, on whichever page. */
  draft: string
  setDraft: (text: string) => void
  changed: boolean
  /** Reads the active revision again. A draft is dropped. */
  reload: () => Promise<void>
  call: (path: string, body?: string) => Promise<string>
}

const ProjectContext = createContext<ProjectValue | null>(null)

export function ProjectProvider({ children }: { children: ReactNode }) {
  const { management, identity } = useConnection()
  const [state, setState] = useState<ProjectState>({ status: "loading" })
  const [draft, setDraft] = useState("")

  // Not by role: the listener is asked as the operator, and a draft outlives a change of role.
  const { adminSecret, token } = identity
  const call = useCallback(
    (path: string, body?: string) => manage(management, { adminSecret, token, role: "" }, path, body),
    [management, adminSecret, token],
  )

  const reload = useCallback(async () => {
    try {
      const active = JSON.parse(await call("/revision")) as Revision
      const text = await call(`/revision/${active.revision}`)
      setState({ status: "ready", active, text, metadata: JSON.parse(text) as Metadata })
      setDraft(text)
    } catch (err) {
      setState({ status: "error", message: messageOf(err) })
    }
  }, [call])

  useEffect(() => {
    void reload()
  }, [reload])

  const changed = state.status === "ready" && draft !== state.text
  useEffect(() => {
    if (!changed) return
    const warn = (event: BeforeUnloadEvent) => event.preventDefault()
    window.addEventListener("beforeunload", warn)
    return () => window.removeEventListener("beforeunload", warn)
  }, [changed])

  const value = useMemo(() => ({ state, draft, setDraft, changed, reload, call }), [state, draft, changed, reload, call])
  return <ProjectContext.Provider value={value}>{children}</ProjectContext.Provider>
}

// eslint-disable-next-line react-refresh/only-export-components
export function useProject(): ProjectValue {
  const value = useContext(ProjectContext)
  if (!value) throw new Error("useProject must be used inside <ProjectProvider>")
  return value
}
