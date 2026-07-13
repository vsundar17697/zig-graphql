import { useCallback, useEffect, useRef, useState } from "react"
import { useConnection } from "@/features/connection/connection-context"
import { TransportError } from "@/lib/graphql/types"
import type { CollectionModel } from "./collection-model"

export type Row = Record<string, unknown>

export type RowsState =
  | { status: "loading" }
  | { status: "error"; message: string }
  | { status: "ready"; rows: Row[]; total: number | null }

/**
 * One page of a collection, ordered by primary key (falling back to the
 * first column) so pagination is deterministic. Total row count rides along
 * from the aggregate root field when the schema exposes one. Refetches on
 * collection/page change; `refresh` is for after mutations.
 */
export function useCollectionRows(collection: CollectionModel, page: number, pageSize: number) {
  const { client } = useConnection()
  const [state, setState] = useState<RowsState>({ status: "loading" })
  const abortRef = useRef<AbortController | null>(null)

  const load = useCallback(() => {
    abortRef.current?.abort()
    const controller = new AbortController()
    abortRef.current = controller

    const orderColumn = collection.pkColumns[0]?.name ?? collection.columns[0]?.name
    const orderArg = orderColumn ? `, order_by: [{ ${orderColumn}: asc }]` : ""
    const columns = collection.columns.map((c) => c.name).join("\n      ")
    const aggregate = collection.aggregateField
      ? `\n  total: ${collection.aggregateField} { count }`
      : ""
    const query = `query BrowseRows($limit: Int, $offset: Int) {
  rows: ${collection.name}(limit: $limit, offset: $offset${orderArg}) {
      ${columns}
  }${aggregate}
}`

    setState({ status: "loading" })
    client
      .execute<{ rows: Row[]; total?: { count: number } }>({
        query,
        variables: { limit: pageSize, offset: page * pageSize },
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
          total: response.data.total?.count ?? null,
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
  }, [client, collection, page, pageSize])

  useEffect(() => {
    load()
    return () => abortRef.current?.abort()
  }, [load])

  return { state, refresh: load }
}
