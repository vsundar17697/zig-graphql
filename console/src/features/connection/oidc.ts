/**
 * Sign-in at an OpenID Connect provider: authorization code with PKCE, as a
 * public client. The token stays in memory; only what proves the sign-in was
 * ours is kept, in session storage, while the browser is away.
 */

export interface Provider {
  issuer: string
  clientId: string
  scope?: string
}

export interface Session {
  token: string
  /** Who the provider says signed in. */
  name: string
  expiresAt: number
}

export type Store = Pick<Storage, "getItem" | "setItem" | "removeItem">

export const DEFAULT_SCOPE = "openid profile email"

const PENDING = "pg-gql-console.sign-in"

interface Pending {
  issuer: string
  clientId: string
  tokenEndpoint: string
  redirectUri: string
  state: string
  nonce: string
  verifier: string
}

const base64url = (bytes: Uint8Array) =>
  btoa(String.fromCharCode(...bytes))
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replace(/=+$/, "")

const random = () => base64url(crypto.getRandomValues(new Uint8Array(32)))

/** A code or token must not travel in the clear; this machine is the exception. */
function protectedUrl(text: string): URL {
  const url = new URL(text)
  const local = ["localhost", "127.0.0.1", "[::1]"].includes(url.hostname)
  if (url.protocol !== "https:" && !(url.protocol === "http:" && local)) throw new Error(`${text} is not https`)
  return url
}

/** Where to send the browser. */
export async function begin(provider: Provider, redirectUri: string, store: Store, send: typeof fetch = fetch): Promise<string> {
  protectedUrl(provider.issuer)
  const found = await send(`${provider.issuer.replace(/\/$/, "")}/.well-known/openid-configuration`)
  if (!found.ok) throw new Error(`the provider answered ${found.status}`)
  const document = (await found.json()) as { issuer?: string; authorization_endpoint?: string; token_endpoint?: string }
  if (document.issuer !== provider.issuer) throw new Error(`the provider calls its issuer ${document.issuer}`)
  if (!document.authorization_endpoint || !document.token_endpoint) throw new Error("the provider offers no code sign-in")
  const authorize = protectedUrl(document.authorization_endpoint)
  const pending: Pending = {
    issuer: provider.issuer,
    clientId: provider.clientId,
    tokenEndpoint: protectedUrl(document.token_endpoint).href,
    redirectUri,
    state: random(),
    nonce: random(),
    verifier: random(),
  }
  const hashed = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(pending.verifier))
  for (const [name, value] of Object.entries({
    response_type: "code",
    client_id: provider.clientId,
    redirect_uri: redirectUri,
    scope: provider.scope || DEFAULT_SCOPE,
    state: pending.state,
    nonce: pending.nonce,
    code_challenge: base64url(new Uint8Array(hashed)),
    code_challenge_method: "S256",
  }))
    authorize.searchParams.set(name, value)
  store.setItem(PENDING, JSON.stringify(pending))
  return authorize.href
}

/** The session the provider sent the browser back with, or null on any other visit. */
export async function complete(href: string, store: Store, send: typeof fetch = fetch): Promise<Session | null> {
  const answer = new URL(href).searchParams
  if (!answer.has("code") && !answer.has("error")) return null
  const kept = store.getItem(PENDING)
  if (!kept) return null
  // One answer to one question, whatever it says.
  store.removeItem(PENDING)
  const pending = JSON.parse(kept) as Pending
  if (answer.get("state") !== pending.state) throw new Error("the answer's state is not the one sent")
  const refused = answer.get("error")
  if (refused) throw new Error(answer.get("error_description") ?? refused)

  const exchanged = await send(pending.tokenEndpoint, {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      grant_type: "authorization_code",
      code: answer.get("code")!,
      redirect_uri: pending.redirectUri,
      client_id: pending.clientId,
      code_verifier: pending.verifier,
    }).toString(),
  })
  if (!exchanged.ok) throw new Error(`the provider refused the code: ${exchanged.status}`)
  const { id_token: token } = (await exchanged.json()) as { id_token?: string }
  if (!token) throw new Error("the provider sent no ID token")
  // The server checks the signature; these say the token is the one asked for.
  const payload = atob(token.split(".")[1].replaceAll("-", "+").replaceAll("_", "/"))
  const claims = JSON.parse(new TextDecoder().decode(Uint8Array.from(payload, (c) => c.charCodeAt(0)))) as {
    iss?: string
    aud?: string | string[]
    exp: number
    sub: string
    email?: string
    preferred_username?: string
    nonce?: string
  }
  if (claims.iss !== pending.issuer) throw new Error("the token's iss is not the provider")
  if (![claims.aud].flat().includes(pending.clientId)) throw new Error("the token's aud is not this console")
  if (claims.nonce !== pending.nonce) throw new Error("the token's nonce is not the one sent")
  return { token, name: claims.email ?? claims.preferred_username ?? claims.sub, expiresAt: claims.exp * 1000 }
}
