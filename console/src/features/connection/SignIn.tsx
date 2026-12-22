import { useEffect, useRef, useState } from "react"
import { toast } from "sonner"
import { Button } from "@/components/ui/button"
import { Input } from "@/components/ui/input"
import { anonymous } from "@/lib/graphql/identity"
import { useConnection } from "./connection-context"
import { begin, complete, DEFAULT_SCOPE, type Provider, type Session } from "./oidc"

const STORAGE_KEY = "pg-gql-console.provider"

// A deployment may name its provider when it builds the console.
const built = {
  issuer: (import.meta.env.VITE_OIDC_ISSUER as string | undefined) ?? "",
  clientId: (import.meta.env.VITE_OIDC_CLIENT_ID as string | undefined) ?? "",
  scope: (import.meta.env.VITE_OIDC_SCOPE as string | undefined) ?? DEFAULT_SCOPE,
}

const remembered = (): Provider => {
  try {
    return { ...built, ...(JSON.parse(localStorage.getItem(STORAGE_KEY) ?? "{}") as Partial<Provider>) }
  } catch {
    return built
  }
}

const said = (err: unknown) => (err instanceof Error ? err.message : String(err))

/** Sign in at an identity provider; its token then goes with every request. */
export function SignIn() {
  const { identity, setIdentity } = useConnection()
  const [provider, setProvider] = useState(remembered)
  const [asking, setAsking] = useState(false)
  const [session, setSession] = useState<Session | null>(null)
  const signedIn = session && identity.token === session.token ? session : null
  const returned = useRef(false)

  useEffect(() => {
    // The code in the address is good once.
    if (returned.current) return
    returned.current = true
    const href = window.location.href
    complete(href, sessionStorage)
      .then((found) => {
        if (!found) return
        setSession(found)
        setIdentity({ ...anonymous, token: found.token })
      })
      .catch((err) => toast.error(`Sign-in failed: ${said(err)}`))
    const query = new URL(href).searchParams
    if (query.has("state")) window.history.replaceState(null, "", window.location.pathname)
  }, [setIdentity])

  useEffect(() => {
    if (!signedIn) return
    const timer = setTimeout(
      () => {
        setIdentity(anonymous)
        toast.info("The sign-in expired")
      },
      Math.max(0, signedIn.expiresAt - Date.now()),
    )
    return () => clearTimeout(timer)
  }, [signedIn, setIdentity])

  const go = () => {
    localStorage.setItem(STORAGE_KEY, JSON.stringify(provider))
    begin(provider, window.location.origin + window.location.pathname, sessionStorage)
      .then((url) => window.location.assign(url))
      .catch((err) => toast.error(`Sign-in failed: ${said(err)}`))
  }

  if (signedIn)
    return (
      <span className="flex items-center gap-2 text-xs text-muted-foreground">
        {signedIn.name}
        <Button type="button" variant="ghost" size="sm" onClick={() => setIdentity(anonymous)}>
          Sign out
        </Button>
      </span>
    )

  const field = (name: keyof Provider, label: string, width: string) => (
    <Input
      value={provider[name] ?? ""}
      onChange={(event) => setProvider({ ...provider, [name]: event.target.value })}
      placeholder={label}
      aria-label={label}
      spellCheck={false}
      className={`${width} font-mono text-xs`}
    />
  )

  return (
    <form
      className="flex flex-wrap items-center gap-2"
      onSubmit={(event) => {
        event.preventDefault()
        if (!asking && !(built.issuer && built.clientId)) return setAsking(true)
        go()
      }}
    >
      {asking && (
        <>
          {field("issuer", "issuer URL", "w-64")}
          {field("clientId", "client ID", "w-40")}
          {field("scope", "scopes", "w-56")}
        </>
      )}
      <Button type="submit" variant="outline" size="sm" disabled={asking && !(provider.issuer && provider.clientId)}>
        {asking ? "Continue" : "Sign in"}
      </Button>
    </form>
  )
}
