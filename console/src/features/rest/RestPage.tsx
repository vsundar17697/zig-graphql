import { lazy, Suspense, useCallback, useEffect, useState } from "react"
import { PlusIcon } from "lucide-react"
import { Empty, ErrorNote, Field, PageHeader, Select } from "@/components/page"
import { Badge } from "@/components/ui/badge"
import { Button } from "@/components/ui/button"
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from "@/components/ui/dialog"
import { Input } from "@/components/ui/input"
import { Skeleton } from "@/components/ui/skeleton"
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from "@/components/ui/table"
import { useConnection } from "@/features/connection/connection-context"
import { ActivateDialog } from "@/features/project/ActivateDialog"
import { NeedsProject, type Ready } from "@/features/project/NeedsProject"
import { useProject } from "@/features/project/project-context"
import { identityHeaders } from "@/lib/graphql/identity"
import { useKept } from "@/lib/use-kept"
import { download, messageOf } from "@/lib/utils"
import { operationsOf, routeBody, type Operation } from "./routes"

const CodeEditor = lazy(() => import("@/components/editor/CodeEditor"))

/** The `/api/v1/` routes the active revision serves: see, add and try them. */
export function RestPage() {
  return (
    <div className="flex h-full min-h-0 flex-col">
      <NeedsProject>{(project) => <Routes key={project.active.revision} project={project} />}</NeedsProject>
    </div>
  )
}

