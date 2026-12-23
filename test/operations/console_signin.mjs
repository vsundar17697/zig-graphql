// The console's own sign-in code against a running provider, filling in its
// login form as a person would. Run by directory_e2e.py, providers_e2e.py and
// todo_app.py.
import { begin, complete } from "../../console/src/features/connection/oidc.ts"

const { ISSUER, CLIENT, REDIRECT, EMAIL, PASSWORD } = process.env
const kept = new Map()
const store = {
  getItem: (key) => kept.get(key) ?? null,
  setItem: (key, value) => kept.set(key, value),
  removeItem: (key) => kept.delete(key),
}

let url = await begin({ issuer: ISSUER, clientId: CLIENT, scope: process.env.SCOPE ?? "openid email groups" }, REDIRECT, store)
let body
const cookies = new Map()
async function ask(target, sent, headers = {}) {
  const cookie = [...cookies].map(([name, value]) => `${name}=${value}`).join("; ")
  const answer = await fetch(target, { redirect: "manual", method: sent ? "POST" : "GET", body: sent, headers: { ...headers, ...(cookie && { cookie }) } })
  for (const written of answer.headers.getSetCookie()) {
    const [, name, value] = /^([^=]+)=([^;]*)/.exec(written)
    cookies.set(name, value)
  }
  return answer
}
// authentik's page has no form of its own: it asks for one step after another.
async function steps(page) {
  let target = new URL(`/api/v3/flows/executor/${page.pathname.split("/")[3]}/?${new URLSearchParams({ query: page.search.slice(1) })}`, page).href
  let answer = await ask(target)
  for (let step = 0; step < 10; step += 1) {
    const next = answer.headers.get("location")
    if (next) {
      target = new URL(next, target).href
      answer = await ask(target)
      continue
    }
    const { component, to } = await answer.json()
    if (component === "xak-flow-redirect") return new URL(to, page).href
    answer = await ask(target, JSON.stringify({ component, uid_field: EMAIL, password: PASSWORD }), { "content-type": "application/json" })
  }
  throw new Error("no end to the sign-in")
}
for (let step = 0; step < 10 && !url.startsWith(REDIRECT); step += 1) {
  const answer = await ask(url, body)
  body = undefined
  const next = answer.headers.get("location")
  if (next) {
    url = new URL(next, url).href
    continue
  }
  if (new URL(url).pathname.startsWith("/if/flow/")) {
    url = await steps(new URL(url))
    continue
  }
  const form = /<form[^>]*action="([^"]+)"/.exec(await answer.text())
  if (!form) throw new Error(`no login form at ${url}: ${answer.status}`)
  url = new URL(form[1].replaceAll("&amp;", "&"), url).href
  body = new URLSearchParams({ login: EMAIL, username: EMAIL, password: PASSWORD })
}
console.log(JSON.stringify(await complete(url, store)))
