import assert from "node:assert/strict"
import test from "node:test"
import { defaultAddresses, problemWith } from "../src/features/connection/addresses.ts"
import { problemsOf } from "../src/features/overview/problems.ts"
import { href, parseRoute } from "../src/lib/route.ts"

test("a page's address comes back to it", () => {
  assert.deepEqual(parseRoute(href("permissions", "user/a b")), { page: "permissions", detail: "user/a b" })
  assert.deepEqual(parseRoute(""), { page: "", detail: "" })
  assert.deepEqual(parseRoute("#/data/%"), { page: "data", detail: "" })
})

test("addresses begin beside the page and are checked", () => {
  assert.deepEqual(defaultAddresses({ protocol: "https:", hostname: "api.test" }), {
    endpoint: "https://api.test:8080/v1/graphql",
    management: "https://api.test:9000",
  })
  assert.equal(defaultAddresses({ protocol: "http:", hostname: "localhost", origin: "http://localhost:9100", pathname: "/console/" }).management, "http://localhost:9100")
  assert.equal(problemWith({ endpoint: "http://a/", management: "http://b" }), null)
  assert.match(problemWith({ endpoint: "a", management: "http://b" })!, /GraphQL URL/)
  assert.match(problemWith({ endpoint: "http://a", management: "javascript:x" })!, /Management URL/)
})

test("an overview names what is wrong and where it is put right", () => {
  const well = { draining: false, drift: "none" }
  const fits = '{"consistent":true,"error":null,"missing":[]}'
  assert.deepEqual(problemsOf(well, fits, '{"counts":[{"trigger_name":"a","status":"delivered","events":3}],"events":[]}'), [])
  const failed = problemsOf(well, fits, '{"counts":[{"trigger_name":"mail","status":"error","events":1}],"events":[]}')
  assert.deepEqual(failed, [{ text: "1 event of mail could not be delivered.", fix: "events" }])
  const [unfit] = problemsOf(well, '{"error":"InvalidGrant","message":"no b","path":"$.roles.u","missing":[]}', '{"counts":[]}')
  assert.match(unfit.text, /as it is now: InvalidGrant: no b at \$\.roles\.u\.$/)
  const [lost] = problemsOf({ ...well, drift: "breaking" }, '{"error":null,"missing":[{"type":"column","name":"public.a.b"}]}', '{"counts":[]}')
  assert.match(lost.text, /column public\.a\.b/)
  assert.equal(problemsOf({ ...well, drift: "additive" }, fits, '{"counts":[]}')[0].fix, "reload")
})
