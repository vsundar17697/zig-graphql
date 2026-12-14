import assert from "node:assert/strict"
import test from "node:test"
import { digest, operationsOf, withRoute } from "../src/features/routes/routes.ts"
import { refusal } from "../src/lib/management.ts"

test("a route is added, or replaces the one of the same name", () => {
  const metadata = JSON.stringify({ version: 1, endpoints: [{ name: "a", method: "GET", path: "/api/rest/a", query: "{ a }" }] })
  const added = withRoute(metadata, { name: "b", path: "/api/v1/b", query: "{ b }" })
  assert.deepEqual(JSON.parse(added).endpoints.map((e: { name: string }) => e.name), ["a", "b"])
  const replaced = withRoute(added, { name: "a", path: "/api/v1/a", query: "{ a }" })
  assert.deepEqual(JSON.parse(replaced).endpoints.at(-1), { method: "GET", name: "a", path: "/api/v1/a", query: "{ a }" })
  assert.throws(() => withRoute('{"limit": 9223372036854775807}', { name: "a", path: "/api/v1/a", query: "{ a }" }))
})

test("the document lists its operations and has one digest", async () => {
  const document = '{"paths":{"/api/v1/a":{"get":{"operationId":"a","x-sunset":"2027-01-01"}}}}'
  assert.deepEqual(operationsOf(document), [{ id: "a", method: "GET", path: "/api/v1/a", sunset: "2027-01-01" }])
  assert.equal(await digest(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
})

test("a refusal names what would break", () => {
  assert.equal(refusal('{"error":"BreakingChange","breaking":["GET /api/v1/a"]}'), "BreakingChange: GET /api/v1/a")
  assert.equal(refusal("not json"), "not json")
})
