import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react"
import { GraphQLClient } from "@/lib/graphql/client"
import { anonymous, identityHeaders, type Identity } from "@/lib/graphql/identity"
import { fetchSchema, type SchemaModel } from "@/lib/graphql/introspection"

const ENDPOINT_STORAGE_KEY = "pg-gql-console.endpoint"
const DEFAULT_ENDPOINT = "http://localhost:8080/v1/graphql"

export type SchemaState =
  | { status: "loading" }
  | { status: "error"; message: string }
  | { status: "ready"; schema: SchemaModel }

interface ConnectionValue {
  endpoint: string
  setEndpoint: (endpoint: string) => void
  identity: Identity
  setIdentity: (identity: Identity) => void
  /** Changes with the endpoint or the identity: remount on it to drop what was fetched. */
  connectionKey: string
  client: GraphQLClient
  schemaState: SchemaState
  /** Re-runs introspection against the current endpoint. */
  refreshSchema: () => void
}

const ConnectionContext = createContext<ConnectionValue | null>(null)

export function ConnectionProvider({ children }: { children: ReactNode }) {
  const [endpoint, setEndpointState] = useState(
    () => localStorage.getItem(ENDPOINT_STORAGE_KEY) ?? DEFAULT_ENDPOINT,
  )
  const [identity, setIdentity] = useState<Identity>(anonymous)
  const client = useMemo(
    () => new GraphQLClient(endpoint, identityHeaders(identity)),
    [endpoint, identity],
  )
  // A schema belongs to the client that fetched it: another one sees "loading",
  // never what the last identity saw.
  const [fetched, setFetched] = useState<{ client: GraphQLClient; state: SchemaState } | null>(null)
  const schemaState = useMemo<SchemaState>(
    () => (fetched?.client === client ? fetched.state : { status: "loading" }),
    [fetched, client],
  )
  const [generation, setGeneration] = useState<{ client: GraphQLClient; count: number }>({ client, count: 0 })
  if (generation.client !== client) setGeneration({ client, count: generation.count + 1 })
  const connectionKey = String(generation.count)

  const setEndpoint = useCallback((next: string) => {
    localStorage.setItem(ENDPOINT_STORAGE_KEY, next)
    setEndpointState(next)
  }, [])

  // One in-flight introspection at a time; endpoint changes abort the stale one.
  const abortRef = useRef<AbortController | null>(null)
  const refreshSchema = useCallback(() => {
    abortRef.current?.abort()
    const controller = new AbortController()
    abortRef.current = controller

    setFetched({ client, state: { status: "loading" } })
    fetchSchema(client, controller.signal)
      .then((schema) => setFetched({ client, state: { status: "ready", schema } }))
      .catch((err) => {
        if (controller.signal.aborted) return
        setFetched({
          client,
          state: { status: "error", message: err instanceof Error ? err.message : String(err) },
        })
      })
  }, [client])

  useEffect(() => {
    refreshSchema()
    return () => abortRef.current?.abort()
  }, [refreshSchema])

  const value = useMemo(
    () => ({ endpoint, setEndpoint, identity, setIdentity, connectionKey, client, schemaState, refreshSchema }),
    [endpoint, setEndpoint, identity, connectionKey, client, schemaState, refreshSchema],
  )

  return <ConnectionContext.Provider value={value}>{children}</ConnectionContext.Provider>
}

// eslint-disable-next-line react-refresh/only-export-components
export function useConnection(): ConnectionValue {
  const ctx = useContext(ConnectionContext)
  if (!ctx) throw new Error("useConnection must be used inside <ConnectionProvider>")
  return ctx
}
