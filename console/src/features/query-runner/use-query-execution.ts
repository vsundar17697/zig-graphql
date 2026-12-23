import { useCallback, useEffect, useRef, useState } from "react"
import { useConnection } from "@/features/connection/connection-context"
import { parseJsonExact } from "@/lib/graphql/json"
import { isSubscription } from "@/lib/graphql/subscription"
import { TransportError, type ExecuteResult, type GraphQLResponse } from "@/lib/graphql/types"

export type ExecutionState =
  | { status: "idle" }
  | { status: "running" }
  /** A subscription: its newest answer, and how many there have been. */
  | { status: "live"; response: GraphQLResponse | null; count: number }
  | { status: "done"; result: ExecuteResult }
  | { status: "transport-error"; message: string }

/**
 * Owns one document execution at a time: running a new one aborts the old,
 * transport failures and GraphQL-envelope errors surface as distinct states
 * (envelope errors are still a "done" — the server answered).
 */
export function useQueryExecution() {
  const { client } = useConnection()
  const [state, setState] = useState<ExecutionState>({ status: "idle" })
  const abortRef = useRef<AbortController | null>(null)

  const stop = useCallback(() => {
    abortRef.current?.abort()
    setState((now) =>
      now.status === "live" && now.response
        ? { status: "done", result: { response: now.response, durationMs: null } }
        : { status: "idle" },
    )
  }, [])
  // Whoever connects next does not go on reading as the last one.
  useEffect(() => stop, [client, stop])

  const run = useCallback(
    async (query: string, variablesJson: string) => {
      let variables: Record<string, unknown> | undefined
      const trimmed = variablesJson.trim()
      if (trimmed.length > 0) {
        try {
          variables = parseJsonExact(trimmed) as Record<string, unknown>
        } catch (err) {
          setState({
            status: "transport-error",
            message: `variables pane is not valid JSON: ${err instanceof Error ? err.message : String(err)}`,
          })
          return
        }
        if (typeof variables !== "object" || variables === null || Array.isArray(variables)) {
          setState({ status: "transport-error", message: "variables must be a JSON object" })
          return
        }
      }

      abortRef.current?.abort()
      const controller = new AbortController()
      abortRef.current = controller

      if (isSubscription(query)) {
        setState({ status: "live", response: null, count: 0 })
        const leave = client.subscribe(
          { query, variables },
          {
            next: (response) => setState((now) => ({ status: "live", response, count: now.status === "live" ? now.count + 1 : 1 })),
            end: (reason) => setState({ status: "transport-error", message: reason ?? "the server ended the subscription" }),
          },
        )
        controller.signal.addEventListener("abort", leave)
        return
      }

      setState({ status: "running" })
      try {
        const result = await client.execute({ query, variables, signal: controller.signal })
        if (!controller.signal.aborted) setState({ status: "done", result })
      } catch (err) {
        if (controller.signal.aborted) return
        if (err instanceof DOMException && err.name === "AbortError") return
        setState({
          status: "transport-error",
          message: err instanceof TransportError ? err.message : String(err),
        })
      }
    },
    [client],
  )

  return { state, run, stop }
}
