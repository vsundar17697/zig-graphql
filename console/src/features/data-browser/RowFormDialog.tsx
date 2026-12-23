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
import { ErrorNote, Select } from "@/components/page"
import type { InputFieldModel } from "./collection-model"
import { entryOf, fieldValue, type Entry } from "./values"

export interface RowFormSubmit {
  values: Record<string, unknown>
}

/**
 * Insert/edit form generated from introspected input fields. Each field sends
 * its text, null, or (on insert) nothing, so that the column default applies.
 * On edit, only fields the user changed are sent.
 */
export function RowFormDialog({
  open,
  onOpenChange,
  title,
  description,
  fields,
  nullable,
  initialValues,
  submitLabel,
  onSubmit,
}: {
  open: boolean
  onOpenChange: (open: boolean) => void
  title: string
  description?: string
  fields: InputFieldModel[]
  /** Columns that may hold null. */
  nullable: Set<string>
  /** Present when editing: prefills, and diffing decides what to send. */
  initialValues?: Record<string, unknown>
  submitLabel: string
  onSubmit: (submit: RowFormSubmit) => Promise<string | null>
}) {
  const editing = initialValues !== undefined
  const initialEntries = (): Record<string, Entry> =>
    Object.fromEntries(fields.map((f) => [f.name, entryOf(initialValues?.[f.name], editing)]))

  const [draft, setDraft] = useState<Record<string, Entry>>(initialEntries)
  const [error, setError] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)

  // Re-prime when the dialog opens for a different row/collection.
  useEffect(() => {
    if (open) {
      setDraft(initialEntries())
      setError(null)
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open])

  const set = (name: string, entry: Entry) => setDraft((d) => ({ ...d, [name]: entry }))

  const submit = async () => {
    const values: Record<string, unknown> = {}
    try {
      for (const f of fields) {
        const entry = draft[f.name] ?? entryOf(undefined, false)
        const before = entryOf(initialValues?.[f.name], editing)
        const untouched = entry.mode === before.mode && (entry.mode !== "value" || entry.text === before.text)
        if (editing && untouched) continue
        const sent = fieldValue(f, entry)
        if (sent.send) values[f.name] = sent.value
      }
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err))
      return
    }
    if (editing && Object.keys(values).length === 0) {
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
      <DialogContent className="max-h-[90dvh] overflow-y-auto sm:max-w-lg">
        <DialogHeader>
          <DialogTitle>{title}</DialogTitle>
          {description && <DialogDescription>{description}</DialogDescription>}
        </DialogHeader>
        <form
          className="flex flex-col gap-3"
          onSubmit={(e) => {
            e.preventDefault()
            void submit()
          }}
        >
          {fields.map((f) => {
            const entry = draft[f.name] ?? entryOf(undefined, false)
            const id = `field-${f.name}`
            return (
              <div key={f.name} className="space-y-1">
                <label htmlFor={id} className="font-mono text-xs">
                  {f.name}
                  <span className="ml-1.5 text-muted-foreground">
                    {f.scalarType}
                    {f.required ? "!" : ""}
                  </span>
                </label>
                <div className="flex gap-1.5">
                  <Input
                    id={id}
                    value={entry.mode === "value" ? entry.text : ""}
                    placeholder={entry.mode === "value" ? "empty" : entry.mode}
                    onChange={(e) => set(f.name, { mode: "value", text: e.target.value })}
                    spellCheck={false}
                    className="font-mono text-[13px]"
                  />
                  <Select
                    aria-label={`${f.name} sends`}
                    value={entry.mode}
                    onChange={(e) => set(f.name, { ...entry, mode: e.target.value as Entry["mode"] })}
                  >
                    <option value="value">value</option>
                    {nullable.has(f.name) && <option value="null">null</option>}
                    {!editing && <option value="default">default</option>}
                  </Select>
                </div>
              </div>
            )
          })}
          {error && (
<ErrorNote title="Not saved">{error}</ErrorNote>
          )}
          <DialogFooter>
            <Button type="button" variant="outline" onClick={() => onOpenChange(false)} disabled={busy}>
              Cancel
            </Button>
            <Button type="submit" disabled={busy}>
              {busy ? "Saving…" : submitLabel}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  )
}