function Routes({ project }: { project: Ready }) {
  const { call, changed } = useProject()
  const [role, setRole] = useState("")
  const [found, setFound] = useState<{ document: string; operations: Operation[] } | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [adding, setAdding] = useState(false)
  const [request, setRequest] = useKept("rest-path", "/api/v1/")

  const load = useCallback(async () => {
    try {
      const document = await call(role ? `/openapi?role=${encodeURIComponent(role)}` : "/openapi")
      setFound({ document, operations: operationsOf(document) })
      setError(null)
    } catch (err) {
      setError(messageOf(err))
    }
  }, [call, role])
  useEffect(() => void load(), [load])

  return (
    <>
      <PageHeader title="REST" note="Routes under /api/v1/">
        <Select aria-label="As seen by" value={role} onChange={(event) => setRole(event.target.value)}>
          <option value="">Seen by the administrator</option>
          {project.metadata.roles?.map(({ name }) => (
            <option key={name} value={name}>
              Seen by {name}
            </option>
          ))}
        </Select>
        <Button variant="ghost" disabled={!found} onClick={() => download("openapi.json", found!.document)}>
          OpenAPI
        </Button>
        <Button onClick={() => setAdding(true)} disabled={changed} title={changed ? "Activate or discard the draft under Permissions first" : undefined}>
          <PlusIcon /> Add route
        </Button>
      </PageHeader>
      <div className="flex min-h-0 flex-1 flex-col gap-4 overflow-y-auto p-4">
        {error ? (
          <ErrorNote title="The routes could not be read">{error}</ErrorNote>
        ) : found === null ? (
          <Skeleton className="h-32" />
        ) : found.operations.length === 0 ? (
          <Empty title="No routes for this view">Add one, and a client can GET a query&apos;s answer from its own address.</Empty>
        ) : (
          <div className="overflow-hidden rounded-lg border">
            <Table>
              <TableHeader className="bg-muted/50">
                <TableRow>
                  <TableHead className="px-3">Route</TableHead>
                  <TableHead>Name</TableHead>
                  <TableHead>Removable after</TableHead>
                  <TableHead className="w-16" />
                </TableRow>
              </TableHeader>
              <TableBody>
                {found.operations.map((op) => (
                  <TableRow key={`${op.method} ${op.path}`}>
                    <TableCell className="px-3 font-mono text-[13px]">
                      <Badge variant="secondary" className="mr-2">
                        {op.method}
                      </Badge>
                      {op.path}
                    </TableCell>
                    <TableCell>{op.id}</TableCell>
                    <TableCell className="text-muted-foreground">{op.sunset || "not announced"}</TableCell>
                    <TableCell>
                      {op.method === "GET" && (
                        <Button variant="outline" size="xs" aria-label={`Try ${op.path}`} onClick={() => setRequest(op.path)}>
                          Try
                        </Button>
                      )}
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          </div>
        )}
        <Try path={request} onPath={setRequest} />
      </div>
      {adding && <AddRoute revision={project.active.revision} onClose={() => setAdding(false)} />}
    </>
  )
}

function Try({ path, onPath }: { path: string; onPath: (path: string) => void }) {
  const { endpoint, identity } = useConnection()
  const [answer, setAnswer] = useState<{ status: number; text: string } | null>(null)
  const [error, setError] = useState<string | null>(null)

  const send = async () => {
    setAnswer(null)
    setError(null)
    try {
      if (!path.startsWith("/api/")) throw new Error("The path must start with /api/")
      const response = await fetch(new URL(path, endpoint), { headers: identityHeaders(identity), cache: "no-store" })
      setAnswer({ status: response.status, text: await response.text() })
    } catch (err) {
      setError(messageOf(err))
    }
  }

  return (
    <section aria-label="Try a route" className="flex flex-col gap-3 rounded-lg border p-3">
      <form
        className="flex items-end gap-2"
        onSubmit={(event) => {
          event.preventDefault()
          void send()
        }}
      >
        <Field label={`GET ${new URL("/", endpoint).host}, ${identity.role ? `as ${identity.role}` : "as you connected"}`} className="flex-1">
          {(id) => <Input id={id} spellCheck={false} value={path} onChange={(event) => onPath(event.target.value)} className="font-mono text-[13px]" />}
        </Field>
        <Button type="submit" variant="outline">
          Send
        </Button>
      </form>
      {error && <ErrorNote title="Not sent">{error}</ErrorNote>}
      {answer && (
        <div role="status" className="flex flex-col gap-1.5">
          <Badge variant={answer.status < 400 ? "secondary" : "destructive"}>{answer.status}</Badge>
          <pre tabIndex={0} aria-label="Answer" className="max-h-80 overflow-auto rounded-lg bg-muted/40 p-3 font-mono text-xs break-all whitespace-pre-wrap">
            {answer.text}
          </pre>
        </div>
      )}
    </section>
  )
}

function AddRoute({ revision, onClose }: { revision: string; onClose: () => void }) {
  const [name, setName] = useState("")
  const [path, setPath] = useState("/api/v1/")
  const [query, setQuery] = useState("")
  const [asking, setAsking] = useState<string | null>(null)
  return (
    <>
      <Dialog open={asking === null} onOpenChange={(open) => !open && onClose()}>
        <DialogContent className="sm:max-w-xl">
          <DialogHeader>
            <DialogTitle>Add a route</DialogTitle>
            <DialogDescription>It answers one stored query. A route of the same name is replaced.</DialogDescription>
          </DialogHeader>
          <form
            className="flex flex-col gap-4"
            onSubmit={(event) => {
              event.preventDefault()
              setAsking(routeBody(revision, { name, path, query }))
            }}
          >
            <div className="grid gap-4 sm:grid-cols-[1fr_2fr]">
              <Field label="Name">{(id) => <Input id={id} required value={name} onChange={(event) => setName(event.target.value)} />}</Field>
              <Field label="Path" hint={<>A variable is written {"{name}"}.</>}>
                {(id) => <Input id={id} required value={path} spellCheck={false} onChange={(event) => setPath(event.target.value)} className="font-mono text-[13px]" />}
              </Field>
            </div>
            <div className="flex flex-col gap-1.5">
              <span className="text-xs font-medium">Query, with one root field</span>
              <Suspense fallback={<Skeleton className="h-40" />}>
                <CodeEditor
                  language="graphql"
                  label="Query"
                  value={query}
                  onChange={setQuery}
                  className="h-40 rounded-lg border border-input"
                />
              </Suspense>
            </div>
            <DialogFooter>
              <Button type="button" variant="outline" onClick={onClose}>
                Cancel
              </Button>
              <Button type="submit" disabled={!name || !query.trim()}>
                Review
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>
      <ActivateDialog body={asking} what={`Serve ${path}`} onClose={() => setAsking(null)} onDone={onClose} />
    </>
  )
}
