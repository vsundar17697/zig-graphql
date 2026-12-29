// Drives every page of the console. test/operations/console_e2e.py runs it
// against a server made for it.
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { createRequire } from "node:module"
import { chromium } from "playwright-core"

const { CONSOLE_URL, GRAPHQL_URL, ADMIN_SECRET, RUNNER_URL, RUNNER_TOKEN, PG_GQL_CHROME, PG_GQL_TEST_SHOTS } = process.env
const axe = readFileSync(createRequire(import.meta.url).resolve("axe-core/axe.min.js"), "utf8")

const browser = await chromium.launch({ executablePath: PG_GQL_CHROME || "/opt/pw-browsers/chromium" })
const problems = []

async function open(name, options) {
  const context = await browser.newContext({ reducedMotion: "reduce", bypassCSP: false, ...options })
  const page = await context.newPage()
  page.setDefaultTimeout(15_000)
  page.on("pageerror", (error) => problems.push(`${name}: ${error.message}`))
  page.on("console", (message) => message.type() === "error" && problems.push(`${name}: ${message.text()}`))
  const button = (label) => page.getByRole("button", { name: label, exact: true })
  return {
    page,
    button,
    async connect() {
      await page.goto(CONSOLE_URL)
      await page.getByLabel("GraphQL URL").fill(GRAPHQL_URL)
      await page.getByRole("textbox", { name: "Admin secret" }).fill(ADMIN_SECRET)
      await button("Connect").click()
      await page.getByRole("heading", { name: "Overview" }).waitFor()
    },
    async goTo(label) {
      await page.getByRole("link", { name: label, exact: true }).click()
      // The data page is headed by the table it shows.
      if (label !== "Data") await page.getByRole("heading", { name: label, exact: true, level: 1 }).waitFor()
      else await page.getByRole("region", { name: "Rows" }).waitFor()
    },
    /** What axe finds, and whether the page is wider than the screen. */
    async check(what) {
      // A button just enabled is drawn as it was until the next frame.
      await page.evaluate(async () => {
        for (let frame = 0; frame < 2; frame++) await new Promise(requestAnimationFrame)
        await Promise.allSettled(document.getAnimations().filter((each) => each.effect.getComputedTiming().endTime !== Infinity).map((each) => each.finished))
      })
      if (PG_GQL_TEST_SHOTS) await page.screenshot({ path: `${PG_GQL_TEST_SHOTS}/${name}-${what}.png` })
      // Evaluated by the debugger, so the page's own policy stays as served.
      await page.evaluate(axe)
      const { violations } = await page.evaluate(() => globalThis.axe.run())
      for (const { id, impact, nodes } of violations)
        if (["serious", "critical"].includes(impact)) problems.push(`${name} ${what}: ${id}, ${nodes[0].target} ${nodes[0].failureSummary}`)
      if (await page.evaluate(() => document.documentElement.scrollWidth > innerWidth)) problems.push(`${name} ${what}: wider than the screen`)
    },
  }
}

