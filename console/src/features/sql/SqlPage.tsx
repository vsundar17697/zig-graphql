import { lazy, Suspense, useState } from "react"
import { ErrorNote, Field, PageHeader } from "@/components/page"
import { Badge } from "@/components/ui/badge"
import { Button } from "@/components/ui/button"
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from "@/components/ui/dialog"
import { Input } from "@/components/ui/input"
import { Skeleton } from "@/components/ui/skeleton"
import { useConnection } from "@/features/connection/connection-context"
import { useKept } from "@/lib/use-kept"
import { messageOf } from "@/lib/utils"
import { applied, runner, RUNNER_STORAGE_KEY, type States } from "./runner"

const CodeEditor = lazy(() => import("@/components/editor/CodeEditor"))
const NAME = /^[a-z0-9_]{1,60}$/

// Kept while the tab is open, but nowhere a page of another origin or a reload finds it.
let keptToken = ""

/** Schema changes, written as migrations by the local `pg-gql sql` runner. */
export function SqlPage() {
  const { refreshSchema } = useConnection()
  const [url, setUrl] = useState(() => localStorage.getItem(RUNNER_STORAGE_KEY) ?? "http://127.0.0.1:9001")
  const [token, setToken] = useState(keptToken)
  const [name, setName] = useKept("sql-name", "")
  const [sql, setSql] = useKept("sql", "")
  const [down, setDown] = useKept("sql-down", "")
  const [states, setStates] = useState<States | null>(null)
  const [message, setMessage] = useState<{ failed: boolean; text: string } | null>(null)
  const [busy, setBusy] = useState(false)
  const [asking, setAsking] = useState(false)

  const attempt = async (work: () => Promise<{ failed: boolean; text: string } | void>) => {
    setBusy(true)
    setMessage(null)
    try {
      setMessage((await work()) ?? null)
    } catch (err) {
      setMessage({ failed: true, text: messageOf(err) })
    }
    setBusy(false)
  }

  const load = async () => {
    setStates(await runner(url, token).migrations())
    localStorage.setItem(RUNNER_STORAGE_KEY, url)
    keptToken = token
  }

  const apply = () =>
    attempt(async () => {
      setAsking(false)
      const result = await runner(url, token).apply({ name, sql, down })
      await load()
      if (!result.error) {
        setName("")
        setSql("")
        setDown("")
        void refreshSchema()
      }
      return applied(result)
    })

  const ready = states !== null && NAME.test(name) && sql.trim() !== ""

  return (
    <div className="flex h-full min-h-0 flex-col">
      <PageHeader title="SQL" note="Each script becomes the next migration">
        {states && (
          <Button onClick={() => setAsking(true)} disabled={busy || !ready}>
            {busy ? "Applying…" : "Apply migration"}
          </Button>
        )}
      </PageHeader>
      <div className="flex min-h-0 flex-1 flex-col gap-4 overflow-y-auto p-4">
        {message &&
          (message.failed ? (
            <ErrorNote title="Not applied">{message.text}</ErrorNote>
          ) : (
            <p role="status" className="rounded-lg border border-success/40 bg-success/5 p-3 whitespace-pre-wrap">
              {message.text}
            </p>
          ))}
        {!states ? (
          <form
            className="flex max-w-xl flex-col gap-4"
            onSubmit={(event) => {
              event.preventDefault()
              void attempt(load)
            }}
          >
            <p className="text-muted-foreground">
              The server never changes the schema. A runner on your machine does, beside your migrations. Start it and paste the token it prints:
            </p>
            <pre className="rounded-lg border bg-muted/40 p-3 font-mono text-[13px] break-words whitespace-pre-wrap" tabIndex={0} aria-label="Command">
              pg-gql sql tenancy.json targets.json migrations{window.location.origin === "http://localhost:5173" ? "" : ` --origin ${window.location.origin}`}
            </pre>
            <Field label="Runner URL">
              {(id) => <Input id={id} type="url" required spellCheck={false} value={url} onChange={(event) => setUrl(event.target.value)} />}
            </Field>
            <Field label="Token">
              {(id) => <Input id={id} type="password" autoComplete="off" required value={token} onChange={(event) => setToken(event.target.value)} />}
            </Field>
            <Button type="submit" className="self-start" disabled={busy || !token}>
              {busy ? "Connecting…" : "Connect to the runner"}
            </Button>
          </form>
        ) : (
          <div className="grid min-h-0 flex-1 gap-4 lg:grid-cols-[minmax(0,1fr)_18rem]">
            <div className="flex min-h-0 flex-col gap-4">
              <Field label="Name" hint="a–z, 0–9 and _" className="max-w-sm">
                {(id) => (
                  <Input id={id} placeholder="add_albums" spellCheck={false} aria-invalid={name !== "" && !NAME.test(name)} value={name} onChange={(event) => setName(event.target.value)} />
                )}
              </Field>
              <Suspense fallback={<Skeleton className="h-64" />}>
                <Script label="SQL" value={sql} onChange={setSql} className="min-h-48 flex-[3]" placeholder="CREATE TABLE album (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, title text NOT NULL);" />
                <Script label="SQL that undoes it (optional)" value={down} onChange={setDown} className="min-h-24 flex-1" placeholder="DROP TABLE album;" />
              </Suspense>
            </div>
            <Applied states={states} />
          </div>
        )}
      </div>
      <Dialog open={asking} onOpenChange={setAsking}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Apply {name}?</DialogTitle>
            <DialogDescription>
              The runner at {url} writes it as the next migration and runs it on {states?.targets.map((target) => target.target).join(", ")}.
              {down.trim() ? "" : " It has no undo."}
            </DialogDescription>
          </DialogHeader>
          <DialogFooter>
            <Button variant="outline" onClick={() => setAsking(false)}>
              Cancel
            </Button>
            <Button onClick={() => void apply()}>Apply</Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </div>
  )
}

function Script({ label, className, ...editor }: { label: string; className: string; value: string; onChange: (value: string) => void; placeholder: string }) {
  return (
    <div className={`flex flex-col gap-1.5 ${className}`}>
      <span className="text-xs font-medium">{label}</span>
      <CodeEditor language="sql" label={label} className="flex-1 rounded-lg border border-input" {...editor} />
    </div>
  )
}

function Applied({ states }: { states: States }) {
  return (
    <section aria-label="Migrations" className="flex flex-col gap-3">
      {states.targets.map((target) => (
        <div key={`${target.target}/${target.schema}`} className="rounded-lg border">
          <h2 className="border-b px-3 py-2 font-medium">
            {target.target}
            {target.schema && <span className="text-muted-foreground"> · {target.schema}</span>}
          </h2>
          {target.problem && <p className="border-b px-3 py-2 text-destructive">{target.problem}</p>}
          <ol className="max-h-80 overflow-y-auto py-1 font-mono text-xs">
            {target.applied.length + target.pending.length === 0 && <li className="px-3 py-1 font-sans text-muted-foreground">Nothing yet</li>}
            {target.applied.map((migration) => (
              <li key={migration} className="truncate px-3 py-1" title={migration}>
                {migration}
              </li>
            ))}
            {target.pending.map((migration) => (
              <li key={migration} className="flex items-center gap-2 px-3 py-1">
                <span className="truncate" title={migration}>
                  {migration}
                </span>
                <Badge variant="outline" className="font-sans">
                  waiting
                </Badge>
              </li>
            ))}
          </ol>
        </div>
      ))}
    </section>
  )
}
