import { useId, type ComponentProps, type ReactNode } from "react"
import { CircleAlertIcon } from "lucide-react"
import { cn } from "@/lib/utils"

/** The bar at the top of every page: what it is, and what can be done with it. */
export function PageHeader({ title, note, children }: { title: string; note?: ReactNode; children?: ReactNode }) {
  return (
    <header className="flex min-h-12 shrink-0 flex-wrap items-center gap-x-3 gap-y-2 border-b px-4 py-2">
      <h1 className="text-[15px] font-semibold tracking-tight">{title}</h1>
      {note && <div className="text-xs text-muted-foreground">{note}</div>}
      {children && <div className="ml-auto flex flex-wrap items-center gap-2">{children}</div>}
    </header>
  )
}

/** What a page says where there is nothing to show. */
export function Empty({ title, children }: { title: string; children?: ReactNode }) {
  return (
    <div className="mx-auto flex max-w-md flex-col items-center gap-2 px-6 py-16 text-center">
      <p className="font-medium">{title}</p>
      {children && <div className="text-muted-foreground">{children}</div>}
    </div>
  )
}

export function ErrorNote({ title, children, className }: { title: string; children: ReactNode; className?: string }) {
  return (
    <div role="alert" className={cn("flex gap-2.5 rounded-lg border border-destructive/30 bg-destructive/5 p-3", className)}>
      <CircleAlertIcon className="mt-0.5 size-4 shrink-0 text-destructive" />
      <div className="min-w-0">
        <p className="font-medium">{title}</p>
        <div className="break-words whitespace-pre-wrap text-muted-foreground">{children}</div>
      </div>
    </div>
  )
}

/** One labelled control. The control is given its `id`. */
export function Field({
  label,
  hint,
  className,
  children,
}: {
  label: ReactNode
  hint?: ReactNode
  className?: string
  children: (id: string) => ReactNode
}) {
  const id = useId()
  return (
    <div className={cn("flex min-w-0 flex-col gap-1.5", className)}>
      <label htmlFor={id} className="text-xs font-medium">
        {label}
      </label>
      {children(id)}
      {hint && <p className="text-xs text-muted-foreground">{hint}</p>}
    </div>
  )
}

export function Select({ className, ...props }: ComponentProps<"select">) {
  return (
    <select
      className={cn(
        "h-8 rounded-lg border border-input bg-background px-2 text-sm outline-none focus-visible:border-ring focus-visible:ring-3 focus-visible:ring-ring/50 disabled:opacity-50",
        className,
      )}
      {...props}
    />
  )
}
