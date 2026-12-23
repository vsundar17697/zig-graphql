import { useState } from "react"
import { ChevronLeftIcon } from "lucide-react"
import { Badge } from "@/components/ui/badge"
import { Button } from "@/components/ui/button"
import { Input } from "@/components/ui/input"
import { useConnection } from "@/features/connection/connection-context"
import type { FieldInfo, SchemaModel, TypeInfo } from "@/lib/graphql/introspection"

/**
 * The schema as the caller sees it: root fields, and any type they lead to.
 * Choosing a root field hands a starter document to `onInsert`, so the page
 * around it owns the editor.
 */
export function SchemaExplorer({ onInsert }: { onInsert: (document: string) => void }) {
  const { schema } = useConnection()
  const [openType, setOpenType] = useState<string | null>(null)
  const [search, setSearch] = useState("")
  const selected = openType ? schema.types.get(openType) : null

  if (selected)
    return (
      <div className="h-full overflow-y-auto p-3">
        <TypeDetail type={selected} onBack={() => setOpenType(null)} onOpenType={(name) => schema.types.has(name) && setOpenType(name)} />
      </div>
    )
  const wanted = search.trim().toLowerCase()
  const matching = (fields: FieldInfo[]) => fields.filter((field) => field.name.toLowerCase().includes(wanted))
  return (
    <div className="flex h-full flex-col">
      <div className="p-2">
        <Input type="search" aria-label="Find a field" placeholder="Find a field" value={search} onChange={(event) => setSearch(event.target.value)} />
      </div>
      <div className="min-h-0 flex-1 space-y-4 overflow-y-auto px-3 pb-3">
        <FieldGroup heading="Queries" fields={matching(schema.queryFields)} onOpenType={setOpenType} onInsert={(field) => onInsert(starterQuery(field, schema))} />
        <FieldGroup heading="Mutations" fields={matching(schema.mutationFields)} onOpenType={setOpenType} onInsert={(field) => onInsert(starterMutation(field))} />
      </div>
    </div>
  )
}

function FieldGroup({
  heading,
  fields,
  onOpenType,
  onInsert,
}: {
  heading: string
  fields: FieldInfo[]
  onOpenType: (name: string) => void
  onInsert: (field: FieldInfo) => void
}) {
  return (
    <section>
      <h2 className="mb-1 text-xs font-medium text-muted-foreground">{heading}</h2>
      {fields.length === 0 && <p className="text-xs text-muted-foreground">None</p>}
      <ul>
        {fields.map((f) => (
          <li key={f.name} className="flex min-h-6 items-center gap-2 font-mono text-xs">
            <button type="button" className={`truncate ${link}`} title={`Start a document with ${f.name}`} onClick={() => onInsert(f)}>
              {f.name}
            </button>
            <button type="button" className={`ml-auto max-w-[45%] shrink-0 truncate text-muted-foreground ${link}`} title={`Show the type ${f.type.display}`} onClick={() => onOpenType(f.type.baseType)}>
              {f.type.display}
            </button>
          </li>
        ))}
      </ul>
    </section>
  )
}

const link = "rounded py-1 outline-none hover:text-primary hover:underline focus-visible:ring-3 focus-visible:ring-ring/50"

function TypeDetail({
  type,
  onBack,
  onOpenType,
}: {
  type: TypeInfo
  onBack: () => void
  onOpenType: (name: string) => void
}) {
  return (
    <div className="space-y-3">
      <div className="flex items-center gap-2">
        <Button variant="ghost" size="icon-sm" onClick={onBack} aria-label="Back to the root fields">
          <ChevronLeftIcon />
        </Button>
        <span className="min-w-0 truncate font-mono text-[13px] font-semibold">{type.name}</span>
        <Badge variant="secondary">
          {type.kind.toLowerCase().replace("_", " ")}
        </Badge>
      </div>
      {type.description && <p className="text-xs text-muted-foreground">{type.description}</p>}

      {type.fields.length > 0 && (
        <MemberList label="Fields" members={type.fields} onOpenType={onOpenType} />
      )}
      {type.inputFields.length > 0 && (
        <MemberList label="Input fields" members={type.inputFields} onOpenType={onOpenType} />
      )}
      {type.enumValues.length > 0 && (
        <section>
          <h3 className="mb-1 text-xs font-medium text-muted-foreground">
            Values
          </h3>
          <ul className="space-y-0.5 font-mono text-xs">
            {type.enumValues.map((v) => (
              <li key={v}>{v}</li>
            ))}
          </ul>
        </section>
      )}
    </div>
  )
}

function MemberList({
  label,
  members,
  onOpenType,
}: {
  label: string
  members: { name: string; type: { display: string; baseType: string } }[]
  onOpenType: (name: string) => void
}) {
  return (
    <section>
      <h3 className="mb-1 text-xs font-medium text-muted-foreground">
        {label}
      </h3>
      <ul className="space-y-0.5">
        {members.map((m) => (
          <li key={m.name} className="flex items-baseline gap-1.5 font-mono text-xs">
            <span>{m.name}:</span>
            <button
              type="button"
              className={`text-muted-foreground ${link}`}
              onClick={() => onOpenType(m.type.baseType)}
            >
              {m.type.display}
            </button>
          </li>
        ))}
      </ul>
    </section>
  )
}

/** A runnable starter for a root query field: scalar fields of the result
 * type, so the inserted document executes as-is. */
function starterQuery(field: FieldInfo, schema: SchemaModel): string {
  const resultType = schema.types.get(field.type.baseType)
  const scalarish = (resultType?.fields ?? [])
    .filter((f) => f.type.baseKind === "SCALAR" || f.type.baseKind === "ENUM")
    .slice(0, 6)
  const body = scalarish.length > 0 ? scalarish.map((f) => `    ${f.name}`).join("\n") : "    __typename"
  return `{\n  ${field.name} {\n${body}\n  }\n}`
}

/** Mutations need arguments the console can't guess; insert a shape with the
 * argument list spelled out for the user to fill in. */
function starterMutation(field: FieldInfo): string {
  const args = field.args.map((a) => `${a.name}: ___`).join(", ")
  const argSuffix = args.length > 0 ? `(${args})` : ""
  return `mutation {\n  ${field.name}${argSuffix} {\n    __typename\n  }\n}`
}
