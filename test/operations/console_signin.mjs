// The console's own sign-in code against a running provider, filling in its
// login form as a person would. Run by directory_e2e.py and providers_e2e.py.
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
for (let step = 0; step < 10 && !url.startsWith(REDIRECT); step += 1) {
  const cookie = [...cookies].map(([name, value]) => `${name}=${value}`).join("; ")
  const answer = await fetch(url, { redirect: "manual", method: body ? "POST" : "GET", body, headers: cookie ? { cookie } : {} })
  for (const written of answer.headers.getSetCookie()) {
    const [, name, value] = /^([^=]+)=([^;]*)/.exec(written)
    cookies.set(name, value)
  }
  body = undefined
  const next = answer.headers.get("location")
  if (next) {
    url = new URL(next, url).href
    continue
  }
  const form = /<form[^>]*action="([^"]+)"/.exec(await answer.text())
  if (!form) throw new Error(`no login form at ${url}: ${answer.status}`)
  url = new URL(form[1].replaceAll("&amp;", "&"), url).href
  body = new URLSearchParams({ login: EMAIL, username: EMAIL, password: PASSWORD })
}
console.log(JSON.stringify(await complete(url, store)))
