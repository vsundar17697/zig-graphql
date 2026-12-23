// Uses examples/photos in a browser as three people would, signing in at
// authentik, and prints what each saw. Run by test/app/photos_test.py.
import { createRequire } from "node:module"

const { chromium } = createRequire(import.meta.url)("playwright")
const { APP, CHANNEL, PICTURES, SHOTS } = process.env
const seen = []
const problems = []
const browser = await chromium.launch(CHANNEL ? { channel: CHANNEL } : {})

async function open(name) {
  const page = await (await browser.newContext({ viewport: { width: 700, height: 900 }, colorScheme: "light" })).newPage()
  page.setDefaultTimeout(20000)
  page.on("console", (message) => message.type() === "error" && problems.push(`${name}: ${message.text()}`))
  page.on("pageerror", (error) => problems.push(`${name}: ${error}`))
  await page.goto(APP)
  await page.getByRole("button", { name: "Sign in" }).click()
  // By id: its first step has a password box too, for password managers alone.
  for (const field of ['input[name="uidField"]', "#ak-stage-password-input"]) {
    const input = page.locator(field)
    await input.fill(name)
    await input.press("Enter")
  }
  await page.waitForURL(APP + "/", { timeout: 60000 })
  return page
}

// The page's words once they are as expected; those it still says after a while are the failure.
async function note(step, page, ...expected) {
  const end = Date.now() + 20000
  for (;;) {
    const words = (await page.locator("#root").innerText()).replace(/\s*\n\s*/g, "\n").split("\n")
    const text = words.join("\n")
    const missing = expected.filter((part) => (part.startsWith("!") ? text.includes(part.slice(1)) : !text.includes(part)))
    if (missing.length === 0 && !text.includes("Loading…")) return void seen.push({ step, words })
    if (Date.now() > end) throw new Error(`${step}: ${JSON.stringify(missing)} in ${text}`)
    await page.waitForTimeout(100)
  }
}

const button = (within, name) => within.getByRole("button", { name, exact: true })
const link = (within, name) => within.getByRole("link", { name, exact: true })
const post = (page, title) => page.getByRole("article", { name: title })
const go = (page, where) => page.evaluate((hash) => void (location.hash = hash), where)
const shot = (page, name) => SHOTS && page.screenshot({ path: `${SHOTS}-${name}.png` })

async function say(page, box, words) {
  await page.getByLabel(box, { exact: true }).fill(words)
  await button(page, "Send").click()
}

async function share(page, caption, ...files) {
  await link(page, "Share").click()
  await page.getByLabel("Photos").setInputFiles(files.map((file) => `${PICTURES}/${file}.png`))
  await page.locator(".grid img").nth(files.length - 1).waitFor()
  await page.getByLabel("Caption").fill(caption)
  await button(page, "Share").click()
}

