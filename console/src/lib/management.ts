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

/** Why it was refused, with the operations a candidate would break. */
export function refusal(answer: string): string {
  try {
    const { error, breaking } = JSON.parse(answer) as { error?: string; breaking?: string[] }
    if (!error) return answer
    return breaking?.length ? `${error}: ${breaking.join(", ")}` : error
  } catch {
    return answer
  }
}
