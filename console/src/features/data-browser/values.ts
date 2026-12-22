import { hasInexactNumber } from "../../lib/graphql/json.ts"
import type { InputFieldModel } from "./collection-model"

/** What a form field sends: its text, SQL null, or nothing at all. */
export interface Entry {
  mode: "value" | "null" | "default"
  text: string
}

export const toText = (value: unknown): string =>
  value === null || value === undefined
    ? ""
    : typeof value === "object"
      ? JSON.stringify(value)
      : String(value)

/** The form's starting state for one column of a row being edited, or of a new row. */
export function entryOf(value: unknown, editing: boolean): Entry {
  if (!editing) return { mode: "default", text: "" }
  return { mode: value === null ? "null" : "value", text: toText(value) }
}

/** The variable one field contributes. Throws with a message naming the field. */
export function fieldValue(
  field: InputFieldModel,
  entry: Entry,
): { send: false } | { send: true; value: unknown } {
  if (entry.mode === "default") return { send: false }
  if (entry.mode === "null") return { send: true, value: null }
  return { send: true, value: parse(field, entry.text) }
}

function parse(field: InputFieldModel, text: string): unknown {
  // Only text can be blank. Everything else needs a value or null.
  if (field.scalarType === "String") return text
  const trimmed = text.trim()
  if (trimmed.length === 0) throw new Error(`${field.name} needs a value, or null`)
  switch (field.scalarType) {
    case "Int": {
      const n = Number(trimmed)
      if (!Number.isSafeInteger(n)) throw new Error(`${field.name} must be an integer`)
      return n
    }
    case "Boolean": {
      if (trimmed === "true") return true
      if (trimmed === "false") return false
      throw new Error(`${field.name} must be true or false`)
    }
    case "json":
    case "jsonb": {
      // Variables travel through a double: refuse rather than round.
      if (hasInexactNumber(trimmed)) throw new Error(`${field.name} holds a number too large to send from here`)
      try {
        return JSON.parse(trimmed) as unknown
      } catch {
        throw new Error(`${field.name} must be JSON`)
      }
    }
    default:
      // bigint, numeric and the rest are sent as written; the server parses them.
      return text
  }
}

/**
 * One page, ordered by every primary key column so that rows neither repeat nor
 * vanish between pages. Without a key, by every column that can be ordered.
 */
export function rowsQuery(collection: {
  name: string
  columns: { name: string; scalarType?: string }[]
  pkColumns: { name: string }[]
  aggregateField: string | null
}): string {
  const order = collection.pkColumns.length
    ? collection.pkColumns
    : collection.columns.filter((column) => column.scalarType !== "json")
  const orderArg = order.length
    ? `, order_by: [${order.map((column) => `{ ${column.name}: asc }`).join(", ")}]`
    : ""
  const columns = collection.columns.map((column) => column.name).join("\n      ")
  const total = collection.aggregateField
    ? `\n  total: ${collection.aggregateField} { aggregate { count } }`
    : ""
  return `query BrowseRows($limit: Int, $offset: Int) {
  rows: ${collection.name}(limit: $limit, offset: $offset${orderArg}) {
      ${columns}
  }${total}
}`
}
