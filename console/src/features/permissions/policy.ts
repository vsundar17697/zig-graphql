import { hasInexactNumber } from "../../lib/graphql/json.ts"

/** What one role may do with one table. Settings this console has no control for are kept. */
export interface Grant {
  collection: string
  columns: string[]
  relationships?: string[]
  allow_aggregates?: boolean
  limit?: number | null
  predicate?: unknown
  insert_columns?: string[] | null
  insert_predicate?: unknown
  update_columns?: string[] | null
  update_filter?: unknown
  update_predicate?: unknown
  allow_delete?: boolean
  delete_filter?: unknown
  [other: string]: unknown
}

export interface Role {
  name: string
  select: Grant[]
  [other: string]: unknown
}

export interface Metadata {
  tables?: unknown[]
  roles?: Role[]
  inherited_roles?: { name: string; roles: string[] }[]
  event_triggers?: { name: string; manual?: boolean }[]
  [other: string]: unknown
}

export const tablesOf = (metadata: Metadata) => (metadata.tables ?? []).filter((table): table is string => typeof table === "string")

export const grantOf = (metadata: Metadata, role: string, collection: string): Grant | undefined =>
  metadata.roles?.find((found) => found.name === role)?.select.find((grant) => grant.collection === collection)

const isSet = (rule: unknown) => rule !== undefined && rule !== null && Object.keys(rule as object).length > 0
const columns = (count: number) => `${count} ${count === 1 ? "column" : "columns"}`

export interface Rights {
  read: string | null
  insert: string | null
  update: string | null
  delete: string | null
}

/** A grant in a few words for each thing it allows; null where it does not. */
export function rightsOf(grant: Grant | undefined): Rights {
  if (!grant) return { read: null, insert: null, update: null, delete: null }
  const filtered = isSet(grant.predicate) || isSet(grant.row_filter)
  const owned = grant.owner !== undefined && grant.owner !== null
  const some = (rule: boolean) => (rule ? ", some rows" : ", all rows")
  const own = filtered || isSet(grant.insert_check) || isSet(grant.insert_predicate) || isSet(grant.insert_scope) || owned
  return {
    read: grant.columns.length ? columns(grant.columns.length) + some(filtered || owned) : null,
    insert: grant.insert_columns ? columns(grant.insert_columns.length) + (own ? ", checked" : ", any values") : null,
    update: grant.update_columns ? columns(grant.update_columns.length) + some(isSet(grant.update_filter) || filtered || owned) : null,
    delete: grant.allow_delete ? (isSet(grant.delete_filter) || filtered || owned ? "some rows" : "all rows") : null,
  }
}

const shown = new Set([
  "collection",
  "columns",
  "relationships",
  "allow_aggregates",
  "limit",
  "predicate",
  "insert_columns",
  "insert_predicate",
  "update_columns",
  "update_filter",
  "update_predicate",
  "allow_delete",
  "delete_filter",
])

/** Settings of a grant that the form does not show, by name. */
export const otherSettings = (grant: Grant): string[] =>
  Object.entries(grant)
    .filter(([name, value]) => !shown.has(name) && value !== null && value !== false && (typeof value !== "object" || Object.keys(value).length > 0))
    .map(([name]) => name)

function edited(text: string, edit: (metadata: Metadata) => void): string {
  if (hasInexactNumber(text)) throw new Error("The metadata holds a number too large to edit in a form. Edit it as JSON instead.")
  const metadata = JSON.parse(text) as Metadata
  edit(metadata)
  return JSON.stringify(metadata, null, 1)
}

const allows = (grant: Grant) => grant.columns.length > 0 || Boolean(grant.insert_columns || grant.update_columns || grant.allow_delete)

/** The metadata with one role's grant on one table set. One that allows nothing is removed. */
export const withGrant = (text: string, role: string, grant: Grant): string =>
  edited(text, (metadata) => {
    const roles = (metadata.roles ??= [])
    let found = roles.find((each) => each.name === role)
    if (!found) roles.push((found = { name: role, select: [] }))
    const index = found.select.findIndex((each) => each.collection === grant.collection)
    if (!allows(grant)) {
      if (index !== -1) found.select.splice(index, 1)
    } else if (index === -1) found.select.push(grant)
    else found.select[index] = grant
    // A role that may do nothing at all is none.
    const { name: _, select, ...rest } = found
    if (select.length === 0 && !Object.values(rest).some((value) => Array.isArray(value) && value.length > 0))
      metadata.roles = roles.filter((each) => each !== found)
  })

export const withTable = (text: string, table: string): string =>
  edited(text, (metadata) => {
    const tables = (metadata.tables ??= [])
    if (!tables.includes(table)) tables.push(table)
  })

/** A rule as typed: nothing is no rule. */
export function parseRule(name: string, text: string): unknown {
  if (!text.trim()) return undefined
  if (hasInexactNumber(text)) throw new Error(`${name} holds a number too large to edit in a form`)
  let rule: unknown
  try {
    rule = JSON.parse(text)
  } catch {
    throw new Error(`${name} is not JSON`)
  }
  if (typeof rule !== "object" || rule === null || Array.isArray(rule)) throw new Error(`${name} must be an object, such as {"id": {"_eq": 1}}`)
  return Object.keys(rule).length ? rule : undefined
}

export const ruleText = (rule: unknown) => (isSet(rule) ? JSON.stringify(rule, null, 2) : "")

/** The activation request, carrying the metadata text exactly as written. */
export function activationBody(expected: string, metadata: string): string {
  // Parsed alone first, so that the text cannot add members to the request.
  try {
    JSON.parse(metadata)
  } catch (err) {
    throw new Error(`metadata is not JSON: ${err instanceof Error ? err.message : String(err)}`)
  }
  return `{"expected":${JSON.stringify(expected)},"metadata":${metadata}}`
}
