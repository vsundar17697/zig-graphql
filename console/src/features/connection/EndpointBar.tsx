import { useState } from "react"
import { Badge } from "@/components/ui/badge"
import { Button } from "@/components/ui/button"
import { Input } from "@/components/ui/input"
import { useConnection } from "./connection-context"
import { SignIn } from "./SignIn"

/**
 * Endpoint control + live connection status. The status dot is driven by the
 * schema fetch: if introspection succeeds the server is reachable and
 * speaking GraphQL, which is the only readiness the console cares about.
 */
export function EndpointBar() {
  const { endpoint, setEndpoint, identity, setIdentity, schemaState, refreshSchema } = useConnection()
  const [draft, setDraft] = useState(endpoint)
  const [as, setAs] = useState(identity)
  // Signing in or out replaces what the fields hold.
  const [shown, setShown] = useState(identity)
  if (shown !== identity) {
    setShown(identity)
    setAs(identity)
  }
  const reidentified =
    as.adminSecret !== identity.adminSecret || as.role !== identity.role || as.token !== identity.token
  const dirty = draft !== endpoint || reidentified
  const field = (name: "adminSecret" | "role" | "token", label: string, secret: boolean) => (
    <Input
      type={secret ? "password" : "text"}
      value={as[name]}
      onChange={(e) => setAs({ ...as, [name]: e.target.value })}
      placeholder={label}
      aria-label={label}
      autoComplete="off"
      spellCheck={false}
      className="w-36 font-mono text-xs"
    />
  )

  const status =
    schemaState.status === "ready"
      ? { label: "connected", className: "bg-emerald-500" }
      : schemaState.status === "loading"
        ? { label: "connecting", className: "bg-amber-500 animate-pulse" }
        : { label: "unreachable", className: "bg-red-500" }

  return (
    <div className="flex flex-wrap items-center gap-2">
      <span className="relative flex size-2.5" title={status.label}>
        <span className={`absolute inline-flex size-full rounded-full ${status.className}`} />
      </span>
      <Badge variant="outline" className="font-normal text-muted-foreground">
        {status.label}
      </Badge>
      <form
        className="flex flex-wrap items-center gap-2"
        onSubmit={(e) => {
          e.preventDefault()
          if (!dirty) return refreshSchema()
          if (draft !== endpoint) setEndpoint(draft)
          if (reidentified) setIdentity(as)
        }}
      >
        <Input
          value={draft}
          onChange={(e) => setDraft(e.target.value)}
          spellCheck={false}
          className="w-64 font-mono text-xs"
          aria-label="GraphQL endpoint"
        />
        {field("adminSecret", "admin secret", true)}
        {field("role", "role", false)}
        {field("token", "bearer token", true)}
        <Button type="submit" variant="secondary" size="sm">
          {dirty ? "Connect" : "Reload schema"}
        </Button>
      </form>
      <SignIn />
    </div>
  )
}
