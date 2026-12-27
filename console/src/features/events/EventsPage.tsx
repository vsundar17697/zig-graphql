import { useCallback, useEffect, useState } from "react"
import { RefreshCwIcon } from "lucide-react"
import { toast } from "sonner"
import { Empty, ErrorNote, PageHeader, Select } from "@/components/page"
import { Badge } from "@/components/ui/badge"
import { Button } from "@/components/ui/button"
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from "@/components/ui/dialog"
import { Skeleton } from "@/components/ui/skeleton"
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from "@/components/ui/table"
import { NeedsProject } from "@/features/project/NeedsProject"
import { useProject } from "@/features/project/project-context"
import { go, useRoute } from "@/lib/route"
import { messageOf } from "@/lib/utils"

interface Event {
  id: string
  trigger_name: string
  schema_name: string
  table_name: string
  /** Whose it is, where there are tenants. */
  tenant?: string | null
  status: "pending" | "sending" | "delivered" | "error"
  tries: number
  created_at: string
  next_attempt_at: string | null
  payload: unknown
}

interface Attempt {
  url: string | null
  http_status: number | null
  response: string | null
  at: string
}

const words = { pending: "waiting", sending: "being sent", delivered: "delivered", error: "failed" }
const when = (at: string) => new Date(at).toLocaleString()

/** What event triggers have sent, are to send, and could not. */
export function EventsPage() {
  return (
    <div className="flex h-full min-h-0 flex-col">
      <NeedsProject>{({ metadata }) => <Events triggers={(metadata.event_triggers ?? []).map((trigger) => trigger.name)} />}</NeedsProject>
    </div>
  )
}

