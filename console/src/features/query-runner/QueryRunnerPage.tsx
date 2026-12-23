import { lazy, Suspense, useMemo } from "react"
import { PlayIcon, SquareIcon } from "lucide-react"
import { buildClientSchema, type GraphQLSchema, type IntrospectionQuery } from "graphql"
import { ErrorNote, PageHeader } from "@/components/page"
import { Badge } from "@/components/ui/badge"
import { Button } from "@/components/ui/button"
import { useConnection } from "@/features/connection/connection-context"
import { SchemaExplorer } from "@/features/schema-explorer/SchemaExplorer"
import { useKept } from "@/lib/use-kept"
import { useQueryExecution } from "./use-query-execution"

const CodeEditor = lazy(() => import("@/components/editor/CodeEditor"))

const FIRST_DOCUMENT = `# Choose a field from the schema, or write a document here.
# Cmd or Ctrl and Enter runs it, Ctrl and Space completes.
{
  __typename
}
`

/** Writes and runs documents against the schema the caller sees. */
export default function QueryRunnerPage() {
  const { schema, identity } = useConnection()
  const [document, setDocument] = useKept("document", FIRST_DOCUMENT)
  const [variables, setVariables] = useKept("variables", "")
  const { state, run, stop } = useQueryExecution()
  const runNow = () => void run(document, variables)

  // Without it the editor still edits; it only completes nothing.
  const known = useMemo<GraphQLSchema | undefined>(() => {
    try {
      return buildClientSchema(schema.introspection as IntrospectionQuery)
    } catch {
      return undefined
    }
  }, [schema])

  const answer = state.status === "done" ? state.result.response : state.status === "live" ? state.response : null
  const shown = useMemo(() => (answer ? JSON.stringify(answer, null, 2) : ""), [answer])

  return (
    <div className="flex h-full min-h-0 flex-col">
      <PageHeader title="GraphQL" note={identity.role ? `As ${identity.role}` : undefined}>
        {state.status === "live" ? (
          <Button variant="outline" onClick={stop}>
            <SquareIcon /> Stop
          </Button>
        ) : (
          <Button onClick={runNow} disabled={state.status === "running"}>
            <PlayIcon /> {state.status === "running" ? "Running…" : "Run"}
          </Button>
        )}
      </PageHeader>
      <Suspense fallback={<p className="p-4 text-muted-foreground">Loading the editor…</p>}>
        <div className="grid min-h-0 flex-1 grid-cols-[minmax(0,1fr)] auto-rows-[minmax(18rem,1fr)] overflow-y-auto lg:auto-rows-auto lg:grid-cols-[15rem_minmax(0,1fr)_minmax(0,1fr)] lg:overflow-hidden">
          <aside aria-label="Schema" className="order-last min-h-0 border-t lg:order-first lg:border-t-0 lg:border-r">
            <SchemaExplorer onInsert={setDocument} />
          </aside>
          <section aria-label="Request" className="flex min-h-0 flex-col lg:border-r">
            <CodeEditor language="graphql" label="GraphQL document" schema={known} value={document} onChange={setDocument} onRun={runNow} className="flex-[3]" />
            <h2 className="border-t px-3 py-2 text-xs font-medium text-muted-foreground">Variables</h2>
            <CodeEditor language="json" label="Variables as JSON" value={variables} onChange={setVariables} onRun={runNow} placeholder="{ }" className="h-32 flex-none" />
          </section>
          <section aria-label="Result" className="flex min-h-0 flex-col border-t lg:border-t-0">
            <div role="status" className="flex min-h-9 items-center gap-2 px-3 text-xs text-muted-foreground">
              {state.status === "live" && (
                <Badge variant="secondary">
                  <span className="size-1.5 rounded-full bg-success" aria-hidden="true" /> live, {state.count} received
                </Badge>
              )}
              {state.status === "done" && (
                <>
                  {state.result.durationMs !== null && <span>{state.result.durationMs.toFixed(0)} ms</span>}
                  {state.result.response.errors?.length ? (
                    <Badge variant="destructive">
                      {state.result.response.errors.length} {state.result.response.errors.length === 1 ? "error" : "errors"}
                    </Badge>
                  ) : null}
                </>
              )}
              {state.status === "idle" && "Run a document to see its result."}
              {state.status === "running" && "Running…"}
            </div>
            {state.status === "transport-error" ? (
              <ErrorNote title="No result" className="mx-3">
                {state.message}
              </ErrorNote>
            ) : (
              <CodeEditor language="json" label="Result" readOnly value={shown} className="flex-1" />
            )}
          </section>
        </div>
      </Suspense>
    </div>
  )
}
