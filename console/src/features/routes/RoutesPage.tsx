import { useState } from "react"
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert"
import { Button } from "@/components/ui/button"
import { Input } from "@/components/ui/input"
import { Textarea } from "@/components/ui/textarea"
import { useConnection } from "@/features/connection/connection-context"
import { identityHeaders } from "@/lib/graphql/identity"
import { defaultManagement, manage, MANAGEMENT_STORAGE_KEY } from "@/lib/management"
import { activationBody } from "@/features/access/policy"
import { digest, operationsOf, withRoute, type Operation } from "./routes"

interface Loaded {
  revision: string
  metadata: string
  roles: string[]
  document: string
  digest: string
  operations: Operation[]
  /** Whose view the document is: empty is the administrator's. */
  role: string
}

/** The `/api/v1/` routes the active revision serves: describe, add and try. */
export function RoutesPage() {
  const { endpoint, identity } = useConnection()
  const [url, setUrl] = useState(
    () => localStorage.getItem(MANAGEMENT_STORAGE_KEY) ?? defaultManagement(endpoint),
  )
  const [loaded, setLoaded] = useState<Loaded | null>(null)
  const [role, setRole] = useState("")
  const [name, setName] = useState("")
  const [path, setPath] = useState("/api/v1/")
  const [query, setQuery] = useState("")
  const [request, setRequest] = useState("/api/v1/")
  const [response, setResponse] = useState("")
  const [message, setMessage] = useState<{ failed: boolean; text: string } | null>(null)
  const [busy, setBusy] = useState(false)

  const attempt = async (work: () => Promise<string | void>) => {
    setBusy(true)
    setMessage(null)
    try {
      const done = await work()
      if (done) setMessage({ failed: false, text: done })
    } catch (err) {
      setMessage({ failed: true, text: err instanceof Error ? err.message : String(err) })
    }
    setBusy(false)
  }

  const load = async (as: string) => {
    localStorage.setItem(MANAGEMENT_STORAGE_KEY, url)
    const { revision } = JSON.parse(await manage(url, identity, "/revision")) as { revision: string }
    const metadata = await manage(url, identity, `/revision/${revision}`)
    const document = await manage(url, identity, as ? `/openapi?role=${encodeURIComponent(as)}` : "/openapi")
    const { roles = [] } = JSON.parse(metadata) as { roles?: { name: string }[] }
    setLoaded({
      revision,
      metadata,
      roles: roles.map((r) => r.name),
      document,
      digest: await digest(document),
      operations: operationsOf(document),
      role: as,
    })
  }

  const create = () =>
    attempt(async () => {
      const next = withRoute(loaded!.metadata, { name, path, query })
      if (!window.confirm(`Activate the route ${path} on ${url}?`)) return
      await manage(url, identity, "/revision", activationBody(loaded!.revision, next))
      await load(loaded!.role)
      return `Route ${name} is served.`
    })

  const send = () =>
    attempt(async () => {
      setResponse("")
      if (!request.startsWith("/api/")) throw new Error("the path starts with /api/")
      // Session variables come from the token: the listener takes no others from a browser.
      const answer = await fetch(new URL(request, endpoint), {
        headers: identityHeaders(identity),
        cache: "no-store",
      })
      setResponse(`${answer.status}\n${await answer.text()}`)
    })

  const download = () => {
    const link = window.document.createElement("a")
    link.href = URL.createObjectURL(new Blob([loaded!.document], { type: "application/json" }))
    link.download = "openapi.json"
    link.click()
    URL.revokeObjectURL(link.href)
  }

  return (
    <div className="flex h-full min-h-0 flex-col gap-2 overflow-y-auto p-3">
      <form
        className="flex flex-wrap items-center gap-2"
        onSubmit={(e) => {
          e.preventDefault()
          void attempt(() => load(role))
        }}
      >
        <Input
          value={url}
          onChange={(e) => setUrl(e.target.value)}
          aria-label="Management URL"
          spellCheck={false}
          className="w-72 font-mono text-xs"
        />
        <label className="text-xs">
          View as{" "}
          <select
            value={role}
            onChange={(e) => {
              setRole(e.target.value)
              if (loaded) void attempt(() => load(e.target.value))
            }}
            className="h-8 rounded-md border bg-background px-1 font-mono text-xs"
          >
            <option value="">admin</option>
            {loaded?.roles.map((r) => (
              <option key={r} value={r}>
                {r}
              </option>
            ))}
          </select>
        </label>
        <Button type="submit" size="sm" disabled={busy}>
          Load routes
        </Button>
      </form>
      {message && (
        <Alert variant={message.failed ? "destructive" : "default"} role="status">
          <AlertTitle>{message.failed ? "Refused" : "Done"}</AlertTitle>
          <AlertDescription className="break-all font-mono text-xs">{message.text}</AlertDescription>
        </Alert>
      )}
      {loaded && (
        <>
          <div className="flex flex-wrap items-center gap-2 text-xs">
            <span className="break-all font-mono text-muted-foreground">
              OpenAPI sha256 {loaded.digest}
            </span>
            <Button size="sm" variant="outline" onClick={download}>
              Download openapi.json
            </Button>
          </div>
          <table className="text-left font-mono text-xs">
            <thead>
              <tr className="border-b">
                <th className="pr-4 py-1">Method</th>
                <th className="pr-4">Path</th>
                <th className="pr-4">Operation</th>
                <th>Removable after</th>
              </tr>
            </thead>
            <tbody>
              {loaded.operations.map((op) => (
                <tr key={`${op.method} ${op.path}`} className="border-b">
                  <td className="pr-4 py-1">{op.method}</td>
                  <td className="pr-4">{op.path}</td>
                  <td className="pr-4">{op.id}</td>
                  <td>{op.sunset}</td>
                </tr>
              ))}
            </tbody>
          </table>
          {loaded.operations.length === 0 && <p className="text-xs text-muted-foreground">No routes for this view.</p>}
          <fieldset className="flex flex-col gap-2 rounded-md border p-2">
            <legend className="px-1 text-xs font-medium">Add or replace a read route</legend>
            <div className="flex flex-wrap gap-2">
              <label className="text-xs">
                Name
                <Input value={name} onChange={(e) => setName(e.target.value)} className="w-40 font-mono text-xs" />
              </label>
              <label className="grow text-xs">
                Path, with {"{name}"} for each path variable
                <Input value={path} onChange={(e) => setPath(e.target.value)} className="font-mono text-xs" />
              </label>
            </div>
            <label className="text-xs">
              Query, one root field
              <Textarea
                value={query}
                onChange={(e) => setQuery(e.target.value)}
                spellCheck={false}
                className="min-h-20 font-mono text-xs"
              />
            </label>
            <Button size="sm" className="self-start" disabled={busy || !name || !query} onClick={() => void create()}>
              Activate route
            </Button>
          </fieldset>
        </>
      )}
      <form
        className="flex flex-wrap items-end gap-2 rounded-md border p-2"
        onSubmit={(e) => {
          e.preventDefault()
          void send()
        }}
      >
        <label className="grow text-xs">
          GET on {new URL("/", endpoint).host}, as the identity above
          <Input value={request} onChange={(e) => setRequest(e.target.value)} className="font-mono text-xs" />
        </label>
        <Button type="submit" size="sm" variant="secondary" disabled={busy}>
          Send
        </Button>
        {response && (
          <pre className="w-full overflow-x-auto whitespace-pre-wrap break-all font-mono text-xs">{response}</pre>
        )}
      </form>
    </div>
  )
}
