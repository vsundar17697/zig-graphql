import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import test from "node:test"

const read = (path: string) => readFileSync(new URL(path, import.meta.url), "utf8")
const flat = (text: string) => text.replace(/\s+/g, " ").trim()

// The build lists the packages in the scripts, and does not see these.
test("the notices hold the whole licence of each package that the style sheet imports", () => {
  const notices = flat(read("../../THIRD_PARTY_NOTICES.md"))
  const imported = [...read("../src/index.css").matchAll(/^@import "([^"]+)"/gm)].map(([, name]) => name)
  assert.ok(imported.length > 0)
  for (const name of imported)
    for (const paragraph of read(`../node_modules/${name}/LICENSE`).split(/\n\s*\n/))
      assert.ok(notices.includes(flat(paragraph)), `${name}: ${paragraph}`)
})
