import { useCallback, useEffect, useState, type ReactNode } from "react"
import { CircleAlertIcon, CircleCheckIcon, RefreshCwIcon } from "lucide-react"
import { PageHeader } from "@/components/page"
import { Button } from "@/components/ui/button"
import { useConnection } from "@/features/connection/connection-context"
import { tablesOf } from "@/features/permissions/policy"
import { ActivateDialog } from "@/features/project/ActivateDialog"
import { NeedsProject, type Ready } from "@/features/project/NeedsProject"
import { useProject } from "@/features/project/project-context"
import { href } from "@/lib/route"
import { messageOf } from "@/lib/utils"
import { problemsOf, type Problem } from "./problems"

interface Answers {
  inconsistencies: string
  events: string
}

/** Whether the server is well, and what it serves. */
export function OverviewPage() {
  const { reload } = useProject()
  const [round, setRound] = useState(0)
  return (
    <div className="flex h-full min-h-0 flex-col">
      <PageHeader title="Overview">
        <Button
          variant="outline"
          onClick={() => {
            setRound(round + 1)
            void reload()
          }}
        >
          <RefreshCwIcon /> Refresh
        </Button>
      </PageHeader>
      <div className="min-h-0 flex-1 overflow-y-auto">
        <NeedsProject>{(project) => <Health key={round} project={project} />}</NeedsProject>
      </div>
    </div>
  )
}

function Health({ project }: { project: Ready }) {
  const { schema } = useConnection()
  const { call, changed } = useProject()
  const [answers, setAnswers] = useState<Answers | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [reloading, setReloading] = useState<string | null>(null)

  const ask = useCallback(async () => {
    try {
      const [inconsistencies, events] = await Promise.all([call("/inconsistencies"), call("/events?limit=1")])
      setAnswers({ inconsistencies, events })
    } catch (err) {
      setError(messageOf(err))
    }
  }, [call])
  useEffect(() => void ask(), [ask])

  const { active, metadata } = project
  const problems: Problem[] | null = answers && problemsOf(active, answers.inconsistencies, answers.events)

  return (
    <div className="flex max-w-4xl flex-col gap-6 p-4">
      <section aria-label="Health" className="rounded-lg border">
        {error ? (
          <Line bad>The server&apos;s health could not be read: {error}</Line>
        ) : problems === null ? (
          <p role="status" className="p-3 text-muted-foreground">
            Checking…
          </p>
        ) : problems.length === 0 ? (
          <Line>Everything is well: the metadata fits the database, and no event has failed.</Line>
        ) : (
          <ul className="divide-y">
            {problems.map((problem) => (
              <li key={problem.text}>
                <Line bad>
                  {problem.text}{" "}
                  {problem.fix === "events" && (
                    <a className="font-medium text-primary underline underline-offset-3" href={href("events", "error")}>
                      See them
                    </a>
                  )}
                  {problem.fix === "reload" && (
                    <Button
                      variant="outline"
                      size="xs"
                      className="ml-1"
                      disabled={changed}
                      onClick={() => setReloading(JSON.stringify({ expected: active.revision }))}
                    >
                      Take it up
                    </Button>
                  )}
                </Line>
              </li>
            ))}
          </ul>
        )}
      </section>

      <dl className="grid grid-cols-2 gap-px overflow-hidden rounded-lg border bg-border sm:grid-cols-4">
        <Figure name="Tables" value={tablesOf(metadata).length} to={href("data")} />
        <Figure name="Roles" value={(metadata.roles?.length ?? 0) + (metadata.inherited_roles?.length ?? 0)} to={href("permissions")} />
        <Figure name="Queries" value={schema.queryFields.length} to={href("explorer")} />
        <Figure name="Event triggers" value={metadata.event_triggers?.length ?? 0} to={href("events")} />
      </dl>

      <dl className="grid grid-cols-[max-content_minmax(0,1fr)] gap-x-6 gap-y-2">
        <dt className="text-muted-foreground">Release</dt>
        <dd>{active.release}</dd>
        <dt className="text-muted-foreground">Revision</dt>
        <dd className="truncate font-mono text-[13px]" title={active.revision}>
          {active.revision}
        </dd>
        <dt className="text-muted-foreground">Database</dt>
        <dd>{{ none: "as the revision was made for", additive: "has more than the revision knows", breaking: "no longer fits the revision" }[active.drift]}</dd>
      </dl>
      <ActivateDialog body={reloading} what="Take up the database as it is now" onClose={() => setReloading(null)} />
    </div>
  )
}

function Line({ bad, children }: { bad?: boolean; children: ReactNode }) {
  const Icon = bad ? CircleAlertIcon : CircleCheckIcon
  return (
    <div className="flex items-start gap-2.5 p-3" role={bad ? "alert" : "status"}>
      <Icon className={`mt-0.5 size-4 shrink-0 ${bad ? "text-destructive" : "text-success"}`} aria-hidden="true" />
      <div className="min-w-0 break-words">{children}</div>
    </div>
  )
}

function Figure({ name, value, to }: { name: string; value: number; to: string }) {
  return (
    <div className="relative bg-card p-4 focus-within:bg-accent hover:bg-accent/50">
      <dt className="text-xs text-muted-foreground">{name}</dt>
      <dd className="text-2xl font-semibold tabular-nums tracking-tight">
        <a href={to} aria-label={`${value} ${name.toLowerCase()}`} className="outline-none after:absolute after:inset-0 focus-visible:after:ring-3 focus-visible:after:ring-ring/50">
          {value}
        </a>
      </dd>
    </div>
  )
}