function Events({ triggers }: { triggers: string[] }) {
  const { call } = useProject()
  const { detail: status } = useRoute()
  const [trigger, setTrigger] = useState("")
  const [events, setEvents] = useState<Event[] | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [open, setOpen] = useState<string | null>(null)

  const load = useCallback(async () => {
    const query = new URLSearchParams({ limit: "100", ...(status && { status }), ...(trigger && { trigger }) })
    try {
      setEvents((JSON.parse(await call(`/events?${query}`)) as { events: Event[] }).events)
      setError(null)
    } catch (err) {
      setError(messageOf(err))
    }
  }, [call, status, trigger])
  useEffect(() => void load(), [load])

  const tenants = events?.some((event) => event.tenant)

  return (
    <>
      <PageHeader title="Events" note="The newest 100">
        <Select aria-label="Trigger" value={trigger} onChange={(event) => setTrigger(event.target.value)}>
          <option value="">Every trigger</option>
          {triggers.map((name) => (
            <option key={name}>{name}</option>
          ))}
        </Select>
        <Select aria-label="Status" value={status} onChange={(event) => go("events", event.target.value)}>
          <option value="">Any status</option>
          {Object.entries(words).map(([value, word]) => (
            <option key={value} value={value}>
              {word}
            </option>
          ))}
        </Select>
        <Button variant="outline" onClick={() => void load()}>
          <RefreshCwIcon /> Refresh
        </Button>
      </PageHeader>
      <div className="min-h-0 flex-1 overflow-auto">
        {error ? (
          <ErrorNote title="The events could not be read" className="m-4">
            {error}
          </ErrorNote>
        ) : events === null ? (
          <Skeleton className="m-4 h-32" />
        ) : events.length === 0 ? (
          <Empty title={triggers.length === 0 && !status ? "No event triggers yet" : "No events here"}>
            {triggers.length === 0 && !status && (
              <>
                Declare one under <code>event_triggers</code> in the metadata, and changes to its table are sent to your URL.
              </>
            )}
          </Empty>
        ) : (
          <Table>
            <TableHeader>
              <TableRow>
                <TableHead className="px-4">Trigger</TableHead>
                <TableHead>Table</TableHead>
                {tenants && <TableHead>Tenant</TableHead>}
                <TableHead>Status</TableHead>
                <TableHead>Attempts</TableHead>
                <TableHead>Written</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {events.map((event) => (
                <TableRow key={event.id} className="cursor-pointer" onClick={() => setOpen(event.id)}>
                  <TableCell className="px-4">
                    <button type="button" className="rounded font-mono text-[13px] outline-none hover:underline focus-visible:ring-3 focus-visible:ring-ring/50">
                      {event.trigger_name}
                    </button>
                  </TableCell>
                  <TableCell className="font-mono text-[13px]">
                    {event.schema_name}.{event.table_name}
                  </TableCell>
                  {tenants && <TableCell className="font-mono text-[13px]">{event.tenant}</TableCell>}
                  <TableCell>
                    <Status of={event.status} />
                  </TableCell>
                  <TableCell className="tabular-nums">{event.tries}</TableCell>
                  <TableCell>{when(event.created_at)}</TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
        )}
      </div>
      {open && <Detail key={open} id={open} onClose={() => setOpen(null)} onChanged={() => void load()} />}
    </>
  )
}

const Status = ({ of }: { of: Event["status"] }) => (
  <Badge variant={of === "error" ? "destructive" : "secondary"} className={of === "delivered" ? "text-success" : ""}>
    {words[of]}
  </Badge>
)

function Detail({ id, onClose, onChanged }: { id: string; onClose: () => void; onChanged: () => void }) {
  const { call } = useProject()
  const [found, setFound] = useState<{ event: Event; invocations: Attempt[] } | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)

  useEffect(() => {
    call(`/events/${id}`)
      .then((answer) => setFound(JSON.parse(answer) as { event: Event; invocations: Attempt[] }))
      .catch((err) => setError(messageOf(err)))
  }, [call, id])

  const redeliver = async () => {
    setBusy(true)
    try {
      await call(`/events/${id}/redeliver`, "{}")
      toast.success("The event is sent again")
      onChanged()
      onClose()
    } catch (err) {
      setError(messageOf(err))
      setBusy(false)
    }
  }

  return (
    <Dialog open onOpenChange={(open) => !open && onClose()}>
      <DialogContent className="max-h-[90dvh] overflow-y-auto sm:max-w-2xl">
        <DialogHeader>
          <DialogTitle>{found?.event.trigger_name ?? "Event"}</DialogTitle>
          <DialogDescription className="font-mono">{id}</DialogDescription>
        </DialogHeader>
        {error && <ErrorNote title="That did not work">{error}</ErrorNote>}
        {found && (
          <>
            <p className="flex flex-wrap items-center gap-2">
              <Status of={found.event.status} />
              {found.event.tenant && <span className="font-mono text-[13px]">{found.event.tenant}</span>}
              {found.event.next_attempt_at && <span className="text-muted-foreground">next attempt {when(found.event.next_attempt_at)}</span>}
            </p>
            <section className="flex min-w-0 flex-col gap-2">
              <h3 className="font-medium">Attempts</h3>
              {found.invocations.length === 0 && <p className="text-muted-foreground">None yet.</p>}
              <ul className="flex flex-col gap-2">
                {found.invocations.map((attempt, index) => (
                  <li key={index} className="rounded-lg border p-2.5">
                    <p>
                      <span className="font-medium">{attempt.http_status ?? "No answer"}</span>{" "}
                      <span className="text-muted-foreground">
                        {when(attempt.at)} {attempt.url && `to ${attempt.url}`}
                      </span>
                    </p>
                    {attempt.response && <pre className="mt-1 max-h-32 overflow-auto font-mono text-xs whitespace-pre-wrap">{attempt.response}</pre>}
                  </li>
                ))}
              </ul>
            </section>
            <section className="flex min-w-0 flex-col gap-2">
              <h3 className="font-medium">What it carries</h3>
              <pre tabIndex={0} aria-label="Payload" className="max-h-64 overflow-auto rounded-lg border bg-muted/40 p-3 font-mono text-xs">
                {JSON.stringify(found.event.payload, null, 2)}
              </pre>
            </section>
          </>
        )}
        <DialogFooter>
          <Button variant="outline" onClick={onClose}>
            Close
          </Button>
          <Button onClick={() => void redeliver()} disabled={busy || !found || found.event.status === "sending"}>
            Send again
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  )
}
