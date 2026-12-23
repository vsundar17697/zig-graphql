import { lazy, Suspense, useEffect } from "react"
import { Toaster } from "@/components/ui/sonner"
import { AppShell } from "@/components/layout/AppShell"
import { ConnectPage } from "@/features/connection/ConnectPage"
import { ConnectionProvider, useConnections } from "@/features/connection/connection-context"
import { DataBrowserPage } from "@/features/data-browser/DataBrowserPage"
import { EventsPage } from "@/features/events/EventsPage"
import { OverviewPage } from "@/features/overview/OverviewPage"
import { PermissionsPage } from "@/features/permissions/PermissionsPage"
import { ProjectProvider } from "@/features/project/project-context"
import { RestPage } from "@/features/rest/RestPage"
import { SqlPage } from "@/features/sql/SqlPage"
import { go, useRoute } from "@/lib/route"

// It alone needs the GraphQL library.
const QueryRunnerPage = lazy(() => import("@/features/query-runner/QueryRunnerPage"))

const pages: Record<string, React.ComponentType> = {
  overview: OverviewPage,
  explorer: QueryRunnerPage,
  data: DataBrowserPage,
  sql: SqlPage,
  permissions: PermissionsPage,
  rest: RestPage,
  events: EventsPage,
}

function Page() {
  const { page } = useRoute()
  const { connection } = useConnections()
  const Shown = Object.hasOwn(pages, page) ? pages[page] : null
  useEffect(() => {
    if (!Shown) go("overview")
  }, [Shown])
  // Pages hold results: another server or identity starts them empty.
  return (
    Shown && (
      <Suspense fallback={<p className="p-4 text-muted-foreground">Loading…</p>}>
        <Shown key={connection!.key} />
      </Suspense>
    )
  )
}

function Console() {
  const { connection, addresses } = useConnections()
  if (!connection) return <ConnectPage />
  return (
    // A draft survives a change of role, not of server or credentials.
    <ProjectProvider key={`${addresses.management} ${connection.identity.adminSecret} ${connection.identity.token}`}>
      <AppShell>
        <Page />
      </AppShell>
    </ProjectProvider>
  )
}

export default function App() {
  return (
    <ConnectionProvider>
      <Console />
      <Toaster position="bottom-right" />
    </ConnectionProvider>
  )
}
