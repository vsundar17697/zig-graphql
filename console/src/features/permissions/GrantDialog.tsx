import { useId, useState, type ReactNode } from "react"
import { ErrorNote, Field } from "@/components/page"
import { Button } from "@/components/ui/button"
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from "@/components/ui/dialog"
import { Input } from "@/components/ui/input"
import { useConnection } from "@/features/connection/connection-context"
import { useProject } from "@/features/project/project-context"
import { messageOf } from "@/lib/utils"
import { otherSettings, parseRule, ruleText, withGrant, type Grant } from "./policy"

/** Edits what one role may do with one table, in the draft. */
export function GrantDialog({
  role,
  grant,
  onClose,
  onSave,
}: {
  role: string
  grant: Grant
  onClose: () => void
  onSave: (metadata: string) => void
}) {
  const { schema } = useConnection()
  const { draft } = useProject()
  const table = grant.collection
  const served = (schema.types.get(table)?.fields ?? []).filter((field) => ["SCALAR", "ENUM"].includes(field.type.baseKind)).map((field) => field.name)
  const writable = (schema.types.get(`${table}_insert_input`)?.inputFields ?? [])
    .filter((field) => ["SCALAR", "ENUM"].includes(field.type.baseKind))
    .map((field) => field.name)
  // What the grant names stays on the list, though this caller cannot see it.
  const all = (seen: string[], held?: string[] | null) => [...new Set([...seen, ...(held ?? [])])]

  const [read, setRead] = useState(grant.columns)
  const [predicate, setPredicate] = useState(ruleText(grant.predicate))
  const [aggregates, setAggregates] = useState(Boolean(grant.allow_aggregates))
  const [limit, setLimit] = useState(grant.limit ? String(grant.limit) : "")
  const [insert, setInsert] = useState(grant.insert_columns ?? null)
  const [insertRule, setInsertRule] = useState(ruleText(grant.insert_predicate))
  const [update, setUpdate] = useState(grant.update_columns ?? null)
  const [updateFilter, setUpdateFilter] = useState(ruleText(grant.update_filter))
  const [updateRule, setUpdateRule] = useState(ruleText(grant.update_predicate))
  const [remove, setRemove] = useState(Boolean(grant.allow_delete))
  const [deleteFilter, setDeleteFilter] = useState(ruleText(grant.delete_filter))
  const [error, setError] = useState<string | null>(null)
  const others = otherSettings(grant)

  const save = () => {
    try {
      const next: Grant = { ...grant, columns: read }
      const put = (name: string, value: unknown) => {
        if (value === undefined) delete next[name]
        else next[name] = value
      }
      const rows = limit.trim() ? Number(limit) : undefined
      if (rows !== undefined && !(Number.isInteger(rows) && rows > 0)) throw new Error("The most rows in one answer must be a whole number above 0")
      put("predicate", parseRule("The rule for reading", predicate) ?? (grant.predicate === undefined ? undefined : {}))
      put("allow_aggregates", aggregates || (grant.allow_aggregates === undefined ? undefined : false))
      put("limit", rows)
      put("insert_columns", insert ?? undefined)
      put("insert_predicate", insert ? parseRule("The rule for inserting", insertRule) : undefined)
      put("update_columns", update ?? undefined)
      put("update_filter", update ? parseRule("The rows it may update", updateFilter) : undefined)
      put("update_predicate", update ? parseRule("The rule for updating", updateRule) : undefined)
      put("allow_delete", remove || (grant.allow_delete === undefined ? undefined : false))
      put("delete_filter", remove ? parseRule("The rows it may delete", deleteFilter) : undefined)
      onSave(withGrant(draft, role, next))
    } catch (err) {
      setError(messageOf(err))
    }
  }

  return (
    <Dialog open onOpenChange={(open) => !open && onClose()}>
      <DialogContent className="max-h-[90dvh] overflow-y-auto sm:max-w-2xl">
        <DialogHeader>
          <DialogTitle>
            <span className="font-mono">{role}</span> on <span className="font-mono">{table}</span>
          </DialogTitle>
          <DialogDescription>
            Rules are JSON, such as <code>{'{"owner_id": {"_eq": {"session": "x-hasura-user-id"}}}'}</code>. Nothing changes until you activate the draft.
          </DialogDescription>
        </DialogHeader>
        <form
          className="flex flex-col gap-5"
          onSubmit={(event) => {
            event.preventDefault()
            save()
          }}
        >
          <Section title="Read" on={read.length > 0} onToggle={(on) => setRead(on ? all(served) : [])}>
            <Columns names={all(served, grant.columns)} chosen={read} onChange={setRead} />
            <Rule label="Only rows that match" empty="Every row" value={predicate} onChange={setPredicate} />
            <div className="flex flex-wrap items-end gap-4">
              <Field label="Most rows in one answer" className="w-44">
                {(id) => <Input id={id} inputMode="numeric" placeholder="the server's limit" value={limit} onChange={(event) => setLimit(event.target.value)} />}
              </Field>
              <Check label="May count and sum" checked={aggregates} onChange={setAggregates} />
            </div>
          </Section>
          <Section title="Insert" on={insert !== null} onToggle={(on) => setInsert(on ? all(writable) : null)}>
            <Columns names={all(writable, grant.insert_columns)} chosen={insert ?? []} onChange={setInsert} />
            <Rule label="New rows must also match" empty="Nothing more than the rule for reading" value={insertRule} onChange={setInsertRule} />
          </Section>
          <Section title="Update" on={update !== null} onToggle={(on) => setUpdate(on ? all(writable) : null)}>
            <Columns names={all(writable, grant.update_columns)} chosen={update ?? []} onChange={setUpdate} />
            <Rule label="Only rows that match" empty="The rows it may read" value={updateFilter} onChange={setUpdateFilter} />
            <Rule label="Rows must also match afterwards" empty="Nothing more" value={updateRule} onChange={setUpdateRule} />
          </Section>
          <Section title="Delete" on={remove} onToggle={setRemove}>
            <Rule label="Only rows that match" empty="The rows it may read" value={deleteFilter} onChange={setDeleteFilter} />
          </Section>
          {others.length > 0 && (
            <p className="text-xs text-muted-foreground">
              Also set, and kept as they are: <code>{others.join(", ")}</code>. Edit them under Metadata JSON.
            </p>
          )}
          {error && <ErrorNote title="Not saved">{error}</ErrorNote>}
          <DialogFooter>
            <Button type="button" variant="outline" onClick={onClose}>
              Cancel
            </Button>
            <Button type="submit">Save to draft</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  )
}

