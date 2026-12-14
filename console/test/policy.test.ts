import assert from "node:assert/strict"
import test from "node:test"
import { activationBody, grantOf, withGrant } from "../src/features/access/policy.ts"

const metadata = JSON.stringify({
  version: 1,
  tables: ["note"],
  roles: [{ name: "user", select: [{ collection: "note", columns: ["id"], predicate: {}, insert_columns: ["id"] }] }],
})

test("editing a grant keeps what the form does not show", () => {
  const next = withGrant(metadata, "user", "note", ["id", "body"], '{"id":{"_gt":1}}')
  assert.deepEqual(grantOf(next, "user", "note"), {
    collection: "note",
    columns: ["id", "body"],
    predicate: { id: { _gt: 1 } },
    insert_columns: ["id"],
  })
})

test("a new role is added, and a grant with no columns is removed", () => {
  const added = withGrant(metadata, "auditor", "note", ["id"], "{}")
  assert.deepEqual(grantOf(added, "auditor", "note")?.columns, ["id"])
  const removed = withGrant(added, "auditor", "note", [], "{}")
  assert.equal(grantOf(removed, "auditor", "note"), undefined)
  assert.equal(JSON.parse(removed).roles.length, 1, "a role left with nothing goes")
})

test("numbers the browser would round are never rewritten", () => {
  assert.throws(() => withGrant(metadata, "user", "note", ["id"], '{"id":{"_eq":9223372036854775807}}'), /too large/)
  const big = metadata.replace('"predicate":{}', '"predicate":{"id":{"_eq":9223372036854775807}}')
  assert.throws(() => withGrant(big, "user", "note", ["id"], "{}"), /too large/)
  // The text itself is sent as written.
  assert.ok(activationBody("abc", big).includes("9223372036854775807"))
  assert.throws(() => activationBody("abc", "{"), /JSON/)
  assert.throws(() => activationBody("abc", '{}, "expected": "other"'), /JSON/)
})
