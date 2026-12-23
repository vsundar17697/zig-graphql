import { useMemo, useState } from "react"
import { ArrowDownIcon, ArrowUpIcon, ChevronLeftIcon, ChevronRightIcon, FilterIcon, PencilIcon, PlusIcon, RefreshCwIcon, Trash2Icon, XIcon } from "lucide-react"
import { toast } from "sonner"
import { Empty, ErrorNote, PageHeader, Select } from "@/components/page"
import { Button } from "@/components/ui/button"
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from "@/components/ui/dialog"
import { Input } from "@/components/ui/input"
import { Skeleton } from "@/components/ui/skeleton"
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from "@/components/ui/table"
import { useConnection } from "@/features/connection/connection-context"
import { go, href, useRoute } from "@/lib/route"
import { cn, messageOf } from "@/lib/utils"
import { deriveCollections, type CollectionModel } from "./collection-model"
import { RowFormDialog } from "./RowFormDialog"
import { useCollectionRows, type Row } from "./use-collection-rows"
import { operators, operatorsOf, toText, whereOf, type Filter, type Operator, type Order } from "./values"

const PAGE_SIZE = 50

/** The rows of every table the caller can read, and what it may do with them. */
export function DataBrowserPage() {
  const { schema } = useConnection()
  const { detail } = useRoute()
  const [search, setSearch] = useState("")
  const collections = useMemo(() => deriveCollections(schema), [schema])
  const selected = collections.find((c) => c.name === detail) ?? collections[0]

  if (!selected)
    return (
      <>
        <PageHeader title="Data" />
        <Empty title="No tables to show">This caller can read none. Serve a table, or allow a role to read one, under Permissions.</Empty>
      </>
    )

  return (
    <div className="flex h-full min-h-0 flex-col md:flex-row">
      <aside aria-label="Tables" className="flex shrink-0 flex-col border-b md:w-52 md:border-r md:border-b-0">
        <div className="hidden p-2 md:block">
          <Input type="search" aria-label="Find a table" placeholder="Find a table" value={search} onChange={(event) => setSearch(event.target.value)} />
        </div>
        <Select aria-label="Table" value={selected.name} onChange={(event) => go("data", event.target.value)} className="m-2 md:hidden">
          {collections.map(({ name }) => (
            <option key={name}>{name}</option>
          ))}
        </Select>
        <ul className="hidden min-h-0 flex-1 overflow-y-auto px-2 pb-2 md:block">
          {collections
            .filter(({ name }) => name.includes(search.trim().toLowerCase()))
            .map(({ name }) => (
              <li key={name}>
                <a
                  href={href("data", name)}
                  aria-current={selected.name === name ? "true" : undefined}
                  className={cn(
                    "block truncate rounded-md px-2 py-1.5 font-mono text-[13px] text-muted-foreground outline-none hover:bg-accent/60 hover:text-foreground focus-visible:ring-3 focus-visible:ring-ring/50",
                    selected.name === name && "bg-accent text-foreground",
                  )}
                >
                  {name}
                </a>
              </li>
            ))}
        </ul>
      </aside>
      <CollectionGrid key={selected.name} collection={selected} />
    </div>
  )
}

