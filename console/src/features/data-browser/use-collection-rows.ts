import { useCallback, useEffect, useRef, useState } from "react"
import { useConnection } from "@/features/connection/connection-context"
import { TransportError } from "@/lib/graphql/types"
import type { CollectionModel } from "./collection-model"
import { rowsQuery, type Order } from "./values"

export type Row = Record<string, unknown>

export type RowsState =
  | { status: "loading" }
  | { status: "error"; message: string }
  | { status: "ready"; rows: Row[]; total: number | null }

/**
 * One page of a collection (see `rowsQuery` for its order). Total row count rides along
 * from the aggregate root field when the schema exposes one. Refetches on
 * collection/page change; `refresh` is for after mutations.
 */
export function useCollectionRows(collection: CollectionModel, page: number, pageSize: number, order: Order | null, where: Record<string, unknown> | null) {
  const { client } = useConnection()
  const [state, setState] = useState<RowsState>({ status: "loading" })
  const abortRef = useRef<AbortController | null>(null)

  const load = useCallback(() => {
    abortRef.current?.abort()
    const controller = new AbortController()
    abortRef.current = controller

    const query = rowsQuery(collection, order, where !== null)

    setState({ status: "loading" })
    client
      .execute<{ rows: Row[]; total?: { aggregate: { count: number } } }>({
        query,
        variables: { limit: pageSize, offset: page * pageSize, ...(where && { where }) },
        signal: controller.signal,
      })
      .then(({ response }) => {
        if (controller.signal.aborted) return
        if (response.errors?.length || !response.data) {
          setState({
            status: "error",
            message: response.errors?.[0]?.message ?? "no data in response",
          })
          return
        }
        setState({
          status: "ready",
          rows: response.data.rows,
          total: response.data.total?.aggregate.count ?? null,
        })
      })
      .catch((err) => {
        if (controller.signal.aborted) return
        if (err instanceof DOMException && err.name === "AbortError") return
        setState({
          status: "error",
          message: err instanceof TransportError ? err.message : String(err),
        })
      })
  }, [client, collection, page, pageSize, order, where])

  useEffect(() => {
    load()
    return () => abortRef.current?.abort()
  }, [load])

  return { state, refresh: load }
}
