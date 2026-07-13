import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs"
import { Toaster } from "@/components/ui/sonner"
import { AppShell } from "@/components/layout/AppShell"
import { ConnectionProvider } from "@/features/connection/connection-context"
import { DataBrowserPage } from "@/features/data-browser/DataBrowserPage"
import { QueryRunnerPage } from "@/features/query-runner/QueryRunnerPage"

export default function App() {
  return (
    <ConnectionProvider>
      <Tabs defaultValue="graphiql" className="h-full gap-0">
        <AppShell
          nav={
            <TabsList>
              <TabsTrigger value="graphiql">GraphiQL</TabsTrigger>
              <TabsTrigger value="data">Data</TabsTrigger>
            </TabsList>
          }
        >
          <TabsContent value="graphiql" className="h-full">
            <QueryRunnerPage />
          </TabsContent>
          <TabsContent value="data" className="h-full">
            <DataBrowserPage />
          </TabsContent>
        </AppShell>
      </Tabs>
      <Toaster position="bottom-right" />
    </ConnectionProvider>
  )
}
