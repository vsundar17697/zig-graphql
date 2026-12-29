// Uses UW Flow in a browser and prints what each screen said. Run by
// test/corpus/uwflow_app.py.
import { mkdirSync } from "node:fs"
import { createRequire } from "node:module"

const { chromium } = createRequire(import.meta.url)("playwright")
const { APP, CHANNEL, SHOTS, TRANSCRIPT, AHEAD } = process.env
const seen = []
let last = null
const problems = []
const failed = []
let stopped = null
if (SHOTS) mkdirSync(SHOTS, { recursive: true })
const browser = await chromium.launch(CHANNEL ? { channel: CHANNEL } : {})

const worded = (request) => `${request.method()} ${request.url()} ${request.postData()?.slice(0, 200) ?? ""}`

async function open(name) {
  const context = await browser.newContext({ viewport: { width: 1280, height: 1000 }, timezoneId: "America/Toronto" })
  // Its fonts, statistics and sign-in buttons of others are not here.
  await context.route((url) => url.origin !== APP, (route) => route.abort())
  const page = await context.newPage()
  last = page
  page.asked = new Set()
  for (const end of ["requestfinished", "requestfailed"]) page.on(end, (request) => page.asked.delete(request))
  // Chrome does not tell the end of what a page asked that has been left: the next page forgets it.
  // An address that changes without a request for a page leaves nothing.
  let next = null
  page.on("request", (request) => {
    page.asked.add(request)
    if (request.isNavigationRequest() && request.frame() === page.mainFrame()) next = request
  })
  page.on("framenavigated", (frame) => {
    if (!next || frame !== page.mainFrame()) return
    for (const request of page.asked) if (request !== next) page.asked.delete(request)
    next = null
  })
  // In the middle of the seed's first term.
  await page.addInitScript(() => {
    const now = Date.parse("2026-02-04T15:00:00Z")
    globalThis.Date = class extends Date {
      constructor(...given) { given.length ? super(...given) : super(now) }
      static now() { return now }
    }
  })
  page.on("console", (message) => /GQL Error|ApolloError/.test(message.text()) && problems.push(`${name}: ${message.text()}`))
  page.on("pageerror", (error) => problems.push(`${name}: ${error}`))
  // Why a request failed: a page being left aborts its own.
  page.on("requestfailed", (request) => new URL(request.url()).origin === APP && failed.push(`${name}: ${request.failure()?.errorText} ${worded(request)}`))
  page.setDefaultTimeout(15000)
  return page
}

// Once nothing is on its way, nor has been for a moment.
async function settled(page) {
  const late = Date.now() + 30000
  for (let quiet = 0; quiet < 6; quiet = page.asked.size ? 0 : quiet + 1) {
    if (Date.now() > late) throw new Error(`not answered in 30 s: ${[...page.asked].map(worded).join("; ")}`)
    await page.waitForTimeout(60)
  }
}

async function note(step, page) {
  await page.mouse.move(0, 0)
  await settled(page)
  const text = (await page.locator("body").innerText()).split("\n").map((line) => line.trim()).filter(Boolean)
  const fields = await page.locator("input, textarea").evaluateAll((all) => all.map((one) => (one.type === "checkbox" ? one.checked : one.value)))
  seen.push({ step, at: page.url().slice(APP.length), text, fields })
  if (SHOTS) await page.screenshot({ path: `${SHOTS}/${String(seen.length).padStart(2, "0")} ${step.replaceAll("/", "-")}.png`, fullPage: true })
}

// What it says for a few seconds after a change, noted and put away.
async function said(step, page) {
  const toast = page.locator(".Toastify__toast").first()
  seen.push({ step: `${step}, it says`, text: [(await toast.innerText()).trim()] })
  await toast.click()
  await toast.waitFor({ state: "detached" })
}

const press = (page, name) => page.getByRole("button", { name, exact: true }).last().click()

