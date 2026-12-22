import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs"
import { Toaster } from "@/components/ui/sonner"
import { AppShell } from "@/components/layout/AppShell"
import { AccessPage } from "@/features/access/AccessPage"
import { ConnectionProvider, useConnection } from "@/features/connection/connection-context"
import { DataBrowserPage } from "@/features/data-browser/DataBrowserPage"
import { QueryRunnerPage } from "@/features/query-runner/QueryRunnerPage"
import { RoutesPage } from "@/features/routes/RoutesPage"
import { SqlPage } from "@/features/sql/SqlPage"

/** Pages hold results; a new endpoint or identity starts them empty. */
function Pages() {
  const { connectionKey } = useConnection()
  return (
    <>
      <TabsContent key={`graphiql-${connectionKey}`} value="graphiql" className="h-full min-h-0">
        <QueryRunnerPage />
      </TabsContent>
      <TabsContent key={`data-${connectionKey}`} value="data" className="h-full min-h-0">
        <DataBrowserPage />
      </TabsContent>
      <TabsContent key={`sql-${connectionKey}`} value="sql" className="h-full min-h-0">
        <SqlPage />
      </TabsContent>
      <TabsContent key={`access-${connectionKey}`} value="access" className="h-full min-h-0">
        <AccessPage />
      </TabsContent>
      <TabsContent key={`routes-${connectionKey}`} value="routes" className="h-full min-h-0">
        <RoutesPage />
      </TabsContent>
    </>
  )
}

export default function App() {
  return (
    <ConnectionProvider>
      <Tabs defaultValue="graphiql" className="h-full gap-0">
        <AppShell
          nav={
            <TabsList>
              <TabsTrigger value="graphiql">GraphiQL</TabsTrigger>
              <TabsTrigger value="data">Data</TabsTrigger>
              <TabsTrigger value="sql">SQL</TabsTrigger>
              <TabsTrigger value="access">Access</TabsTrigger>
              <TabsTrigger value="routes">Routes</TabsTrigger>
            </TabsList>
          }
        >
          <Pages />
        </AppShell>
      </Tabs>
      <Toaster position="bottom-right" />
    </ConnectionProvider>
  )
}
