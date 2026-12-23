import assert from "node:assert/strict"
import test from "node:test"
import { activationBody, grantOf, otherSettings, parseRule, rightsOf, withGrant, withTable, type Grant } from "../src/features/permissions/policy.ts"

const grant: Grant = { collection: "note", columns: ["id"], predicate: {}, insert_columns: ["id"], owner: { column: "owner", claim: "x-hasura-user-id" } }
const metadata = JSON.stringify({ version: 1, tables: ["note"], roles: [{ name: "user", select: [grant] }] })
const read = (text: string, role: string) => grantOf(JSON.parse(text), role, "note")

test("a grant is replaced whole, and only that one", () => {
  const next = withGrant(metadata, "user", { ...grant, columns: ["id", "body"] })
  assert.deepEqual(read(next, "user"), { ...grant, columns: ["id", "body"] })
  assert.deepEqual(otherSettings(grant), ["owner"], "what the form does not show is named")
})

test("a new role is added, and one that may do nothing is removed", () => {
  const added = withGrant(metadata, "auditor", { collection: "note", columns: ["id"] })
  assert.deepEqual(read(added, "auditor")?.columns, ["id"])
  const removed = withGrant(added, "auditor", { collection: "note", columns: [] })
  assert.equal(JSON.parse(removed).roles.length, 1)
  // It still writes.
  assert.ok(read(withGrant(metadata, "user", { ...grant, columns: [] }), "user"))
})

test("a role that calls functions stays without a grant", () => {
  const text = JSON.stringify({ roles: [{ name: "user", select: [grant], functions: ["f"] }] })
  assert.deepEqual(JSON.parse(withGrant(text, "user", { collection: "note", columns: [] })).roles, [{ name: "user", select: [], functions: ["f"] }])
})

test("rights say where a grant is open to every row", () => {
  assert.deepEqual(rightsOf(undefined), { read: null, insert: null, update: null, delete: null })
  assert.deepEqual(rightsOf({ collection: "note", columns: ["a", "b"], predicate: {}, update_columns: ["a"], allow_delete: true }), {
    read: "2 columns, all rows",
    insert: null,
    update: "1 column, all rows",
    delete: "all rows",
  })
  const held = rightsOf({ collection: "note", columns: ["a"], predicate: { a: { _eq: 1 } }, insert_columns: ["a"], allow_delete: true })
  // A write reaches the rows that are read, unless it says otherwise.
  assert.deepEqual(held, { read: "1 column, some rows", insert: "1 column, checked", update: null, delete: "some rows" })
})

test("rules are objects, and an empty one is none", () => {
  assert.equal(parseRule("It", "  "), undefined)
  assert.equal(parseRule("It", "{}"), undefined)
  assert.deepEqual(parseRule("It", '{"a":{"_eq":1}}'), { a: { _eq: 1 } })
  for (const text of ["[]", "1", "null", "{"]) assert.throws(() => parseRule("It", text), /It/)
})

test("a table is served once", () => {
  assert.deepEqual(JSON.parse(withTable(withTable(metadata, "tag"), "tag")).tables, ["note", "tag"])
})

test("numbers the browser would round are never rewritten", () => {
  assert.throws(() => parseRule("It", '{"id":{"_eq":9223372036854775807}}'), /too large/)
  const big = metadata.replace('"predicate":{}', '"predicate":{"id":{"_eq":9223372036854775807}}')
  assert.throws(() => withGrant(big, "user", grant), /too large/)
  // The text itself is sent as written.
  assert.ok(activationBody("abc", big).includes("9223372036854775807"))
  assert.throws(() => activationBody("abc", "{"), /JSON/)
  assert.throws(() => activationBody("abc", '{}, "expected": "other"'), /JSON/)
})