// Buttons with a picture and no name, found by the first line of the drawing.
const DRAWN = { star: 'polygon[points^="12 2"]', bell: 'path[d^="M18 8A6"]', up: 'path[d^="M14 9V5"]', down: 'path[d^="M10 15v4"]', bin: 'polyline[points^="3 6"]' }
const picture = (page, name) => page.locator("svg").filter({ has: page.page ? page.page().locator(DRAWN[name]) : page.locator(DRAWN[name]) })
const pictured = (page, name) => page.locator("button").filter({ has: page.page ? page.page().locator(DRAWN[name]) : page.locator(DRAWN[name]) })

async function slide(page, question, to) {
  const handle = page.locator("div").filter({ hasText: new RegExp(`^${question.replace("?", "\\?")}`) }).filter({ has: page.locator(".slider-handles") }).last().locator(".slider-handles")
  const rail = await handle.locator("..").boundingBox()
  await page.mouse.click(rail.x + (rail.width * to) / 4, rail.y + rail.height / 2)
  await page.waitForTimeout(200)
}

async function choose(page, showing, option) {
  await page.getByRole("button", { name: showing, exact: true }).last().click()
  await page.getByRole("menuitem", { name: option, exact: true }).click()
}

async function signIn(name, email, password = "correct horse") {
  const page = await open(name)
  await page.goto(APP + "/")
  await page.getByPlaceholder("Email").fill(email)
  await page.getByPlaceholder("Password").fill(password)
  await press(page, "Log in")
  if (password !== "correct horse" || name === "ben again") return page
  await said(`${name}: signed in`, page)
  await page.waitForURL("**/profile")
  return page
}

async function guests() {
  const page = await open("guest")
  for (const path of ["/", "/explore?q=", "/explore?q=&t=prof", "/course/cs135", "/course/cs135old", "/professor/grace_example", "/profile", "/shared-classes", "/swap", "/welcome", "/about", "/privacy", "/nothing-here"]) {
    await page.goto(APP + path)
    await note(`guest: ${path}`, page)
  }
  await page.goto(APP + "/course/cs135")
  await page.getByText("Professor reviews (1)").click()
  await note("guest: professor reviews", page)
  await press(page, "Add your review")
  await note("guest: asked to sign in to review", page)
}

async function searching() {
  const page = await open("search")
  await page.goto(APP + "/explore?q=")
  await settled(page)
  for (const column of ["Useful", "Easy", "Liked", "Ratings", "Course code"]) {
    for (const time of ["once", "twice"]) {
      await page.locator("th, [role=columnheader]").filter({ hasText: column }).first().click()
      await note(`search: ${column} pressed ${time}`, page)
    }
  }
  await page.getByText("Profs (2)").click()
  for (const column of ["Clear", "Engaging", "Liked"]) {
    await page.locator("th, [role=columnheader]").filter({ hasText: column }).first().click()
    await note(`search: professors by ${column}`, page)
  }
  await page.keyboard.press("Control+k")
  await page.keyboard.type("cs13")
  await note("search: as it is typed", page)
  await page.keyboard.press("Enter")
  await note("search: what it found", page)
}

async function reviewing() {
  const wrong = await signIn("wrong password", "ada@example.test", "wrong horse")
  await note("ada: the wrong password", wrong)
  const page = await signIn("ada", "ada@example.test")
  await note("ada: profile", page)
  await page.goto(APP + "/course/cs136")
  await note("ada: a course taken and not reviewed", page)
  await press(page, "Add your review")
  await note("ada: the empty review", page)
  await slide(page, "Useful?", 3)
  await slide(page, "Easy?", 1)
  await page.getByText("Yes", { exact: true }).locator("xpath=preceding-sibling::*").click()
  await page.getByPlaceholder("Add any comments or tips...").first().fill("Practise \"pointers\" early.\nIt's 100% worth it — vraiment.")
  await choose(page, "select your professor", "Alan Example")
  await page.waitForTimeout(400)
  await slide(page, "Clear?", 2)
  await slide(page, "Engaging?", 4)
  await page.getByPlaceholder("Add any comments or tips...").nth(1).fill("Answers every question.")
  await note("ada: the review, filled in", page)
  await press(page, "Post")
  await said("ada: posted", page)
  await note("ada: the course with it", page)
  await press(page, "Edit your review")
  await note("ada: the review again", page)
  await slide(page, "Easy?", 0)
  await page.getByPlaceholder("Add any comments or tips...").first().fill("Practise pointers early.")
  await choose(page, "anonymously", "as yourself")
  await press(page, "Post")
  await said("ada: changed", page)
  await note("ada: the course with the change", page)
  await page.goto(APP + "/professor/alan_example")
  await note("ada: the professor with it", page)
  return page
}

