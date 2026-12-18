import assert from "node:assert/strict"
import test from "node:test"
import { parseJsonExact } from "../src/lib/graphql/json.ts"
import { entryOf, fieldValue, rowsQuery, type Entry } from "../src/features/data-browser/values.ts"

test("numbers a double cannot hold arrive as their own digits", () => {
  const parsed = parseJsonExact('{"big":9223372036854775807,"money":1.50,"small":-42,"half":0.5,"text":"9223372036854775807 \\" 1e9"}')
  assert.deepEqual(parsed, {
    big: "9223372036854775807",
    money: "1.50",
    small: -42,
    half: 0.5,
    text: '9223372036854775807 " 1e9',
  })
})

const field = (scalarType: string) => ({ name: "f", scalarType, required: false })
const value = (text: string): Entry => ({ mode: "value", text })

test("null, blank and default are three different things", () => {
  assert.deepEqual(fieldValue(field("String"), value("")), { send: true, value: "" })
  assert.deepEqual(fieldValue(field("String"), { mode: "null", text: "kept" }), { send: true, value: null })
  assert.deepEqual(fieldValue(field("String"), { mode: "default", text: "" }), { send: false })
  assert.deepEqual(fieldValue(field("String"), value("  two  ")), { send: true, value: "  two  " })
  assert.throws(() => fieldValue(field("Int"), value("")), /f needs a value/)
  assert.deepEqual(entryOf(null, true), { mode: "null", text: "" })
  assert.deepEqual(entryOf("", true), { mode: "value", text: "" })
  assert.deepEqual(entryOf(undefined, false), { mode: "default", text: "" })
  assert.deepEqual(entryOf({ a: 1 }, true), { mode: "value", text: '{"a":1}' })
})

test("large values are sent as written, or refused", () => {
  assert.deepEqual(fieldValue(field("bigint"), value("9223372036854775807")), { send: true, value: "9223372036854775807" })
  assert.deepEqual(fieldValue(field("numeric"), value("1.50")), { send: true, value: "1.50" })
  assert.throws(() => fieldValue(field("Int"), value("9007199254740993")), /integer/)
  assert.deepEqual(fieldValue(field("jsonb"), value('{"a":[1,2]}')), { send: true, value: { a: [1, 2] } })
  assert.throws(() => fieldValue(field("jsonb"), value('{"a":9223372036854775807}')), /too large/)
  assert.throws(() => fieldValue(field("jsonb"), value("{")), /JSON/)
})

test("pages are ordered by the whole key", () => {
  const collection = {
    name: "line",
    columns: [{ name: "note" }, { name: "order_id" }, { name: "position" }],
    pkColumns: [{ name: "order_id" }, { name: "position" }],
    aggregateField: null,
  }
  assert.match(rowsQuery(collection), /order_by: \[\{ order_id: asc \}, \{ position: asc \}\]/)
  const keyless = { ...collection, pkColumns: [], columns: [{ name: "a" }, { name: "doc", scalarType: "json" }, { name: "b" }] }
  assert.match(rowsQuery(keyless), /order_by: \[\{ a: asc \}, \{ b: asc \}\]/)
})
