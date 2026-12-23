import { parseJsonExact } from "./json.ts"
import type { GraphQLResponse } from "./types.ts"

const PROTOCOL = "graphql-transport-ws"

/** Whether a document's operation is a subscription, which HTTP does not answer. */
export function isSubscription(document: string): boolean {
  const bare = document.replace(/"""[\s\S]*?"""|"(?:\\.|[^"\\\n])*"|#.*/g, "")
  let depth = 0
  for (const [token] of bare.matchAll(/[{}]|[^\s{}]+/g)) {
    if (token === "{") depth++
    else if (token === "}") depth--
    else if (depth === 0 && /^subscription\b/.test(token)) return true
  }
  return false
}

export function socketUrl(endpoint: string): string {
  const url = new URL(endpoint, globalThis.location?.href)
  url.protocol = url.protocol === "https:" ? "wss:" : "ws:"
  return url.href
}

export interface Subscriber {
  next(response: GraphQLResponse): void
  /** It is over: with why, unless the server had simply no more to say. */
  end(reason?: string): void
}

/** Follows one subscription on a connection of its own. Returns what stops it. */
export function subscribe(
  endpoint: string,
  headers: Record<string, string>,
  payload: { query: string; variables?: Record<string, unknown> | undefined },
  to: Subscriber,
): () => void {
  const socket = new WebSocket(socketUrl(endpoint), PROTOCOL)
  let over = false
  const end = (reason?: string) => {
    if (over) return
    over = true
    socket.close(1000)
    to.end(reason)
  }
  const send = (message: object) => socket.send(JSON.stringify(message))
  // A page cannot put headers on the connection, so its first message has them.
  socket.onopen = () => send({ type: "connection_init", payload: { headers } })
  socket.onmessage = ({ data }) => {
    if (over) return
    const message = parseJsonExact(String(data)) as { type: string; payload?: unknown }
    if (message.type === "connection_ack") send({ id: "1", type: "subscribe", payload })
    else if (message.type === "ping") send({ type: "pong" })
    else if (message.type === "next") to.next(message.payload as GraphQLResponse)
    else if (message.type === "error") end((message.payload as { message: string }[]).map((e) => e.message).join("; "))
    else if (message.type === "complete") end()
  }
  socket.onclose = ({ code, reason }) =>
    end(
      code === 1006
        ? `cannot follow ${socketUrl(endpoint)}: is the server running, and this page's origin in PG_GQL_CORS_ORIGINS?`
        : `the server closed the connection: ${code} ${reason}`,
    )
  return () => {
    over = true
    socket.close(1000)
  }
}
