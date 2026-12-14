import { hasInexactNumber } from "../../lib/graphql/json.ts"

export interface Grant {
  collection: string
  columns: string[]
  predicate: unknown
  [other: string]: unknown
}

export interface Metadata {
  tables?: string[]
  roles?: { name: string; select: Grant[]; [other: string]: unknown }[]
  [other: string]: unknown
}

export function grantOf(text: string, role: string, collection: string): Grant | undefined {
  const metadata = JSON.parse(text) as Metadata
  return metadata.roles?.find((r) => r.name === role)?.select.find((g) => g.collection === collection)
}

/**
 * The metadata with one role's read grant on one table set. No columns removes
 * it. Other settings of the grant are kept.
 */
export function withGrant(
  text: string,
  role: string,
  collection: string,
  columns: string[],
  predicate: string,
): string {
  if (hasInexactNumber(text) || hasInexactNumber(predicate))
    throw new Error("a number here is too large to edit in the form; edit the text instead")
  const metadata = JSON.parse(text) as Metadata
  const roles = (metadata.roles ??= [])
  let found = roles.find((r) => r.name === role)
  if (!found) roles.push((found = { name: role, select: [] }))
  const index = found.select.findIndex((g) => g.collection === collection)
  if (columns.length === 0) {
    if (index !== -1) found.select.splice(index, 1)
    if (found.select.length === 0) metadata.roles = roles.filter((r) => r !== found)
  } else {
    const grant: Grant = { ...found.select[index], collection, columns, predicate: JSON.parse(predicate) }
    if (index === -1) found.select.push(grant)
    else found.select[index] = grant
  }
  return JSON.stringify(metadata, null, 1)
}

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
