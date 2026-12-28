import { refusal } from "../../lib/management.ts"

export interface Problem {
  text: string
  /** Where it is put right, if from here. */
  fix?: "events" | "reload"
}

/** What an operator should know, worst first, from what the management listener answers. */
export function problemsOf(active: { draining: boolean; drift: string }, inconsistencies: string, events: string): Problem[] {
  const { error, missing } = JSON.parse(inconsistencies) as { error: string | null; missing: { type: string; name: string }[] }
  const { counts } = JSON.parse(events) as { counts: { trigger_name: string; status: string; events: number }[] }
  const problems: Problem[] = []
  if (missing.length)
    problems.push({ text: `The database no longer has what the metadata names: ${missing.map((each) => `${each.type} ${each.name}`).join(", ")}.` })
  if (error) problems.push({ text: `The metadata would not start on the database as it is now: ${refusal(inconsistencies)}.` })
  for (const { trigger_name, events: count } of counts.filter((each) => each.status === "error"))
    problems.push({ text: `${count} ${count === 1 ? "event" : "events"} of ${trigger_name} could not be delivered.`, fix: "events" })
  if (active.drift === "additive" || (active.drift === "breaking" && !error && !missing.length))
    problems.push({ text: "The database has changed since the revision was made. The server still serves what it knew.", fix: "reload" })
  if (active.draining) problems.push({ text: "An earlier revision still answers requests that began before the last change." })
  return problems
}