async function works() {
  const { page, button, connect, goTo, check } = await open("light", { viewport: { width: 1280, height: 800 } })
  await page.goto(CONSOLE_URL)
  assert.equal(await page.getByLabel("Management URL").inputValue(), new URL(CONSOLE_URL).origin, "the server that serves it is the one it manages")
  await check("connect")
  await page.getByLabel("GraphQL URL").fill(GRAPHQL_URL)
  await page.getByRole("textbox", { name: "Admin secret" }).fill("wrong")
  await button("Connect").click()
  await page.getByText("Not connected").waitFor()
  problems.length = 0 // The browser reports the 401 it was given.
  await connect()
  await page.getByText("Everything is well").waitFor()
  await check("overview")

  await goTo("GraphQL")
  await page.getByTitle("Start a document with todo", { exact: true }).click()
  // By keyboard, from inside the editor.
  await page.getByRole("textbox", { name: "GraphQL document" }).click()
  await page.keyboard.press("ControlOrMeta+Enter")
  await page.getByLabel("Result", { exact: true }).getByText('"TASK 1"', { exact: true }).waitFor()
  await check("graphql")

  await goTo("Data")
  await page.getByRole("heading", { name: "todo" }).waitFor()
  await page.getByText("1 to 50 of 120").waitFor()
  await button("Next page").click()
  await page.getByText("51 to 100 of 120").waitFor()
  await button("Filter").click()
  await page.getByLabel("Column", { exact: true }).selectOption("title")
  await page.getByLabel("Condition", { exact: true }).selectOption("_ilike")
  await page.getByLabel("Value").fill("TASK 11")
  await button("Apply").click()
  await page.getByText("1 to 11 of 11").waitFor()
  await button("id").click()
  await button("id").click()
  await page.locator("tbody tr").first().getByRole("cell", { name: "119", exact: true }).waitFor()
  await check("data")
  await button("Clear").click()
  await button("Insert row").click()
  await page.getByRole("textbox", { name: "title" }).fill("written here")
  await page.getByRole("textbox", { name: "owner" }).fill("u9")
  await check("insert")
  await button("Insert").click()
  await page.getByText("1 to 50 of 121").waitFor()
  const written = page.getByRole("row", { name: /written here/ })
  await written.getByRole("button", { name: "Edit row" }).click()
  await page.getByRole("textbox", { name: "title" }).fill("changed here")
  await button("Save changes").click()
  const changed = page.getByRole("row", { name: /changed here/ })
  await changed.getByRole("button", { name: "Delete row" }).click()
  await button("Delete").click()
  await page.getByText("1 to 50 of 120").waitFor()

  await goTo("Permissions")
  await page.getByRole("textbox", { name: "Table to serve" }).fill("tag")
  await button("Add table").click()
  await check("permissions")
  await button("Review and activate").click()
  await page.getByRole("dialog").getByRole("status").getByText("No role").waitFor()
  await check("activate")
  await button("Activate").click()
  await page.getByText("The change is active").waitFor()
  await button("Edit what user may do with tag").click()
  await page.getByRole("checkbox", { name: "Read", exact: true }).check()
  await check("grant")
  await button("Save to draft").click()
  await page.getByText("Draft, not active yet").waitFor()
  await button("Review and activate").click()
  await page.getByRole("dialog").getByText("user (changed)").waitFor()
  await button("Activate").click()
  await page.getByText("What each role may read and write").waitFor()
  await page.getByRole("tab", { name: "Metadata JSON" }).click()
  await page.getByRole("textbox", { name: "Metadata JSON" }).waitFor()
  await check("metadata")

  await goTo("REST")
  await button("Add route").click()
  await page.getByRole("textbox", { name: "Name" }).fill("tags")
  await page.getByRole("textbox", { name: "Path" }).fill("/api/v1/tags")
  await page.getByRole("textbox", { name: "Query" }).click()
  await page.keyboard.insertText("query Tags { tag { id label } }")
  await check("route")
  await button("Review").click()
  await button("Activate").click()
  await button("Try /api/v1/tags").click()
  await button("Send").click()
  await page.getByLabel("Answer").waitFor()
  await check("rest")

  await goTo("Events")
  await page.getByText("failed", { exact: true }).last().waitFor()
  await check("events")
  await button("todo_written").click()
  await page.getByRole("dialog").getByText("not today").waitFor()
  await check("event")
  await button("Send again").click()
  await page.getByText("The event is sent again").waitFor()

  await goTo("SQL")
  await page.getByLabel("Runner URL").fill(RUNNER_URL)
  await page.getByLabel("Token").fill(RUNNER_TOKEN)
  await check("runner")
  await button("Connect to the runner").click()
  await page.getByText("0001_todo.sql").waitFor()
  await page.getByLabel("Name", { exact: true }).fill("add_albums")
  await page.getByRole("textbox", { name: "SQL", exact: true }).click()
  await page.keyboard.insertText("CREATE TABLE album (id int PRIMARY KEY);")
  await button("Apply migration").click()
  await button("Apply").click()
  await page.getByText("0003_add_albums.sql").first().waitFor()
  await check("sql")

  // The role chosen is the role that asks.
  await page.getByLabel("Requests run as").selectOption("user")
  await goTo("GraphQL")
  await button("Run").click()
  await page.getByText("1 error").waitFor()

  await button("Disconnect").click()
  await page.getByRole("heading", { name: "Connect to a server" }).waitFor()
  assert.equal(await page.evaluate((secret) => JSON.stringify([{ ...localStorage }, { ...sessionStorage }]).includes(secret), ADMIN_SECRET), false, "the secret is stored nowhere")
}

async function looks(name, options, menu) {
  const { page, connect, goTo, check, button } = await open(name, options)
  await connect()
  for (const label of ["Overview", "GraphQL", "Data", "SQL", "Permissions", "REST", "Events"]) {
    if (menu) await button("Open menu").click()
    await goTo(label)
    await page.waitForLoadState("networkidle")
    if (label === "GraphQL") await page.getByRole("textbox", { name: "GraphQL document" }).waitFor()
    await check(label.toLowerCase())
  }
}

async function keyboard() {
  const { page, connect } = await open("keyboard", { viewport: { width: 1280, height: 800 } })
  await connect()
  await page.keyboard.press("Tab")
  assert.equal(await page.evaluate(() => document.activeElement.textContent.trim()), "Skip to the page")
  await page.keyboard.press("Enter")
  assert.equal(await page.evaluate(() => document.activeElement.id), "content")
  await page.evaluate(() => (location.hash = "#/permissions/user"))
  const edit = page.getByRole("button", { name: "Edit what user may do with todo" })
  await edit.focus()
  await page.keyboard.press("Enter")
  await page.getByRole("dialog").waitFor()
  // It is on the page a moment before it takes the focus.
  await page.waitForFunction(() => document.querySelector("[role=dialog]").contains(document.activeElement), null, { timeout: 5000 })
  await page.keyboard.press("Escape")
  await page.getByRole("dialog").waitFor({ state: "detached" })
}

try {
  await works()
  await looks("dark", { viewport: { width: 1280, height: 800 }, colorScheme: "dark" }, false)
  await looks("narrow", { viewport: { width: 360, height: 740 }, hasTouch: true }, true)
  await keyboard()
} catch (error) {
  const pages = browser.contexts().flatMap((context) => context.pages())
  if (PG_GQL_TEST_SHOTS) await pages.at(-1)?.screenshot({ path: `${PG_GQL_TEST_SHOTS}/failed.png` })
  console.error(problems)
  throw error
} finally {
  await browser.close()
}
assert.deepEqual(problems, [])
console.log("browser: every page works; axe finds nothing serious in light, dark or on a narrow screen")