try {
  // ---- Reading
  const alice = await open("alice")
  await note("alice's feed", alice, "Last snow", "Blue hour", "Nobody else here", "Older posts", "!Harbour")
  await shot(alice, "feed")
  await button(alice, "Older posts").click()
  await note("a second page", alice, "The long way up", "Harbour", "Fog on the pass", "Older posts")
  await button(alice, "Older posts").click()
  await note("the last page", alice, "First light", "That is all.")

  await link(alice, "Explore").click()
  await note("the most liked, none of them private", alice, "Most liked", "2 likes", "!Private view")
  await alice.getByLabel("Search people").fill("MI")
  await note("a search", alice, "Mira Holt")
  await alice.getByLabel("Search people").fill("berg")
  await note("another search", alice, "Nils Berg", "!Mira Holt")
  await go(alice, "#/explore/mountains")
  await note("a tag", alice, "#mountains", "Fog on the pass", "!Harbour", "!Private view")
  await go(alice, "#/person/nils")
  await note("a private profile", alice, "Ask to follow", "This account is private.", "!posts")
  await go(alice, "#/post/8")
  await note("a private post", alice, "This post is not here, or not for you.")
  await go(alice, "#/person/mira")
  await note("a public profile", alice, "7 posts · 2 followers · 0 following", "Unfollow")

  // ---- Writing
  await go(alice, "#/post/3")
  await note("a post", alice, "Harbour", "♡ Like", "0 likes")
  await button(alice, "♡ Like").click()
  await note("liked", alice, "♥ Liked", "1 likes")
  await button(alice, "♥ Liked").click()
  await note("not liked any more", alice, "♡ Like", "0 likes")

  await link(alice, "alice").click()
  await button(alice, "Edit profile").click()
  await alice.getByLabel("About").fill("Lakes now")
  await alice.getByLabel("Private account").check()
  await button(alice, "Save profile").click()
  await note("her profile, now private", alice, "Lakes now", "No posts yet.", "!Save profile")

  await share(alice, "Two of the lake #lake", "one", "two")
  await note("her post is first in her feed", alice, "Two of the lake", "1 of 2")
  await button(post(alice, "Two of the lake #lake"), "Next").click()
  await note("its second picture", alice, "2 of 2")
  await shot(alice, "shared")

  // ---- Asking to follow a private account
  const bob = await open("bob")
  await note("bob's first visit", bob, "Follow someone to see their photos.", "bob")
  await go(bob, "#/post/9")
  await note("he may not see it", bob, "This post is not here, or not for you.")
  await link(bob, "Explore").click()
  await bob.getByLabel("Search people").fill("ali")
  await link(bob, "alice").click()
  await note("alice, to bob", bob, "Ask to follow", "This account is private.")
  await button(bob, "Ask to follow").click()
  await note("he asks", bob, "Requested", "This account is private.")

  await note("she is told at once", alice, "Inbox1")
  await link(alice, "Inbox1").click()
  await note("his request", alice, "bob asks to follow you", "Accept")
  await button(alice, "Accept").click()
  await note("accepted", alice, "Accepted")
  await button(alice, "Mark all as seen").click()
  await note("seen", alice, "!Inbox1")

  await note("so is he", bob, "Inbox1")
  await link(bob, "Inbox1").click()
  await note("his answer", bob, "alice accepted your request")
  await link(bob, "Feed").click()
  await note("her post, to him", bob, "Two of the lake")

  // ---- Both on one post
  await go(alice, "#/post/9")
  await note("her post", alice, "Edit caption", "0 likes")
  await button(post(bob, "Two of the lake #lake"), "♡ Like").click()
  await note("his like reaches her page", alice, "♡ Like", "1 likes", "Inbox1")
  await go(bob, "#/post/9")
  await say(bob, "Comment", "Where is this? 🏔️")
  await note("so does his comment", alice, "bob\nWhere is this? 🏔️", "1 comments", "Inbox2")
  await say(alice, "Comment", "Up north")
  await note("and her answer his", bob, "alice\nUp north", "2 comments", "!Edit caption")
  await shot(bob, "talk")
  await alice.locator(".comments li", { hasText: "Where is this" }).getByRole("button", { name: "Delete" }).click()
  await note("a comment she removes leaves his page", bob, "alice\nUp north", "1 comments", "!Where is this")
  await button(alice, "Edit caption").click()
  await alice.getByLabel("Caption").fill("One lake, twice #lake #north")
  await button(alice, "Save caption").click()
  await note("a new caption", alice, "One lake, twice", "!Save caption")
  await go(bob, "#/explore/north")
  await note("its new tag finds it", bob, "#north", "One lake, twice")

  // ---- Messages
  await go(alice, "#/messages/bob")
  await note("no messages", alice, "Bob\nSend")
  await say(alice, "Message", "Coming on Sunday?")
  await note("sent", alice, "Coming on Sunday?")
  await say(alice, "Message", "Bring boots")
  await go(bob, "#/messages/alice")
  await note("he opens them later", bob, "Coming on Sunday?\nBring boots")
  await say(bob, "Message", "Yes!")
  await note("she reads his answer", alice, "Bring boots\nYes!")
  await shot(alice, "messages")

  // ---- What arrives while he reads his feed
  await link(bob, "Feed").click()
  await note("his feed", bob, "One lake, twice", "That is all.")
  await share(alice, "Ten at once", ...Array(5).fill(["one", "two"]).flat())
  await note("ten pictures in one post", alice, "Ten at once", "1 of 10")
  await note("he is told of it", bob, "New posts", "!Ten at once")
  await button(bob, "New posts").click()
  await note("and reads it", bob, "Ten at once", "!New posts")
  await alice.reload()
  await note("what the server kept", alice, "Inbox2", "Ten at once", "One lake, twice")
  await go(alice, "#/post/10")
  await button(alice, "Delete post").click()
  await note("she deletes it", alice, "One lake, twice", "Blue hour", "!Ten at once")

  await go(bob, "#/person/alice")
  await button(bob, "Unfollow").click()
  await note("he stops following", bob, "Ask to follow", "This account is private.")
  await go(bob, "#/post/9")
  await note("and may not see it again", bob, "This post is not here, or not for you.")

  // ---- Nobody the application knows. How it is said differs, so only that.
  const before = problems.length
  const carol = await open("carol")
  seen.push({ step: "carol has no role", told: (await carol.getByRole("alert").innerText()) !== "" })
  problems.length = before
  await button(alice, "Sign out").click()
  await note("alice signs out", alice, "Sign in")
} catch (error) {
  problems.push(`stopped: ${error}`)
}
await browser.close()
console.log(JSON.stringify({ seen, problems }))
