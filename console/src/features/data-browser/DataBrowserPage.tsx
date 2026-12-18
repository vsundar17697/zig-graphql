import { useMemo, useState } from "react"
import { toast } from "sonner"
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert"
import { Badge } from "@/components/ui/badge"
import { Button } from "@/components/ui/button"
import { ScrollArea } from "@/components/ui/scroll-area"
import { Skeleton } from "@/components/ui/skeleton"
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table"
import { useConnection } from "@/features/connection/connection-context"
import { deriveCollections, type CollectionModel } from "./collection-model"
import { useCollectionRows, type Row } from "./use-collection-rows"
import { RowFormDialog } from "./RowFormDialog"
import { toText } from "./values"

const PAGE_SIZE = 25

/** Hasura-style Data tab: collections on the left, a paginated row grid on
 * the right, with insert/edit/delete wired to the generated mutations. */
export function DataBrowserPage() {
  const { schemaState } = useConnection()
  const [selectedName, setSelectedName] = useState<string | null>(null)

  const collections = useMemo(
    () => (schemaState.status === "ready" ? deriveCollections(schemaState.schema) : []),
    [schemaState],
  )

  if (schemaState.status === "loading") {
    return <div className="p-4 text-xs text-muted-foreground">Loading schema…</div>
  }
  if (schemaState.status === "error") {
    return (
      <Alert variant="destructive" className="m-4 w-auto">
        <AlertTitle>Schema unavailable</AlertTitle>
        <AlertDescription className="font-mono text-xs">{schemaState.message}</AlertDescription>
      </Alert>
    )
  }

  const selected = collections.find((c) => c.name === selectedName) ?? collections[0] ?? null

  return (
    <div className="grid h-full grid-cols-[minmax(0,1fr)] grid-rows-[10rem_minmax(0,1fr)] md:grid-cols-[220px_minmax(0,1fr)] md:grid-rows-1">
      <aside className="min-h-0 border-b md:border-r md:border-b-0">
        <ScrollArea className="h-full">
          <div className="p-3">
            <h3 className="mb-1.5 text-[11px] font-semibold uppercase tracking-wide text-muted-foreground">
              Collections
            </h3>
            <ul className="space-y-0.5">
              {collections.map((c) => (
                <li key={c.name}>
                  <button
                    type="button"
                    onClick={() => setSelectedName(c.name)}
                    className={`w-full truncate rounded px-2 py-1 text-left font-mono text-xs hover:bg-accent ${
                      selected?.name === c.name ? "bg-accent" : ""
                    }`}
                  >
                    {c.name}
                  </button>
                </li>
              ))}
            </ul>
          </div>
        </ScrollArea>
      </aside>
      {selected ? (
        <CollectionGrid key={selected.name} collection={selected} />
      ) : (
        <div className="p-4 text-xs text-muted-foreground">no collections exposed</div>
      )}
    </div>
  )
}

