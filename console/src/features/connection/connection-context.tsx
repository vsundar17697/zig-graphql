import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState, type ReactNode } from "react"
import { toast } from "sonner"
import { GraphQLClient } from "@/lib/graphql/client"
import { identityHeaders, type Identity } from "@/lib/graphql/identity"
import { fetchSchema, type SchemaModel } from "@/lib/graphql/introspection"
import { messageOf } from "@/lib/utils"
import { defaultAddresses, type Addresses } from "./addresses"

const STORAGE_KEY = "pg-gql-console.addresses"

export interface Connection extends Addresses {
  identity: Identity
  client: GraphQLClient
  schema: SchemaModel
  /** Changes with the server or the identity: remount on it to drop what was fetched. */
  key: string
}

interface ConnectionValue {
  /** Null until a server has answered with its schema. */
  connection: Connection | null
  /** The addresses last connected to. */
  addresses: Addresses
  connect: (addresses: Addresses, identity: Identity) => Promise<void>
  disconnect: () => void
  refreshSchema: () => Promise<void>
}

const ConnectionContext = createContext<ConnectionValue | null>(null)

function remembered(): Addresses {
  try {
    return { ...defaultAddresses(window.location), ...(JSON.parse(localStorage.getItem(STORAGE_KEY) ?? "{}") as Partial<Addresses>) }
  } catch {
    return defaultAddresses(window.location)
  }
}

// eslint-disable-next-line react-refresh/only-export-components
export const rememberAddresses = (to: Addresses) => localStorage.setItem(STORAGE_KEY, JSON.stringify(to))

export function ConnectionProvider({ children }: { children: ReactNode }) {
  const [connection, setConnection] = useState<Connection | null>(null)
  const [addresses, setAddresses] = useState(remembered)
  // Only the newest attempt may change who the console is.
  const attempt = useRef(0)

  const connect = useCallback(async (to: Addresses, identity: Identity) => {
    const mine = ++attempt.current
    const client = new GraphQLClient(to.endpoint, identityHeaders(identity))
    const schema = await fetchSchema(client)
    if (mine !== attempt.current) return
    rememberAddresses(to)
    setAddresses(to)
    setConnection({ ...to, identity, client, schema, key: String(mine) })
  }, [])

  const disconnect = useCallback(() => {
    attempt.current++
    setConnection(null)
  }, [])

  const refreshSchema = useCallback(async () => {
    if (!connection) return
    try {
      const schema = await fetchSchema(connection.client)
      setConnection((now) => (now?.key === connection.key ? { ...now, schema } : now))
    } catch (err) {
      toast.error(`The schema could not be read again: ${messageOf(err)}`)
    }
  }, [connection])

  const ends = connection?.identity.expiresAt
  useEffect(() => {
    if (!ends) return
    const timer = setTimeout(
      () => {
        disconnect()
        toast.info("The sign-in expired")
      },
      // A timer holds at most 2^31 - 1 ms.
      Math.min(Math.max(0, ends - Date.now()), 2 ** 31 - 1),
    )
    return () => clearTimeout(timer)
  }, [ends, disconnect])

  const value = useMemo(
    () => ({ connection, addresses, connect, disconnect, refreshSchema }),
    [connection, addresses, connect, disconnect, refreshSchema],
  )
  return <ConnectionContext.Provider value={value}>{children}</ConnectionContext.Provider>
}

// eslint-disable-next-line react-refresh/only-export-components
export function useConnections(): ConnectionValue {
  const value = useContext(ConnectionContext)
  if (!value) throw new Error("useConnections must be used inside <ConnectionProvider>")
  return value
}

/** The connection, on pages, which are shown only while there is one. */
// eslint-disable-next-line react-refresh/only-export-components
export function useConnection(): Connection & Pick<ConnectionValue, "refreshSchema"> {
  const { connection, refreshSchema } = useConnections()
  if (!connection) throw new Error("useConnection must be used while connected")
  return { ...connection, refreshSchema }
}

