import { useEffect, useState } from "react"
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog"
import { Button } from "@/components/ui/button"
import { Input } from "@/components/ui/input"
import { coerceScalar, type InputFieldModel } from "./collection-model"

export interface RowFormSubmit {
  values: Record<string, unknown>
}

/**
 * Insert/edit form generated from introspected input fields. Values are
 * edited as text and coerced per scalar type on submit; coercion errors
 * surface inline instead of sending a doomed mutation. On edit, only fields
 * the user actually changed are included (so an untouched column is not
 * rewritten — matters once permissions land).
 */
export function RowFormDialog({
  open,
  onOpenChange,
  title,
  description,
  fields,
  initialValues,
  submitLabel,
  onSubmit,
}: {
  open: boolean
  onOpenChange: (open: boolean) => void
  title: string
  description?: string
  fields: InputFieldModel[]
  /** Present when editing: prefills, and diffing decides what to send. */
  initialValues?: Record<string, unknown>
  submitLabel: string
  onSubmit: (submit: RowFormSubmit) => Promise<string | null>
}) {
  const toText = (v: unknown) => (v === null || v === undefined ? "" : String(v))
  const initialText = () =>
    Object.fromEntries(fields.map((f) => [f.name, toText(initialValues?.[f.name])]))

  const [draft, setDraft] = useState<Record<string, string>>(initialText)
  const [error, setError] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)

  // Re-prime when the dialog opens for a different row/collection.
  useEffect(() => {
    if (open) {
      setDraft(initialText())
      setError(null)
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open])

  const submit = async () => {
    const values: Record<string, unknown> = {}
    try {
      for (const f of fields) {
        const text = draft[f.name] ?? ""
        const untouched = initialValues !== undefined && text === toText(initialValues[f.name])
        if (untouched) continue
        // On insert, skip empty optional fields entirely (let defaults apply).
        if (initialValues === undefined && text.trim() === "" && !f.required) continue
        values[f.name] = coerceScalar(f, text)
      }
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err))
      return
    }
    if (initialValues !== undefined && Object.keys(values).length === 0) {
      setError("nothing changed")
      return
    }

    setBusy(true)
    setError(null)
    const failure = await onSubmit({ values })
    setBusy(false)
    if (failure) setError(failure)
    else onOpenChange(false)
  }

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="max-w-md">
        <DialogHeader>
          <DialogTitle>{title}</DialogTitle>
          {description && <DialogDescription>{description}</DialogDescription>}
        </DialogHeader>
        <form
          className="space-y-3"
          onSubmit={(e) => {
            e.preventDefault()
            void submit()
          }}
        >
          {fields.map((f) => (
            <label key={f.name} className="block space-y-1">
              <span className="font-mono text-xs">
                {f.name}
                <span className="ml-1.5 text-muted-foreground">
                  {f.scalarType}
                  {f.required ? "!" : ""}
                </span>
              </span>
              <Input
                value={draft[f.name] ?? ""}
                onChange={(e) => setDraft((d) => ({ ...d, [f.name]: e.target.value }))}
                spellCheck={false}
                className="font-mono text-xs"
              />
            </label>
          ))}
          {error && (
            <p role="alert" className="text-xs text-destructive">
              {error}
            </p>
          )}
          <DialogFooter>
            <Button type="submit" size="sm" disabled={busy}>
              {busy ? "Saving…" : submitLabel}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  )
}
