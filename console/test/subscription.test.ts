import assert from "node:assert/strict"
import test from "node:test"
import { isSubscription, socketUrl } from "../src/lib/graphql/subscription.ts"

test("only a document that subscribes is followed", () => {
  for (const document of ["subscription { a }", "# note\nsubscription Live($n: Int) { a(n: $n) }", "fragment F on a { id } subscription { a { ...F } }", "subscription{a}"])
    assert.ok(isSubscription(document), document)
  for (const document of ["{ subscription }", "query subscriptions { a }", '# subscription\n{ a(b: "} subscription {") }', '{ a(b: """} subscription { a }""") }', "mutation { a }"])
    assert.ok(!isSubscription(document), document)
})

test("the socket is where the endpoint is", () => {
  assert.equal(socketUrl("https://api.test/v1/graphql"), "wss://api.test/v1/graphql")
  assert.equal(socketUrl("http://127.0.0.1:8080/v1/graphql"), "ws://127.0.0.1:8080/v1/graphql")
})
