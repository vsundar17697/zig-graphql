import { useState } from "react"
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert"
import { Button } from "@/components/ui/button"
import { Input } from "@/components/ui/input"
import { Textarea } from "@/components/ui/textarea"
import { useConnection } from "@/features/connection/connection-context"
import { applied, runner, RUNNER_STORAGE_KEY, type States } from "./runner"

/** Schema changes, written as migrations by the local `pg-gql sql` runner. */
export function SqlPage() {
  const { refreshSchema } = useConnection()
  const [url, setUrl] = useState(() => localStorage.getItem(RUNNER_STORAGE_KEY) ?? "http://127.0.0.1:9001")
  const [token, setToken] = useState("")
  const [name, setName] = useState("")
  const [sql, setSql] = useState("")
  const [down, setDown] = useState("")
  const [states, setStates] = useState<States | null>(null)
  const [message, setMessage] = useState<{ failed: boolean; text: string } | null>(null)
  const [busy, setBusy] = useState(false)

  const attempt = async (work: () => Promise<{ failed: boolean; text: string } | void>) => {
    setBusy(true)
    setMessage(null)
    try {
      setMessage((await work()) ?? null)
    } catch (err) {
      setMessage({ failed: true, text: err instanceof Error ? err.message : String(err) })
    }
    setBusy(false)
  }

  const load = async () => {
    localStorage.setItem(RUNNER_STORAGE_KEY, url)
    setStates(await runner(url, token).migrations())
  }

  const apply = () =>
    attempt(async () => {
      if (!window.confirm(`Write ${name} and apply it through ${url}?`)) return
      const result = await runner(url, token).apply({ name, sql, down })
      await load()
      if (!result.error) {
        setName("")
        setSql("")
        setDown("")
        refreshSchema()
      }
      return applied(result)
    })

  return (
    <div className="mx-auto flex h-full w-full max-w-4xl flex-col gap-4 overflow-y-auto p-4">
      <p className="text-sm text-muted-foreground">
        Run <code>pg-gql sql &lt;tenancy&gt; &lt;targets&gt; &lt;migrations&gt;</code> beside your migrations and paste the
        token it prints. Each script becomes the next migration file.
      </p>
      <form
        className="flex flex-wrap items-end gap-2"
        onSubmit={(event) => {
          event.preventDefault()
          void attempt(load)
        }}
      >
        <label className="flex min-w-48 flex-1 flex-col gap-1 text-sm">
          Runner URL
          <Input value={url} onChange={(event) => setUrl(event.target.value)} />
        </label>
        <label className="flex min-w-48 flex-1 flex-col gap-1 text-sm">
          Token
          <Input type="password" autoComplete="off" value={token} onChange={(event) => setToken(event.target.value)} />
        </label>
        <Button type="submit" variant="outline" disabled={busy || !token}>
          Load migrations
        </Button>
      </form>

      {states && (
        <ul className="rounded-md border p-3 font-mono text-xs">
          {states.targets.map((target) => (
            <li key={`${target.target}/${target.schema}`}>
              <strong>
                {target.target}
                {target.schema && ` · ${target.schema}`}
              </strong>
              : {target.applied.join(", ") || "nothing applied"}
              {target.pending.length > 0 && ` — pending: ${target.pending.join(", ")}`}
              {target.problem && ` — ${target.problem}`}
            </li>
          ))}
        </ul>
      )}

      <form
        className="flex flex-col gap-2"
        onSubmit={(event) => {
          event.preventDefault()
          void apply()
        }}
      >
        <label className="flex flex-col gap-1 text-sm">
          Name (a–z, 0–9, _)
          <Input value={name} pattern="[a-z0-9_]{1,60}" onChange={(event) => setName(event.target.value)} />
        </label>
        <label className="flex flex-col gap-1 text-sm">
          SQL
          <Textarea className="min-h-40 font-mono" spellCheck={false} value={sql} onChange={(event) => setSql(event.target.value)} />
        </label>
        <label className="flex flex-col gap-1 text-sm">
          Undo SQL (optional)
          <Textarea className="min-h-20 font-mono" spellCheck={false} value={down} onChange={(event) => setDown(event.target.value)} />
        </label>
        <Button type="submit" className="self-start" disabled={busy || !token || !name || !sql.trim()}>
          Apply as migration
        </Button>
      </form>

      {message && (
        <Alert variant={message.failed ? "destructive" : "default"}>
          <AlertTitle>{message.failed ? "Not applied" : "Done"}</AlertTitle>
          <AlertDescription className="whitespace-pre-wrap">{message.text}</AlertDescription>
        </Alert>
      )}
    </div>
  )
}
