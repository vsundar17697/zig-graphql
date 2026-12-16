import assert from "node:assert/strict"
import test from "node:test"
import { begin, complete, type Store } from "../src/features/connection/oidc.ts"

const ISSUER = "https://id.example/dex"
const REDIRECT = "http://localhost:5173/"
const PROVIDER = { issuer: ISSUER, clientId: "console" }

function memory(): Store {
  const kept = new Map<string, string>()
  return {
    getItem: (key) => kept.get(key) ?? null,
    setItem: (key, value) => void kept.set(key, value),
    removeItem: (key) => void kept.delete(key),
  }
}

const encode = (value: unknown) => Buffer.from(JSON.stringify(value)).toString("base64url")
const jwt = (claims: object) => `${encode({ alg: "RS256" })}.${encode(claims)}.signature`

/** A provider that answers discovery and one code exchange with `claims`. */
function provider(claims: (nonce: string) => object, seen: URLSearchParams[] = [], nonce = { value: "" }) {
  const send = (async (url: string, init?: RequestInit) => {
    if (url.endsWith("/.well-known/openid-configuration"))
      return Response.json({ issuer: ISSUER, authorization_endpoint: `${ISSUER}/auth`, token_endpoint: `${ISSUER}/token` })
    seen.push(new URLSearchParams(String(init?.body)))
    return Response.json({ id_token: jwt(claims(nonce.value)) })
  }) as typeof fetch
  return { send, seen, nonce }
}

const good = (nonce: string) => ({
  iss: ISSUER, aud: "console", exp: 2_000_000_000, sub: "1", email: "alice@example.org", nonce,
})

async function started(claims: (nonce: string) => object = good) {
  const store = memory()
  const fake = provider(claims)
  const asked = new URL(await begin(PROVIDER, REDIRECT, store, fake.send))
  fake.nonce.value = asked.searchParams.get("nonce")!
  const back = `${REDIRECT}?code=c0de&state=${asked.searchParams.get("state")}`
  return { store, asked, back, ...fake }
}

test("signs in by authorization code, proving it asked", async () => {
  const { store, asked, back, send, seen } = await started()
  assert.equal(asked.searchParams.get("response_type"), "code")
  assert.equal(asked.searchParams.get("redirect_uri"), REDIRECT)
  assert.equal(asked.searchParams.get("code_challenge_method"), "S256")
  assert.equal(asked.searchParams.has("client_secret"), false)

  const session = await complete(back, store, send)
  assert.equal(session?.name, "alice@example.org")
  assert.equal(session?.expiresAt, 2_000_000_000_000)
  assert.equal(seen[0].get("code"), "c0de")
  const verifier = seen[0].get("code_verifier")!
  const hashed = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(verifier))
  assert.equal(asked.searchParams.get("code_challenge"), Buffer.from(hashed).toString("base64url"))
  // Nothing is left to replay.
  assert.equal(await complete(back, store, send), null)
  assert.equal(seen.length, 1)
})

test("an ordinary visit is not a sign-in", async () => {
  const { store, send } = await started()
  assert.equal(await complete(REDIRECT, store, send), null)
  assert.equal(await complete(`${REDIRECT}?code=x&state=y`, memory(), send), null)
})

test("refuses an answer that was not asked for, or is for another", async () => {
  const wrongState = await started()
  await assert.rejects(complete(`${REDIRECT}?code=c&state=forged`, wrongState.store, wrongState.send), /state/)
  assert.equal(wrongState.seen.length, 0)

  const denied = await started()
  const state = new URL(denied.back).searchParams.get("state")
  await assert.rejects(complete(`${REDIRECT}?error=access_denied&state=${state}`, denied.store, denied.send), /access_denied/)

  for (const [claim, value] of [["nonce", "other"], ["aud", "another"], ["iss", "https://evil.example"]] as const) {
    const flow = await started((nonce) => ({ ...good(nonce), [claim]: value }))
    await assert.rejects(complete(flow.back, flow.store, flow.send), new RegExp(claim))
  }
})

test("only a provider that names itself, over a protected connection", async () => {
  const fake = provider(good)
  await assert.rejects(begin({ ...PROVIDER, issuer: "http://id.example/dex" }, REDIRECT, memory(), fake.send), /https/)
  await assert.rejects(begin({ ...PROVIDER, issuer: "https://other.example" }, REDIRECT, memory(), fake.send), /issuer/)
})
