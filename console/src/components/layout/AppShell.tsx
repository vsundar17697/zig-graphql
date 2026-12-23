import { useEffect, useState, type ReactNode } from "react"
import { ActivityIcon, BracesIcon, DatabaseIcon, KeyRoundIcon, LogOutIcon, MenuIcon, MonitorIcon, MoonIcon, RouteIcon, SunIcon, TerminalIcon, XIcon, ZapIcon } from "lucide-react"
import { toast } from "sonner"
import { Select } from "@/components/page"
import { Button } from "@/components/ui/button"
import { useConnection, useConnections } from "@/features/connection/connection-context"
import { useProject } from "@/features/project/project-context"
import { href, useRoute } from "@/lib/route"
import { useTheme, type Theme } from "@/lib/theme"
import { cn, messageOf } from "@/lib/utils"
import { Logo } from "./Logo"

const pages = [
  { name: "overview", label: "Overview", icon: ActivityIcon },
  { name: "explorer", label: "GraphQL", icon: BracesIcon },
  { name: "data", label: "Data", icon: DatabaseIcon },
  { name: "sql", label: "SQL", icon: TerminalIcon },
  { name: "permissions", label: "Permissions", icon: KeyRoundIcon },
  { name: "rest", label: "REST", icon: RouteIcon },
  { name: "events", label: "Events", icon: ZapIcon },
] as const

const themes: Record<Theme, { next: Theme; label: string; icon: typeof SunIcon }> = {
  system: { next: "light", label: "Theme: as the system", icon: MonitorIcon },
  light: { next: "dark", label: "Theme: light", icon: SunIcon },
  dark: { next: "system", label: "Theme: dark", icon: MoonIcon },
}

/** The frame of every page: where one can go, which server this is, and as whom. */
export function AppShell({ children }: { children: ReactNode }) {
  const { page } = useRoute()
  const [open, setOpen] = useState(false)
  const { changed } = useProject()
  const { theme, setTheme } = useTheme()
  const shown = themes[theme]

  useEffect(() => setOpen(false), [page])
  useEffect(() => {
    if (!open) return
    const close = (event: KeyboardEvent) => event.key === "Escape" && setOpen(false)
    window.addEventListener("keydown", close)
    return () => window.removeEventListener("keydown", close)
  }, [open])

  return (
    <div className="flex h-full flex-col md:flex-row">
      <a
        href="#content"
        onClick={(event) => {
          event.preventDefault()
          document.getElementById("content")?.focus()
        }}
        className="sr-only z-50 rounded bg-primary px-3 py-1.5 text-primary-foreground focus:not-sr-only focus:absolute focus:top-2 focus:left-2"
      >
        Skip to the page
      </a>
      <header className="flex h-12 shrink-0 items-center justify-between border-b bg-sidebar px-4 md:hidden">
        <Logo />
        <Button variant="ghost" size="icon" aria-label={open ? "Close menu" : "Open menu"} aria-expanded={open} aria-controls="menu" onClick={() => setOpen(!open)}>
          {open ? <XIcon /> : <MenuIcon />}
        </Button>
      </header>
      <aside
        id="menu"
        aria-label="Console"
        className={cn("shrink-0 flex-col gap-4 border-b bg-sidebar p-3 md:flex md:w-52 md:border-r md:border-b-0", open ? "flex" : "hidden")}
      >
        <div className="hidden px-2 pt-1 md:block">
          <Logo />
        </div>
        <nav aria-label="Pages">
          <ul className="flex flex-col gap-0.5">
            {pages.map(({ name, label, icon: Icon }) => (
              <li key={name}>
                <a
                  onClick={() => setOpen(false)}
                href={href(name)}
                  aria-current={page === name ? "page" : undefined}
                  className={cn(
                    "flex h-8 items-center gap-2.5 rounded-md px-2 text-muted-foreground outline-none hover:bg-accent/60 hover:text-foreground focus-visible:ring-3 focus-visible:ring-ring/50",
                    page === name && "bg-accent font-medium text-foreground",
                  )}
                >
                  <Icon className="size-4" aria-hidden="true" />
                  {label}
                  {name === "permissions" && changed && (
                    <span className="ml-auto size-2 rounded-full bg-warning">
                      <span className="sr-only">, a draft is waiting</span>
                    </span>
                  )}
                </a>
              </li>
            ))}
          </ul>
        </nav>
        <div className="mt-auto flex flex-col gap-3 border-t pt-3">
          <Who />
          <div className="flex items-center justify-between">
            <Disconnect />
            <Button variant="ghost" size="icon-sm" aria-label={shown.label} title={shown.label} onClick={() => setTheme(shown.next)}>
              <shown.icon />
            </Button>
          </div>
        </div>
      </aside>
      <main id="content" tabIndex={-1} className="min-h-0 min-w-0 flex-1 outline-none">
        {children}
      </main>
    </div>
  )
}

/** The server, and the role requests are made as. */
function Who() {
  const { endpoint, management, identity } = useConnection()
  const { connect } = useConnections()
  const { state } = useProject()
  const roles =
    state.status === "ready" ? [...(state.metadata.roles ?? []), ...(state.metadata.inherited_roles ?? [])].map((role) => role.name) : []

  const actAs = (role: string) =>
    connect({ endpoint, management }, { ...identity, role }).catch((err) => toast.error(`${role || "The administrator"} was refused: ${messageOf(err)}`))

  return (
    <div className="flex flex-col gap-2 px-2 text-xs">
      <div className="min-w-0">
        <p className="truncate font-medium" title={endpoint}>
          {new URL(endpoint).host}
        </p>
        <p className="truncate text-muted-foreground">
          {identity.name ?? (identity.token ? "by token" : identity.adminSecret ? "by admin secret" : "without credentials")}
        </p>
      </div>
      {(roles.length > 0 || identity.role) && (
        <label className="flex flex-col gap-1">
          <span className="text-muted-foreground">Requests run as</span>
          <Select value={identity.role} onChange={(event) => void actAs(event.target.value)} className="h-7 w-full text-xs">
            <option value="">{identity.token ? "the token's role" : "administrator"}</option>
            {[...new Set([...roles, ...(identity.role ? [identity.role] : [])])].map((name) => (
              <option key={name} value={name}>
                {name}
              </option>
            ))}
          </Select>
        </label>
      )}
    </div>
  )
}

function Disconnect() {
  const { disconnect } = useConnections()
  const { changed } = useProject()
  return (
    <Button
      variant="ghost"
      size="sm"
      onClick={() => {
        if (!changed || window.confirm("Your draft of the metadata is not active. Leave it behind?")) disconnect()
      }}
    >
      <LogOutIcon /> Disconnect
    </Button>
  )
}
