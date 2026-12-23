// Uses the Todo application in a browser as two people would, signing in at
// authentik, and prints what each saw. Run by test/corpus/todo_app.py.
import { createRequire } from "node:module"

const { chromium } = createRequire(import.meta.url)("playwright")
const { APP, CHANNEL, SHOTS } = process.env
const seen = []
const problems = []
const signedIn = new Set()
const browser = await chromium.launch(CHANNEL ? { channel: CHANNEL } : {})

async function open(name) {
  const page = await (await browser.newContext()).newPage()
  page.on("console", (message) => message.type() === "error" && signedIn.has(name) && problems.push(`${name}: ${message.text()}`))
  page.on("pageerror", (error) => problems.push(`${name}: ${error}`))
  return page
}

const lists = (page) => ({ mine: page.locator(".sliderMenu").nth(0), feed: page.locator(".sliderMenu").nth(1), online: page.locator(".onlineUsersWrapper") })
const titles = (part) => part.locator(".labelContent").allInnerTexts()

async function signIn(page, name) {
  await page.goto(APP)
  await page.click("#qsLoginBtn")
  // By id: its first step has a password box too, for password managers alone.
  for (const field of ['input[name="uidField"]', "#ak-stage-password-input"]) {
    const input = page.locator(field)
    await input.fill(name)
    await input.press("Enter")
  }
  await page.waitForURL(`${APP}/`, { timeout: 60000 })
  await page.locator(".onlineUsersWrapper .userName").first().waitFor()
  // Before, it asks for the session of nobody and says so. From here on it should not.
  signedIn.add(name)
}

// What the page says once it stops changing, or what it still says after a while.
async function settled(read, ready) {
  const end = Date.now() + 20000
  for (;;) {
    const now = await read()
    if (ready(now) || Date.now() > end) return now
    await new Promise((done) => setTimeout(done, 200))
  }
}

async function note(step, page) {
  const { mine, feed, online } = lists(page)
  seen.push({ step, mine: await titles(mine), done: await mine.locator(".labelContent.completed").allInnerTexts(),
    count: (await mine.locator(".footerList > span").innerText()).trim(), feed: await feed.locator("li:has(.userInfoPublic)").allInnerTexts(),
    online: await online.locator(".userName").allInnerTexts() })
}

async function add(part, title) {
  await part.locator("input.input").fill(title)
  await part.locator("input.input").press("Enter")
}

try {
  const alice = await open("alice")
  await signIn(alice, "alice")
  const { mine, feed } = lists(alice)
  await settled(() => feed.locator("li:has(.userInfoPublic)").count(), (n) => n === 7)
  await note("alice signs in", alice)
  if (SHOTS) await alice.screenshot({ path: `${SHOTS}.png` })

  await feed.locator(".loadMoreSection", { hasText: "Load older tasks" }).click()
  await settled(() => feed.locator("li:has(.userInfoPublic)").count(), (n) => n === 11)
  await note("loads older ones", alice)
  await add(mine, "alice: call home")
  await settled(() => titles(mine), (all) => all.includes("alice: call home"))
  await note("adds one", alice)
  await mine.locator("li", { hasText: "alice: buy milk" }).locator("label").click()
  await settled(() => mine.locator(".completed").count(), (n) => n === 2)
  await note("finishes one", alice)
  await mine.locator("a", { hasText: "Active" }).click()
  await note("shows the active ones", alice)
  await mine.locator("a", { hasText: "All" }).click()
  await mine.locator(".clearComp").click()
  await settled(() => titles(mine), (all) => all.length === 1)
  await note("clears the finished ones", alice)
  // What the server kept, not what the page assumed.
  await alice.reload()
  await settled(() => feed.locator("li:has(.userInfoPublic)").count(), (n) => n === 7)
  await note("loads the page again", alice)

  const bob = await open("bob")
  await signIn(bob, "bob")
  await settled(() => lists(bob).online.locator(".userName").count(), (n) => n === 2)
  await settled(() => lists(bob).feed.locator("li:has(.userInfoPublic)").count(), (n) => n === 7)
  await note("bob signs in", bob)
  await add(lists(bob).feed, "bob: hello everyone")
  // Alice hears of it without asking.
  const news = feed.locator(".loadMoreSection", { hasText: "New tasks have arrived! (1)" })
  await news.waitFor({ timeout: 20000 })
  await news.click()
  await settled(() => feed.locator("li:has(.userInfoPublic)").count(), (n) => n === 8)
  await settled(() => lists(alice).online.locator(".userName").count(), (n) => n === 2)
  await note("alice sees bob's", alice)

  await mine.locator("li", { hasText: "alice: call home" }).locator(".closeBtn").click()
  await settled(() => titles(mine), (all) => all.length === 0)
  await note("removes her last", alice)

  signedIn.delete("alice")
  await alice.click("#qsLogoutBtn")
  await alice.waitForURL((url) => !`${url}`.startsWith(APP) || `${url}`.includes("logout"), { timeout: 20000 }).catch(() => {})
  await alice.goto(APP)
  seen.push({ step: "signs out", login: await alice.locator("#qsLoginBtn").isVisible({ timeout: 10000 }).catch(() => false) })
} catch (error) {
  problems.push(`stopped: ${error}`)
  for (const context of browser.contexts()) for (const page of context.pages())
    problems.push(`${page.url()}: ${(await page.locator("body").innerText().catch(() => "")).slice(0, 600)}`)
}
await browser.close()
console.log(JSON.stringify({ seen, problems }))
