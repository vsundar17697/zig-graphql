import { useState } from "react"
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert"
import { Button } from "@/components/ui/button"
import { Input } from "@/components/ui/input"
import { Textarea } from "@/components/ui/textarea"
import { useConnection } from "@/features/connection/connection-context"
import { identityHeaders } from "@/lib/graphql/identity"
import { activationBody, grantOf, withGrant } from "./policy"

const STORAGE_KEY = "pg-gql-console.management"

const defaultManagement = (endpoint: string) => {
  try {
    const url = new URL(endpoint)
    return `${url.protocol}//${url.hostname}:9000`
  } catch {
    return "http://localhost:9000"
  }
}

interface Loaded {
  revision: string
  text: string
}

/** Read the active metadata, change who may read what, and activate it. */
export function AccessPage() {
  const { endpoint, identity, refreshSchema } = useConnection()
  const [url, setUrl] = useState(() => localStorage.getItem(STORAGE_KEY) ?? defaultManagement(endpoint))
  const [loaded, setLoaded] = useState<Loaded | null>(null)
  const [text, setText] = useState("")
  const [role, setRole] = useState("")
  const [table, setTable] = useState("")
  const [columns, setColumns] = useState("")
  const [predicate, setPredicate] = useState("{}")
  const [message, setMessage] = useState<{ failed: boolean; text: string } | null>(null)
  const [busy, setBusy] = useState(false)

  const call = async (path: string, body?: string): Promise<string> => {
    const response = await fetch(url.replace(/\/$/, "") + path, {
      method: body === undefined ? "GET" : "POST",
      headers: {
        ...identityHeaders({ ...identity, role: "" }),
        ...(body !== undefined && { "content-type": "application/json" }),
      },
      body,
      cache: "no-store",
    })
    const answer = await response.text()
    if (!response.ok) {
      let reason = answer
      try {
        reason = (JSON.parse(answer) as { error?: string }).error ?? answer
      } catch {
        // Not JSON: show it as it came.
      }
      throw new Error(`${response.status}: ${reason}`)
    }
    return answer
  }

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

  const load = async () => {
    localStorage.setItem(STORAGE_KEY, url)
    const { revision } = JSON.parse(await call("/revision")) as { revision: string }
    const metadata = await call(`/revision/${revision}`)
    setLoaded({ revision, text: metadata })
    setText(metadata)
  }

  const pick = (nextRole: string, nextTable: string) => {
    setRole(nextRole)
    setTable(nextTable)
    try {
      const grant = grantOf(text, nextRole, nextTable)
      setColumns(grant?.columns.join(", ") ?? "")
      setPredicate(JSON.stringify(grant?.predicate ?? {}))
    } catch {
      // The text is being edited and does not parse yet.
    }
  }

  const change = () =>
    attempt(async () => {
      const names = columns.split(",").map((c) => c.trim()).filter(Boolean)
      setText(withGrant(text, role, table, names, predicate))
      return "Changed in the text below. Nothing is active until you activate it."
    })

  const activate = () =>
    attempt(async () => {
      const body = activationBody(loaded!.revision, text)
      if (!window.confirm(`Activate this metadata on ${url}?`)) return
      const { revision } = JSON.parse(await call("/revision", body)) as { revision: string }
      await load()
      refreshSchema()
      return `Active revision: ${revision}`
    })

  const download = () => {
    const link = document.createElement("a")
    link.href = URL.createObjectURL(new Blob([text], { type: "application/json" }))
    link.download = "metadata.json"
    link.click()
    URL.revokeObjectURL(link.href)
  }

  let tables: string[] = []
  let roles: string[] = []
  try {
    const parsed = JSON.parse(text) as { tables?: unknown[]; roles?: { name: string }[] }
    tables = (parsed.tables ?? []).filter((t): t is string => typeof t === "string")
    roles = (parsed.roles ?? []).map((r) => r.name)
  } catch {
    // Nothing loaded, or the text does not parse yet.
  }

  return (
    <div className="flex h-full min-h-0 flex-col gap-2 overflow-y-auto p-3">
      <form
        className="flex flex-wrap items-center gap-2"
        onSubmit={(e) => {
          e.preventDefault()
          void attempt(load)
        }}
      >
        <Input
          value={url}
          onChange={(e) => setUrl(e.target.value)}
          aria-label="Management URL"
          spellCheck={false}
          className="w-72 font-mono text-xs"
        />
        <Button type="submit" size="sm" disabled={busy}>
          Load active metadata
        </Button>
        {loaded && (
          <span className="break-all font-mono text-xs text-muted-foreground">revision {loaded.revision}</span>
        )}
      </form>
      {message && (
        <Alert variant={message.failed ? "destructive" : "default"} role="status">
          <AlertTitle>{message.failed ? "Refused" : "Done"}</AlertTitle>
          <AlertDescription className="break-all font-mono text-xs">{message.text}</AlertDescription>
        </Alert>
      )}
      {loaded && (
        <>
          <fieldset className="flex flex-wrap items-end gap-2 rounded-md border p-2">
            <legend className="px-1 text-xs font-medium">Read permission</legend>
            <label className="text-xs">
              Role
              <Input
                list="roles"
                value={role}
                onChange={(e) => pick(e.target.value, table)}
                className="w-36 font-mono text-xs"
              />
              <datalist id="roles">
                {roles.map((name) => (
                  <option key={name} value={name} />
                ))}
              </datalist>
            </label>
            <label className="text-xs">
              Table
              <select
                value={table}
                onChange={(e) => pick(role, e.target.value)}
                className="block h-8 rounded-md border bg-background px-1 font-mono text-xs"
              >
                <option value="">choose</option>
                {tables.map((name) => (
                  <option key={name} value={name}>
                    {name}
                  </option>
                ))}
              </select>
            </label>
            <label className="grow text-xs">
              Columns, comma separated (none removes the grant)
              <Input value={columns} onChange={(e) => setColumns(e.target.value)} className="font-mono text-xs" />
            </label>
            <label className="grow text-xs">
              Row filter (JSON)
              <Input value={predicate} onChange={(e) => setPredicate(e.target.value)} className="font-mono text-xs" />
            </label>
            <Button size="sm" variant="secondary" disabled={!role || !table || busy} onClick={() => void change()}>
              Apply to text
            </Button>
          </fieldset>
          <Textarea
            value={text}
            onChange={(e) => setText(e.target.value)}
            spellCheck={false}
            aria-label="Metadata JSON"
            className="min-h-64 flex-1 resize-none font-mono text-xs"
          />
          <div className="flex flex-wrap items-center gap-2">
            <Button size="sm" disabled={busy || text === loaded.text} onClick={() => void activate()}>
              Activate
            </Button>
            <Button size="sm" variant="outline" onClick={download}>
              Download
            </Button>
            <code className="break-all text-xs text-muted-foreground">
              pg-gql apply {url} metadata.json --expect {loaded.revision}
            </code>
          </div>
        </>
      )}
    </div>
  )
}
