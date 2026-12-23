export const RUNNER_STORAGE_KEY = "pg-gql-console.sql-runner"

export interface States {
  targets: { target: string; schema: string; applied: string[]; pending: string[]; problem: string | null }[]
}

export interface Authored {
  name: string
  error: string | null
  message: string
  kept: boolean
}

/** The local `pg-gql sql` process. The server's own credentials are never sent to it. */
export function runner(url: string, token: string, send: typeof fetch = fetch) {
  const call = async (body?: string) => {
    const response = await send(`${url.replace(/\/$/, "")}/migrations`, {
      method: body === undefined ? "GET" : "POST",
      headers: { authorization: `Bearer ${token}`, ...(body !== undefined && { "content-type": "application/json" }) },
      body,
      cache: "no-store",
    })
    const answer = (await response.json()) as Record<string, unknown>
    // A script PostgreSQL refused is an answer about the script, not a failed call.
    if (!response.ok && !(response.status === 422 && "name" in answer)) {
      throw new Error(`${response.status}: ${String(answer.error)}`)
    }
    return answer
  }
  return {
    migrations: async () => (await call()) as unknown as States,
    apply: async ({ name, sql, down }: { name: string; sql: string; down: string }) =>
      (await call(JSON.stringify({ name, sql, ...(down.trim() && { down }) }))) as unknown as Authored,
  }
}

export function applied(result: Authored): { failed: boolean; text: string } {
  if (!result.error) {
    return {
      failed: false,
      text: `${result.name} is applied. A new table is served once it is added under Permissions, or after \`pg-gql reload\`.`,
    }
  }
  const after = result.kept
    ? `${result.name} is kept because part of it may have run. Fix the cause and run \`pg-gql migrate\`.`
    : "Nothing changed and no file was kept."
  return { failed: true, text: `${result.message || result.error}\n${after}` }
}