function CollectionGrid({ collection }: { collection: CollectionModel }) {
  const { client } = useConnection()
  const [page, setPage] = useState(0)
  const { state, refresh } = useCollectionRows(collection, page, PAGE_SIZE)
  const [insertOpen, setInsertOpen] = useState(false)
  const [editingRow, setEditingRow] = useState<Row | null>(null)

  const nullable = new Set(
    collection.columns.filter((c) => !c.displayType.endsWith("!")).map((c) => c.name),
  )

  const pkArgs = (row: Row) =>
    Object.fromEntries(collection.pkColumns.map((pk) => [pk.name, row[pk.name]]))

  /** Runs one generated mutation; returns an error message or null. */
  const runMutation = async (
    label: string,
    document: string,
    variables: Record<string, unknown>,
  ): Promise<string | null> => {
    try {
      const { response } = await client.execute({ query: document, variables })
      if (response.errors?.length) return response.errors[0].message
      toast.success(label)
      refresh()
      return null
    } catch (err) {
      return err instanceof Error ? err.message : String(err)
    }
  }

  const returning = collection.pkColumns[0]?.name ?? collection.columns[0]?.name ?? "__typename"

  const insertRow = (values: Record<string, unknown>) => {
    const insert = collection.insert!
    const input = `${collection.typeName}_insert_input`
    const document = `mutation Insert($objects: [${input}!]!) {
  ${insert.mutation}(objects: $objects) { affected_rows }
}`
    return runMutation(`inserted into ${collection.name}`, document, { objects: [values] })
  }

  const updateRow = (row: Row, values: Record<string, unknown>) =>
    runMutation(
      `updated ${collection.name}`,
      `mutation Update($pk: ${collection.typeName}_pk_columns_input!, $set: ${collection.typeName}_set_input!) {
  ${collection.update!.mutation}(pk_columns: $pk, _set: $set) { ${returning} }
}`,
      { pk: pkArgs(row), set: values },
    )

  const deleteRow = async (row: Row) => {
    const pk = pkArgs(row)
    const label = Object.entries(pk)
      .map(([k, v]) => `${k}=${String(v)}`)
      .join(", ")
    if (!window.confirm(`Delete the ${collection.typeName} row with ${label}?`)) return
    const failure = await runMutation(
      `deleted from ${collection.name}`,
      `mutation Delete(${collection.delete!.args.map((arg) => `$${arg}`).join(", ")}) {
  ${collection.delete!.mutation}(${Object.keys(pk).map((name) => `${name}: $${name}`).join(", ")}) { ${returning} }
}`,
      pk,
    )
    if (failure) toast.error(failure)
  }

  return (
    <section className="flex min-h-0 flex-col">
      <div className="flex items-center gap-2 border-b px-3 py-1.5">
        <span className="font-mono text-xs font-medium">{collection.name}</span>
        {state.status === "ready" && state.total !== null && (
          <Badge variant="outline" className="text-[10px]">
            {state.total} row{state.total === 1 ? "" : "s"}
          </Badge>
        )}
        <div className="ml-auto flex items-center gap-1.5">
          <Button variant="ghost" size="sm" className="h-6 px-2 text-xs" onClick={refresh}>
            Refresh
          </Button>
          {collection.insert && (
            <Button size="sm" className="h-6 px-2 text-xs" onClick={() => setInsertOpen(true)}>
              + Insert row
            </Button>
          )}
        </div>
      </div>

      <ScrollArea className="min-h-0 flex-1">
        <GridBody
          collection={collection}
          state={state}
          onEdit={collection.update ? setEditingRow : undefined}
          onDelete={collection.delete ? deleteRow : undefined}
        />
      </ScrollArea>

      <footer className="flex items-center justify-end gap-2 border-t px-3 py-1.5 text-xs">
        <span className="text-muted-foreground">page {page + 1}</span>
        <Button
          variant="outline"
          size="sm"
          className="h-6 px-2 text-xs"
          disabled={page === 0}
          onClick={() => setPage((p) => p - 1)}
        >
          ← Prev
        </Button>
        <Button
          variant="outline"
          size="sm"
          className="h-6 px-2 text-xs"
          disabled={state.status !== "ready" || state.rows.length < PAGE_SIZE}
          onClick={() => setPage((p) => p + 1)}
        >
          Next →
        </Button>
      </footer>

      {collection.insert && (
        <RowFormDialog
          open={insertOpen}
          onOpenChange={setInsertOpen}
          title={`Insert into ${collection.name}`}
          fields={collection.insert.fields}
          submitLabel="Insert"
          nullable={nullable}
          onSubmit={({ values }) => insertRow(values)}
        />
      )}
      {collection.update && (
        <RowFormDialog
          open={editingRow !== null}
          onOpenChange={(open) => !open && setEditingRow(null)}
          title={`Edit ${collection.typeName}`}
          description={
            editingRow
              ? collection.pkColumns.map((pk) => `${pk.name}=${String(editingRow[pk.name])}`).join(", ")
              : undefined
          }
          fields={collection.update.setFields}
          initialValues={editingRow ?? undefined}
          submitLabel="Save changes"
          nullable={nullable}
          onSubmit={({ values }) => updateRow(editingRow!, values)}
        />
      )}
    </section>
  )
}

const rowKey = (collection: CollectionModel, row: Row, index: number) =>
  collection.pkColumns.length
    ? JSON.stringify(collection.pkColumns.map((pk) => row[pk.name]))
    : index

function GridBody({
  collection,
  state,
  onEdit,
  onDelete,
}: {
  collection: CollectionModel
  state: ReturnType<typeof useCollectionRows>["state"]
  onEdit?: (row: Row) => void
  onDelete?: (row: Row) => void
}) {
  if (state.status === "loading") {
    return (
      <div className="space-y-2 p-3">
        {Array.from({ length: 6 }, (_, i) => (
          <Skeleton key={i} className="h-6 w-full" />
        ))}
      </div>
    )
  }
  if (state.status === "error") {
    return (
      <Alert variant="destructive" className="m-3 w-auto">
        <AlertTitle>Could not load rows</AlertTitle>
        <AlertDescription className="font-mono text-xs">{state.message}</AlertDescription>
      </Alert>
    )
  }

  const hasActions = onEdit !== undefined || onDelete !== undefined

  return (
    <Table>
      <TableHeader>
        <TableRow>
          {collection.columns.map((c) => (
            <TableHead key={c.name} className="font-mono text-xs" title={c.displayType}>
              {c.name}
            </TableHead>
          ))}
          {hasActions && <TableHead className="w-24" />}
        </TableRow>
      </TableHeader>
      <TableBody>
        {state.rows.length === 0 && (
          <TableRow>
            <TableCell
              colSpan={collection.columns.length + (hasActions ? 1 : 0)}
              className="text-center text-xs text-muted-foreground"
            >
              no rows
            </TableCell>
          </TableRow>
        )}
        {state.rows.map((row, i) => (
          <TableRow key={rowKey(collection, row, i)}>
            {collection.columns.map((c) => (
              <TableCell key={c.name} className="font-mono text-xs">
                {row[c.name] === null ? (
                  <span className="italic text-muted-foreground">null</span>
                ) : row[c.name] === "" ? (
                  <span className="italic text-muted-foreground">empty</span>
                ) : (
                  toText(row[c.name])
                )}
              </TableCell>
            ))}
            {hasActions && (
              <TableCell className="space-x-1 text-right">
                {onEdit && (
                  <Button
                    variant="ghost"
                    size="sm"
                    className="h-5 px-1.5 text-[11px]"
                    onClick={() => onEdit(row)}
                  >
                    Edit
                  </Button>
                )}
                {onDelete && (
                  <Button
                    variant="ghost"
                    size="sm"
                    className="h-5 px-1.5 text-[11px] text-destructive hover:text-destructive"
                    onClick={() => onDelete(row)}
                  >
                    Delete
                  </Button>
                )}
              </TableCell>
            )}
          </TableRow>
        ))}
      </TableBody>
    </Table>
  )
}
