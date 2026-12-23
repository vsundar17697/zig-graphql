import assert from "node:assert/strict"
import test from "node:test"
import { digest, operationsOf, routeBody } from "../src/features/routes/routes.ts"
import { consequence, refusal } from "../src/lib/management.ts"

test("a route is sent alone, against the revision it was read from", () => {
  assert.deepEqual(JSON.parse(routeBody("abc", { name: "a", path: "/api/v1/a", query: "{ a }" })), {
    expected: "abc",
    changes: [{ set: ["endpoints", "a"], value: { method: "GET", name: "a", path: "/api/v1/a", query: "{ a }" } }],
  })
})

test("a check says what an activation would do", () => {
  const answer = (over: object) => consequence(JSON.stringify({ revision: "b", previous: "a", roles: [], breaking: [], ...over }))
  assert.match(answer({ revision: "a" }), /changes nothing/)
  assert.match(answer({}), /No role's/)
  assert.match(answer({ roles: [{ path: "user", change: "changed" }, { path: "auditor", change: "added" }] }), /user \(changed\), auditor \(added\)\.$/)
  assert.match(answer({ breaking: ["GET /api/v1/a"] }), /breaks GET \/api\/v1\/a, so it will be refused/)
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