function Section({ title, on, onToggle, children }: { title: string; on: boolean; onToggle: (on: boolean) => void; children: ReactNode }) {
  return (
    <fieldset className="flex flex-col gap-3 rounded-lg border p-3">
      <legend className="px-1">
        <Check label={title} checked={on} onChange={onToggle} strong />
      </legend>
      {on ? children : <p className="text-muted-foreground">Not allowed</p>}
    </fieldset>
  )
}

function Check({ label, checked, onChange, strong, mono }: { label: string; checked: boolean; onChange: (on: boolean) => void; strong?: boolean; mono?: boolean }) {
  return (
    <label className={`flex min-h-6 items-center gap-2 ${strong ? "font-medium" : ""} ${mono ? "font-mono text-[13px]" : ""}`}>
      <input type="checkbox" className="size-4 accent-primary" checked={checked} onChange={(event) => onChange(event.target.checked)} />
      {label}
    </label>
  )
}

function Columns({ names, chosen, onChange }: { names: string[]; chosen: string[]; onChange: (names: string[]) => void }) {
  return (
    <div role="group" aria-label="Columns" className="flex flex-wrap gap-x-4 gap-y-1">
      {names.map((name) => (
        <Check
          key={name}
          mono
          label={name}
          checked={chosen.includes(name)}
          onChange={(on) => onChange(on ? names.filter((each) => each === name || chosen.includes(each)) : chosen.filter((each) => each !== name))}
        />
      ))}
    </div>
  )
}

function Rule({ label, empty, value, onChange }: { label: string; empty: string; value: string; onChange: (value: string) => void }) {
  const id = useId()
  return (
    <div className="flex flex-col gap-1.5">
      <label htmlFor={id} className="text-xs font-medium">
        {label}
      </label>
      <textarea
        id={id}
        value={value}
        placeholder={`${empty} (leave empty)`}
        spellCheck={false}
        onChange={(event) => onChange(event.target.value)}
        className="field-sizing-content max-h-56 min-h-9 w-full rounded-lg border border-input bg-background px-2.5 py-2 font-mono text-[13px] outline-none placeholder:font-sans placeholder:text-muted-foreground focus-visible:border-ring focus-visible:ring-3 focus-visible:ring-ring/50"
      />
    </div>
  )
}