function CollectionGrid({ collection }: { collection: CollectionModel }) {
  const { client } = useConnection()
  const [page, setPage] = useState(0)
  const [order, setOrder] = useState<Order | null>(null)
  const [filtering, setFiltering] = useState(false)
  const [where, setWhere] = useState<Record<string, unknown> | null>(null)
  const { state, refresh } = useCollectionRows(collection, page, PAGE_SIZE, order, where)
  const [insertOpen, setInsertOpen] = useState(false)
  const [editingRow, setEditingRow] = useState<Row | null>(null)
  const [deletingRow, setDeletingRow] = useState<Row | null>(null)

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
    return runMutation(`Inserted into ${collection.name}`, document, { objects: [values] })
  }

  const updateRow = (row: Row, values: Record<string, unknown>) =>
    runMutation(
      `Updated ${collection.name}`,
      `mutation Update($pk: ${collection.typeName}_pk_columns_input!, $set: ${collection.typeName}_set_input!) {
  ${collection.update!.mutation}(pk_columns: $pk, _set: $set) { ${returning} }
}`,
      { pk: pkArgs(row), set: values },
    )

  const describe = (row: Row) =>
    Object.entries(pkArgs(row))
      .map(([name, value]) => `${name} = ${toText(value)}`)
      .join(", ")

  const deleteRow = async (row: Row) => {
    const pk = pkArgs(row)
    const failure = await runMutation(
      `Deleted from ${collection.name}`,
      `mutation Delete(${collection.delete!.args.map((arg) => `$${arg}`).join(", ")}) {
  ${collection.delete!.mutation}(${Object.keys(pk).map((name) => `${name}: $${name}`).join(", ")}) { ${returning} }
}`,
      pk,
    )
    if (failure) toast.error(failure)
    setDeletingRow(null)
  }

  const sortBy = (column: string) => {
    setPage(0)
    setOrder(order?.column !== column ? { column, down: false } : order.down ? null : { column, down: true })
  }

  const total = state.status === "ready" ? state.total : null
  const first = page * PAGE_SIZE + 1
  const shown = state.status === "ready" ? state.rows.length : 0

  return (
    <section aria-label={collection.name} className="flex min-h-0 min-w-0 flex-1 flex-col">
      <PageHeader title={collection.name} note={total !== null && `${total.toLocaleString()} ${total === 1 ? "row" : "rows"}${where ? " match" : ""}`}>
        <Button variant={where ? "secondary" : "outline"} aria-expanded={filtering} onClick={() => setFiltering(!filtering)}>
          <FilterIcon /> Filter
        </Button>
        <Button variant="outline" size="icon" aria-label="Refresh" title="Refresh" onClick={refresh}>
          <RefreshCwIcon />
        </Button>
        {collection.insert && (
          <Button onClick={() => setInsertOpen(true)}>
            <PlusIcon /> Insert row
          </Button>
        )}
      </PageHeader>
      {filtering && (
        <Filters
          collection={collection}
          onApply={(next) => {
            setPage(0)
            setWhere(next)
          }}
        />
      )}

      <div className="min-h-0 flex-1 overflow-auto" tabIndex={0} role="region" aria-label="Rows">
        <GridBody
          collection={collection}
          state={state}
          order={order}
          onSort={sortBy}
          onEdit={collection.update ? setEditingRow : undefined}
          onDelete={collection.delete ? setDeletingRow : undefined}
        />
      </div>

      <footer className="flex shrink-0 items-center justify-end gap-2 border-t px-4 py-2 text-xs text-muted-foreground">
        <span role="status">{shown > 0 && `${first.toLocaleString()} to ${(first + shown - 1).toLocaleString()}${total !== null ? ` of ${total.toLocaleString()}` : ""}`}</span>
        <Button variant="outline" size="icon-sm" aria-label="Previous page" disabled={page === 0} onClick={() => setPage(page - 1)}>
          <ChevronLeftIcon />
        </Button>
        <Button
          variant="outline"
          size="icon-sm"
          aria-label="Next page"
          disabled={state.status !== "ready" || (total !== null ? first + shown > total : shown < PAGE_SIZE)}
          onClick={() => setPage(page + 1)}
        >
          <ChevronRightIcon />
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
          description={editingRow ? describe(editingRow) : undefined}
          fields={collection.update.setFields}
          initialValues={editingRow ?? undefined}
          submitLabel="Save changes"
          nullable={nullable}
          onSubmit={({ values }) => updateRow(editingRow!, values)}
        />
      )}
      <Dialog open={deletingRow !== null} onOpenChange={(open) => !open && setDeletingRow(null)}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Delete this row?</DialogTitle>
            <DialogDescription>
              {collection.name}, {deletingRow && describe(deletingRow)}. This cannot be undone.
            </DialogDescription>
          </DialogHeader>
          <DialogFooter>
            <Button variant="outline" onClick={() => setDeletingRow(null)}>
              Cancel
            </Button>
            <Button variant="destructive" onClick={() => void deleteRow(deletingRow!)}>
              Delete
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </section>
  )
}

function Filters({ collection, onApply }: { collection: CollectionModel; onApply: (where: Record<string, unknown> | null) => void }) {
  const start = (): Filter => ({ column: collection.columns[0].name, operator: operatorsOf(collection.columns[0].scalarType)[0], text: "" })
  const [filters, setFilters] = useState<Filter[]>(() => [start()])
  const [error, setError] = useState<string | null>(null)
  const set = (index: number, filter: Filter) => setFilters(filters.map((each, at) => (at === index ? filter : each)))
  const typeOf = (name: string) => collection.columns.find((column) => column.name === name)!.scalarType

  return (
    <form
      aria-label="Filter"
      className="flex flex-col gap-2 border-b bg-muted/40 px-4 py-3"
      onSubmit={(event) => {
        event.preventDefault()
        try {
          onApply(filters.length ? whereOf(filters, collection.columns) : null)
          setError(null)
        } catch (err) {
          setError(messageOf(err))
        }
      }}
    >
      {filters.map((filter, index) => {
        const choices = operatorsOf(typeOf(filter.column))
        return (
          <div key={index} className="flex flex-wrap items-center gap-2">
            <Select
              aria-label="Column"
              value={filter.column}
              onChange={(event) => {
                const column = event.target.value
                const allowed = operatorsOf(typeOf(column))
                set(index, { ...filter, column, operator: allowed.includes(filter.operator) ? filter.operator : allowed[0] })
              }}
            >
              {collection.columns.map(({ name }) => (
                <option key={name}>{name}</option>
              ))}
            </Select>
            <Select aria-label="Condition" value={filter.operator} onChange={(event) => set(index, { ...filter, operator: event.target.value as Operator })}>
              {choices.map((operator) => (
                <option key={operator} value={operator}>
                  {operators[operator]}
                </option>
              ))}
            </Select>
            {filter.operator !== "null" && filter.operator !== "set" && (
              <Input aria-label="Value" value={filter.text} onChange={(event) => set(index, { ...filter, text: event.target.value })} className="w-56 bg-background" />
            )}
            <Button type="button" variant="ghost" size="icon-sm" aria-label="Remove condition" onClick={() => setFilters(filters.filter((_, at) => at !== index))}>
              <XIcon />
            </Button>
          </div>
        )
      })}
      {error && <ErrorNote title="Not applied">{error}</ErrorNote>}
      <div className="flex gap-2">
        <Button type="submit" size="sm">
          Apply
        </Button>
        <Button type="button" size="sm" variant="ghost" onClick={() => setFilters([...filters, start()])}>
          <PlusIcon /> Condition
        </Button>
        <Button
          type="button"
          size="sm"
          variant="ghost"
          onClick={() => {
            setFilters([])
            setError(null)
            onApply(null)
          }}
        >
          Clear
        </Button>
      </div>
    </form>
  )
}

