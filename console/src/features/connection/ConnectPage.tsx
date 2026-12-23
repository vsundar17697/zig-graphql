import { useEffect, useRef, useState } from "react"
import { Button } from "@/components/ui/button"
import { Input } from "@/components/ui/input"
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs"
import { ErrorNote, Field } from "@/components/page"
import { Logo } from "@/components/layout/Logo"
import { anonymous, type Identity } from "@/lib/graphql/identity"
import { messageOf } from "@/lib/utils"
import { problemWith } from "./addresses"
import { rememberAddresses, useConnections } from "./connection-context"
import { begin, complete } from "./oidc"
import { isBuiltIn, rememberedProvider, rememberProvider } from "./provider"

type Way = "secret" | "token" | "sign-in"

/** The first thing anybody sees: which server, and as whom. */
export function ConnectPage() {
  const { addresses, connect } = useConnections()
  const [to, setTo] = useState(addresses)
  const [way, setWay] = useState<Way>(isBuiltIn ? "sign-in" : "secret")
  const [secret, setSecret] = useState("")
  const [token, setToken] = useState("")
  const [provider, setProvider] = useState(rememberedProvider)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState<string | null>(null)

  const attempt = async (work: () => Promise<void>) => {
    setBusy(true)
    setError(null)
    try {
      await work()
    } catch (err) {
      setError(messageOf(err))
      setBusy(false)
    }
  }

  // Back from the identity provider: the code in the address is good once.
  const returned = useRef(false)
  useEffect(() => {
    if (returned.current) return
    returned.current = true
    const here = window.location.href
    if (!new URL(here).searchParams.has("state")) return
    window.history.replaceState(null, "", window.location.pathname)
    setWay("sign-in")
    void attempt(async () => {
      const found = await complete(here, sessionStorage)
      if (!found) return setBusy(false)
      await connect(addresses, { ...anonymous, token: found.token, name: found.name, expiresAt: found.expiresAt })
    })
  }, [addresses, connect])

  const submit = () =>
    attempt(async () => {
      const problem = problemWith(to)
      if (problem) throw new Error(problem)
      if (way === "sign-in") {
        rememberProvider(provider)
        rememberAddresses(to)
        window.location.assign(await begin(provider, window.location.origin + window.location.pathname, sessionStorage))
        return
      }
      const identity: Identity = way === "secret" ? { ...anonymous, adminSecret: secret } : { ...anonymous, token: token.trim() }
      await connect(to, identity)
    })

  const ready = way === "secret" || (way === "token" ? token.trim() !== "" : Boolean(provider.issuer && provider.clientId))

  return (
    <main className="flex min-h-full items-center justify-center bg-sidebar p-4">
      <form
        className="flex w-full max-w-md flex-col gap-5 rounded-xl border bg-card p-6 shadow-sm"
        onSubmit={(event) => {
          event.preventDefault()
          void submit()
        }}
      >
        <div className="flex flex-col gap-3">
          <Logo />
          <div>
            <h1 className="text-lg font-semibold tracking-tight">Connect to a server</h1>
            <p className="text-muted-foreground">Credentials stay in this tab and are gone when you reload it.</p>
          </div>
        </div>

        <Field label="GraphQL URL">
          {(id) => (
            <Input id={id} type="url" required spellCheck={false} value={to.endpoint} onChange={(e) => setTo({ ...to, endpoint: e.target.value })} />
          )}
        </Field>
        <Field label="Management URL" hint="For permissions, REST, events and health.">
          {(id) => (
            <Input id={id} type="url" required spellCheck={false} value={to.management} onChange={(e) => setTo({ ...to, management: e.target.value })} />
          )}
        </Field>

        <Tabs value={way} onValueChange={(next) => setWay(next as Way)} className="gap-4">
          <TabsList className="w-full" aria-label="How to sign in">
            <TabsTrigger value="secret">Admin secret</TabsTrigger>
            <TabsTrigger value="token">Token</TabsTrigger>
            <TabsTrigger value="sign-in">Sign in</TabsTrigger>
          </TabsList>
          <TabsContent value="secret">
            <Field label="Admin secret" hint="Leave it empty for a server that has none.">
              {(id) => <Input id={id} type="password" autoComplete="off" value={secret} onChange={(e) => setSecret(e.target.value)} />}
            </Field>
          </TabsContent>
          <TabsContent value="token">
            <Field label="Bearer token" hint="Sent as it is. The server decides what it may do.">
              {(id) => <Input id={id} type="password" autoComplete="off" value={token} onChange={(e) => setToken(e.target.value)} />}
            </Field>
          </TabsContent>
          <TabsContent value="sign-in" className="flex flex-col gap-4">
            {isBuiltIn ? (
              <p className="text-muted-foreground">You sign in at {new URL(provider.issuer).host} and come back here.</p>
            ) : (
              <>
                <Field label="Issuer URL" hint="Your OpenID Connect provider.">
                  {(id) => (
                    <Input id={id} type="url" spellCheck={false} value={provider.issuer} onChange={(e) => setProvider({ ...provider, issuer: e.target.value })} />
                  )}
                </Field>
                <div className="grid grid-cols-2 gap-3">
                  <Field label="Client ID">
                    {(id) => <Input id={id} spellCheck={false} value={provider.clientId} onChange={(e) => setProvider({ ...provider, clientId: e.target.value })} />}
                  </Field>
                  <Field label="Scopes">
                    {(id) => <Input id={id} spellCheck={false} value={provider.scope} onChange={(e) => setProvider({ ...provider, scope: e.target.value })} />}
                  </Field>
                </div>
              </>
            )}
          </TabsContent>
        </Tabs>

        {error && <ErrorNote title="Not connected">{error}</ErrorNote>}
        <Button type="submit" size="lg" disabled={busy || !ready}>
          {busy ? "Connecting…" : way === "sign-in" ? "Continue to sign-in" : "Connect"}
        </Button>
      </form>
    </main>
  )
}
