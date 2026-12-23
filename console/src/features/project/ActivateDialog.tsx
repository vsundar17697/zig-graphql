import { useEffect, useState } from "react"
import { toast } from "sonner"
import { ErrorNote } from "@/components/page"
import { Button } from "@/components/ui/button"
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from "@/components/ui/dialog"
import { useConnection } from "@/features/connection/connection-context"
import { consequence } from "@/lib/management"
import { messageOf } from "@/lib/utils"
import { useProject } from "./project-context"

type Checked = { status: "checking" } | { status: "refused"; why: string } | { status: "allowed"; what: string }

/** Says what a change would do, as the server sees it, and makes it on a yes. */
export function ActivateDialog({
  body,
  what,
  onClose,
  onDone,
}: {
  /** The activation request, or null while there is none to ask about. */
  body: string | null
  /** The change in a few words. */
  what: string
  onClose: () => void
  onDone?: () => void
}) {
  const { call, reload } = useProject()
  const { refreshSchema } = useConnection()
  const [checked, setChecked] = useState<Checked>({ status: "checking" })
  const [busy, setBusy] = useState(false)

  useEffect(() => {
    if (body === null) return
    let over = false
    setChecked({ status: "checking" })
    call("/revision/check", body)
      .then((answer) => !over && setChecked({ status: "allowed", what: consequence(answer) }))
      .catch((err) => !over && setChecked({ status: "refused", why: explain(messageOf(err)) }))
    return () => {
      over = true
    }
  }, [body, call])

  const activate = async () => {
    setBusy(true)
    try {
      await call("/revision", body!)
      await reload()
      await refreshSchema()
      toast.success("The change is active")
      onDone?.()
      onClose()
    } catch (err) {
      setChecked({ status: "refused", why: explain(messageOf(err)) })
    }
    setBusy(false)
  }

  return (
    <Dialog open={body !== null} onOpenChange={(open) => !open && !busy && onClose()}>
      <DialogContent className="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>{what}</DialogTitle>
          <DialogDescription>It takes effect at once, for everybody the server answers.</DialogDescription>
        </DialogHeader>
        {checked.status === "refused" ? (
          <ErrorNote title="The server refuses it">{checked.why}</ErrorNote>
        ) : (
          <p role="status">{checked.status === "checking" ? "Asking the server what it would change…" : checked.what}</p>
        )}
        <DialogFooter>
          <Button variant="outline" onClick={onClose} disabled={busy}>
            Cancel
          </Button>
          <Button onClick={() => void activate()} disabled={busy || checked.status !== "allowed"}>
            {busy ? "Activating…" : "Activate"}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  )
}

const explain = (why: string) =>
  why.includes("RevisionConflict") ? "Another change was activated since this page read the metadata. Copy what you need from your draft, then discard it to read the new metadata." : why