async function smaller(page) {
  await page.goto(APP + "/course/cs135")
  await settled(page)
  await pictured(page, "star").first().click()
  await said("ada: a favourite", page)
  await pictured(page, "bell").first().click()
  await said("ada: told of seats", page)
  await pictured(page.locator("div", { hasText: "Heavy on proofs." }), "up").last().click()
  await note("ada: a favourite, a bell and a vote", page)
  await page.reload()
  await note("ada: the same, read again", page)
  await pictured(page, "bell").first().click()
  await said("ada: no longer told", page)
  await pictured(page.locator("div", { hasText: "Heavy on proofs." }), "up").last().click()
  await pictured(page, "down").first().click()
  await note("ada: the vote taken back and the course not liked", page)
  await page.goto(APP + "/course/cs136")
  await settled(page)
  await pictured(page, "star").first().click()
  await said("ada: a second favourite", page)
  await press(page, "Edit your review")
  await picture(page, "bin").last().click()
  await note("ada: sure to delete the review", page)
  await press(page, "Delete")
  await said("ada: deleted", page)
  await note("ada: the course without it", page)
  await page.goto(APP + "/profile")
  await note("ada: profile with favourites", page)
  await pictured(page.locator("div", { hasText: "Favourites" }), "star").last().click()
  await said("ada: a favourite no more", page)
  await page.getByText("ada@example.test").click()
  await page.getByPlaceholder("Email").fill("ada.new@example.test")
  await note("ada: another address", page)
  await page.getByPlaceholder("Email").press("Enter")
  await said("ada: address changed", page)
  await note("ada: profile with it", page)
  await press(page, "Edit review")
  await note("ada: a review from the profile", page)
}

async function swapping(page) {
  await page.goto(APP + "/swap")
  await note("ada: swap, the tour", page)
  await press(page, "Skip")
  await page.getByRole("button", { name: /CS 135.*LEC 001/s }).first().click()
  await note("ada: swap, one class", page)
  await press(page, "Choose section")
  await note("ada: swapped", page)
  await page.reload()
  await note("ada: swapped, read again", page)
  await page.getByRole("button", { name: /CS 136/ }).first().click()
  await note("ada: swap, another class", page)
  await press(page, "Spring 2026")
  await note("ada: swap, next term", page)
}

