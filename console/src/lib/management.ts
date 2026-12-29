import { identityHeaders, type Identity } from "./graphql/identity.ts"

export const MANAGEMENT_STORAGE_KEY = "pg-gql-console.management"

export const defaultManagement = (endpoint: string) => {
  try {
    const url = new URL(endpoint)
    return `${url.protocol}//${url.hostname}:9000`
  } catch {
    return "http://localhost:9000"
  }
}

/** One request to the management listener, as the operator: no role. */
export async function manage(url: string, identity: Identity, path: string, body?: string): Promise<string> {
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
  if (!response.ok) throw new Error(`${response.status}: ${refusal(answer)}`)
  return answer
}

/** What an activation of `body` would do, in a sentence or two. Changes nothing. */
export async function consequences(url: string, identity: Identity, body: string): Promise<string> {
  return consequence(await manage(url, identity, "/revision/check", body))
}

export function consequence(answer: string): string {
  const { revision, previous, roles, breaking } = JSON.parse(answer) as {
    revision: string
    previous: string
    roles: { path: string; change: "added" | "removed" | "changed" }[]
    breaking: string[]
  }
  if (revision === previous) return "It changes nothing."
  const seen = roles.length ? `Access changes for roles ${roles.map((r) => `${r.path} (${r.change})`).join(", ")}.` : "No role's access to tables changes."
  return breaking.length ? `${seen} It breaks ${breaking.join(", ")}, so it will be refused.` : seen
}

/** Why it was refused: what is wrong and where, or the operations a candidate would break. */
export function refusal(answer: string): string {
  try {
    const { error, message, path, breaking } = JSON.parse(answer) as { error?: string; message?: string; path?: string; breaking?: string[] }
    if (!error) return answer
    if (message) return `${error}: ${message} at ${path}`
    return breaking?.length ? `${error}: ${breaking.join(", ")}` : error
  } catch {
    return answer
  }
}
