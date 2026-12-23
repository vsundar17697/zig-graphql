import type { ReactNode } from "react"
import { ErrorNote } from "@/components/page"
import { Button } from "@/components/ui/button"
import { Skeleton } from "@/components/ui/skeleton"
import { useConnection } from "@/features/connection/connection-context"
import { useProject, type ProjectState } from "./project-context"

export type Ready = Extract<ProjectState, { status: "ready" }>

/** Shows its content once the management listener has answered, and otherwise why not. */
export function NeedsProject({ children }: { children: (project: Ready) => ReactNode }) {
  const { state, reload } = useProject()
  const { management } = useConnection()
  if (state.status === "ready") return children(state)
  if (state.status === "loading")
    return (
      <div className="flex flex-col gap-3 p-4" role="status" aria-label="Loading">
        <Skeleton className="h-8 w-64" />
        <Skeleton className="h-40 w-full" />
      </div>
    )
  return (
    <div className="flex max-w-xl flex-col items-start gap-3 p-4">
      <ErrorNote title={`${management} did not answer as this page needs`}>{state.message}</ErrorNote>
      <p className="text-muted-foreground">
        The server listens there once <code>PG_GQL_MANAGEMENT_PORT</code> is set, and answers a browser at{" "}
        <code>{window.location.origin}</code> once that is <code>PG_GQL_CONSOLE_ORIGIN</code>.
      </p>
      <Button variant="outline" onClick={() => void reload()}>
        Try again
      </Button>
    </div>
  )
}