async function sharing(ada) {
  await ada.goto(APP + "/shared-classes")
  await note("ada: groups, the tour", ada)
  await press(ada, "Skip")
  await ada.getByPlaceholder("Group name, e.g. Study crew").fill("Pointer club")
  await press(ada, "Create group")
  await ada.getByText("All groups").waitFor()
  await note("ada: a new group", ada)
  for (const guest of ["ben@example.test", "nobody@example.test"]) {
    await ada.getByPlaceholder("Email").fill(guest)
    await press(ada, "Send invite")
    await ada.getByText(`Invite sent to ${guest}`).waitFor()
  }
  await note("ada: two invited", ada)

  const ben = await signIn("ben", "ben@example.test")
  await note("ben: profile without a schedule", ben)
  await press(ben, "Add current / upcoming term")
  await ben.locator("textarea").last().fill("MATH 135\nSection\n")
  await note("ben: a schedule without its term", ben)
  const pasted = (term, first, second) => `${term} | Undergraduate\nCS 135-001\n(${first})\nFunctional Prog (LEC)\nMC 2038\nCS 136-001\n(${second})\nAlgorithms (LEC)\nMC 4064\n`
  await ben.locator("textarea").last().fill(pasted("Winter 2026", 1001, 1003))
  await note("ben: a schedule of a term that is over", ben)
  await ben.locator("textarea").last().fill(pasted(AHEAD, 3001, 3002))
  await said("ben: schedule taken", ben)
  await note("ben: profile with a schedule", ben)
  await press(ben, "Add previous terms")
  await ben.locator("input[type=file]").setInputFiles(TRANSCRIPT)
  await said("ben: transcript taken", ben)
  await note("ben: profile with a transcript", ben)

  await ben.goto(APP + "/shared-classes")
  await settled(ben)
  await press(ben, "Skip")
  await note("ben: invited", ben)
  await ben.goto(`${APP}/shared-classes?invite=${"0123abcd".repeat(4)}`)
  await said("ben: the link in the invitation", ben)
  // It asks for the groups as it accepts, and whichever is first decides what it shows.
  await ben.goto(APP + "/shared-classes")
  await note("ben: a member", ben)
  await ben.getByText("Seeded study group").click()
  await note("ben: the group", ben)
  await ada.getByText("All groups").click()
  await note("ada: her groups", ada)
  for (const [group, holds] of [["Seeded study group", "one"], ["Seeded chess club", "the other"]]) {
    await ada.getByText(group).click()
    await note(`ada: ${holds} of the groups`, ada)
    await ada.getByText("All groups").click()
  }
  await ada.getByText("Pointer club").click()
  await press(ben, "Leave group")
  await note("ben: left", ben)
  ada.once("dialog", (dialog) => dialog.accept())
  await press(ada, "Delete group")
  await note("ada: the group deleted", ada)
  return ben
}

async function leaving(ada, ben) {
  const page = await open("newcomer")
  await page.goto(APP + "/")
  await page.getByText("Sign up").click()
  await page.getByPlaceholder("First Name").fill("Çelia")
  await page.getByPlaceholder("Last Name").fill("O'Example")
  await page.getByPlaceholder("Password", { exact: true }).fill("correct horse")
  await page.getByPlaceholder("Confirm Password").fill("correct horse")
  await page.getByPlaceholder("UWaterloo Email").fill("celia@example.test")
  await press(page, "Sign Up")
  await note("newcomer: an address from elsewhere", page)
  await page.getByPlaceholder("UWaterloo Email").fill("celia@uwaterloo.ca")
  await press(page, "Sign Up")
  await page.waitForURL("**/welcome")
  await said("newcomer: signed up", page)
  await note("newcomer: welcome", page)
  await page.getByText("skip this step >").click()
  await note("newcomer: welcome, the schedule", page)
  await page.getByText("skip this step >").click()
  await note("newcomer: profile", page)
  await page.goto(APP + "/course/math135")
  await note("newcomer: a course without reviews", page)
  await page.goto(APP + "/swap")
  await note("newcomer: nothing to swap", page)

  await ben.goto(APP + "/profile")
  await ben.getByText("Delete account").click()
  await note("ben: sure to delete the account", ben)
  await press(ben, "Delete")
  await said("ben: account deleted", ben)
  await note("ben: gone", ben)
  await signIn("ben again", "ben@example.test").then((again) => note("ben: signing in again", again))
  await ada.goto(APP + "/course/cs135")
  await note("ada: a review whose writer is gone", ada)
  await ada.getByRole("button", { name: "Profile menu" }).click()
  await ada.getByRole("menuitem", { name: "Log out" }).click()
  await said("ada: signed out", ada)
  await note("ada: signed out", ada)
}

try {
  await guests()
  await searching()
  const ada = await reviewing()
  await smaller(ada)
  await swapping(ada)
  const ben = await sharing(ada)
  await leaving(ada, ben)
} catch (error) {
  stopped = `after "${seen.at(-1)?.step}": ${error.stack}`
  if (SHOTS) await last.screenshot({ path: `${SHOTS}/stopped.png` })
}
await browser.close()
console.log(JSON.stringify({ seen, problems, failed, stopped }))