const rowKey = (collection: CollectionModel, row: Row, index: number) =>
  collection.pkColumns.length ? JSON.stringify(collection.pkColumns.map((pk) => row[pk.name])) : index

function GridBody({
  collection,
  state,
  order,
  onSort,
  onEdit,
  onDelete,
}: {
  collection: CollectionModel
  state: ReturnType<typeof useCollectionRows>["state"]
  order: Order | null
  onSort: (column: string) => void
  onEdit?: (row: Row) => void
  onDelete?: (row: Row) => void
}) {
  if (state.status === "error")
    return (
      <ErrorNote title="The rows could not be read" className="m-4">
        {state.message}
      </ErrorNote>
    )
  const hasActions = onEdit !== undefined || onDelete !== undefined

  return (
    <Table container="min-w-fit">
      <TableHeader className="sticky top-0 z-10 [&_th]:bg-background [&_th]:shadow-[inset_0_-1px_0_var(--border)]">
        <TableRow className="border-0 hover:bg-transparent">
          {collection.columns.map((c, index) => (
            <TableHead
              key={c.name}
              className={index === 0 ? "pl-4" : ""}
              aria-sort={order?.column !== c.name ? undefined : order.down ? "descending" : "ascending"}
            >
              <button
                type="button"
                disabled={c.scalarType === "json"}
                title={c.displayType}
                onClick={() => onSort(c.name)}
                className="inline-flex items-center gap-1 rounded font-mono text-xs font-medium outline-none hover:underline focus-visible:ring-3 focus-visible:ring-ring/50"
              >
                {c.name}
                {order?.column === c.name && (order.down ? <ArrowDownIcon className="size-3" /> : <ArrowUpIcon className="size-3" />)}
              </button>
            </TableHead>
          ))}
          {hasActions && (
            <TableHead className="sticky right-0 w-20 bg-background">
              <span className="sr-only">Actions</span>
            </TableHead>
          )}
        </TableRow>
      </TableHeader>
      <TableBody>
        {state.status === "loading" &&
          Array.from({ length: 6 }, (_, i) => (
            <TableRow key={i}>
              <TableCell colSpan={collection.columns.length + (hasActions ? 1 : 0)} className="px-4">
                <Skeleton className="h-4 w-full" />
              </TableCell>
            </TableRow>
          ))}
        {state.status === "ready" && state.rows.length === 0 && (
          <TableRow className="hover:bg-transparent">
            <TableCell colSpan={collection.columns.length + (hasActions ? 1 : 0)} className="py-12 text-center text-muted-foreground">
              No rows
            </TableCell>
          </TableRow>
        )}
        {state.status === "ready" &&
          state.rows.map((row, i) => (
            <TableRow key={rowKey(collection, row, i)} className="group">
              {collection.columns.map((c, index) => {
                const text = toText(row[c.name])
                return (
                  <TableCell key={c.name} className={cn("max-w-80 truncate font-mono text-[13px]", index === 0 && "pl-4")} title={text.length > 40 ? text.slice(0, 1000) : undefined}>
                    {row[c.name] === null || text === "" ? <span className="text-muted-foreground italic">{row[c.name] === null ? "null" : "empty"}</span> : text.slice(0, 200)}
                  </TableCell>
                )
              })}
              {hasActions && (
                <TableCell className="sticky right-0 bg-background py-1 text-right group-hover:bg-muted">
                  {onEdit && (
                    <Button variant="ghost" size="icon-sm" aria-label="Edit row" title="Edit" onClick={() => onEdit(row)}>
                      <PencilIcon />
                    </Button>
                  )}
                  {onDelete && (
                    <Button variant="ghost" size="icon-sm" aria-label="Delete row" title="Delete" onClick={() => onDelete(row)}>
                      <Trash2Icon />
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
