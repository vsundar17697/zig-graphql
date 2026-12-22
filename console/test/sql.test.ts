import assert from "node:assert/strict"
import test from "node:test"
import { applied, runner } from "../src/features/sql/runner.ts"

const answering = (status: number, body: unknown, seen: RequestInit[] = []) =>
  (async (_: unknown, init: RequestInit) => {
    seen.push(init)
    return new Response(JSON.stringify(body), { status })
  }) as typeof fetch

test("a refused script is shown with what PostgreSQL said", async () => {
  const refused = { name: "0002_x.sql", error: "ServerError", message: "syntax error", kept: false }
  const result = await runner("http://127.0.0.1:9001/", "t", answering(422, refused)).apply({ name: "x", sql: "x", down: " " })
  assert.deepEqual(applied(result), { failed: true, text: "syntax error\nNothing changed and no file was kept." })
})

test("only the runner's own token goes with a call, and no blank undo", async () => {
  const seen: RequestInit[] = []
  await runner("http://127.0.0.1:9001", "t", answering(200, { error: null }, seen)).apply({ name: "x", sql: "s", down: "" })
  assert.deepEqual(seen[0].headers, { authorization: "Bearer t", "content-type": "application/json" })
  assert.equal(seen[0].body, JSON.stringify({ name: "x", sql: "s" }))
  await assert.rejects(runner("http://x", "t", answering(401, { error: "unauthorized" })).migrations(), /401: unauthorized/)
})
