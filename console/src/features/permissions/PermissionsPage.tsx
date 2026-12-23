import { lazy, Suspense, useMemo, useState } from "react"
import { PlusIcon } from "lucide-react"
import { toast } from "sonner"
import { Empty, ErrorNote, PageHeader, Select } from "@/components/page"
import { Button } from "@/components/ui/button"
import { Input } from "@/components/ui/input"
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from "@/components/ui/table"
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs"
import { ActivateDialog } from "@/features/project/ActivateDialog"
import { NeedsProject, type Ready } from "@/features/project/NeedsProject"
import { useProject } from "@/features/project/project-context"
import { go, useRoute } from "@/lib/route"
import { download, messageOf } from "@/lib/utils"
import { GrantDialog } from "./GrantDialog"
import { activationBody, grantOf, rightsOf, tablesOf, withTable, type Metadata } from "./policy"

const CodeEditor = lazy(() => import("@/components/editor/CodeEditor"))

/** Who may do what with which table, and the metadata that says so. */
export function PermissionsPage() {
  return (
    <div className="flex h-full min-h-0 flex-col">
      <NeedsProject>{(project) => <Editor project={project} />}</NeedsProject>
    </div>
  )
}

function Editor({ project }: { project: Ready }) {
  const { draft, setDraft, changed, reload } = useProject()
  const [asking, setAsking] = useState<string | null>(null)
  const parsed = useMemo<{ metadata: Metadata } | { problem: string }>(() => {
    try {
      return { metadata: JSON.parse(draft) as Metadata }
    } catch (err) {
      return { problem: messageOf(err) }
    }
  }, [draft])

  const review = () => {
    try {
      setAsking(activationBody(project.active.revision, draft))
    } catch (err) {
      toast.error(messageOf(err))
    }
  }

  return (
    <>
      <PageHeader
        title="Permissions"
        note={changed ? <span className="font-medium text-warning">Draft, not active yet</span> : "What each role may read and write"}
      >
        <Button variant="ghost" onClick={() => download("metadata.json", draft)}>
          Download
        </Button>
        {changed && (
          <Button variant="outline" onClick={() => void reload()}>
            Discard draft
          </Button>
        )}
        <Button onClick={review} disabled={!changed}>
          Review and activate
        </Button>
      </PageHeader>
      <Tabs defaultValue="roles" className="min-h-0 flex-1 gap-0">
        <div className="border-b px-4 py-2">
          <TabsList aria-label="View">
            <TabsTrigger value="roles" className="px-3">
              By role
            </TabsTrigger>
            <TabsTrigger value="json" className="px-3">
              Metadata JSON
            </TabsTrigger>
          </TabsList>
        </div>
        <TabsContent value="roles" className="min-h-0 overflow-y-auto">
          {"problem" in parsed ? (
            <ErrorNote title="The metadata is not JSON" className="m-4">
              {parsed.problem}. Correct it under Metadata JSON.
            </ErrorNote>
          ) : (
            <Roles metadata={parsed.metadata} onChange={setDraft} />
          )}
        </TabsContent>
        <TabsContent value="json" className="min-h-0">
          <Suspense fallback={<p className="p-4 text-muted-foreground">Loading the editor…</p>}>
            <CodeEditor language="json" label="Metadata JSON" value={draft} onChange={setDraft} className="h-full" />
          </Suspense>
        </TabsContent>
      </Tabs>
      <ActivateDialog body={asking} what="Activate the metadata" onClose={() => setAsking(null)} />
    </>
  )
}

function Roles({ metadata, onChange }: { metadata: Metadata; onChange: (text: string) => void }) {
  const { draft } = useProject()
  const { detail } = useRoute()
  const [named, table] = detail.split("/", 2)
  const roles = (metadata.roles ?? []).map((role) => role.name)
  const inherited = metadata.inherited_roles ?? []
  const role = named || roles[0] || ""
  const tables = tablesOf(metadata)
  const [newRole, setNewRole] = useState("")
  const [newTable, setNewTable] = useState("")
  const composed = inherited.find((found) => found.name === role)
  const known = [...new Set([...roles, ...inherited.map((found) => found.name), ...(role ? [role] : [])])]

  const add = (edit: () => void) => (event: React.FormEvent) => {
    event.preventDefault()
    try {
      edit()
    } catch (err) {
      toast.error(messageOf(err))
    }
  }

  return (
    <div className="flex flex-col gap-4 p-4">
      <div className="flex flex-wrap items-center gap-2">
        <label className="flex items-center gap-2 font-medium">
          Role
          <Select value={role} onChange={(event) => go("permissions", event.target.value)} className="min-w-40">
            {known.length === 0 && <option value="">none yet</option>}
            {known.map((name) => (
              <option key={name} value={name}>
                {name}
              </option>
            ))}
          </Select>
        </label>
        <form
          className="flex items-center gap-2"
          onSubmit={add(() => {
            if (!newRole.trim()) return
            go("permissions", newRole.trim())
            setNewRole("")
          })}
        >
          <Input aria-label="New role" placeholder="New role" value={newRole} onChange={(event) => setNewRole(event.target.value)} className="w-36" />
          <Button type="submit" variant="outline" size="icon" aria-label="Add role" disabled={!newRole.trim()}>
            <PlusIcon />
          </Button>
        </form>
        {role && !roles.includes(role) && !composed && <p className="text-muted-foreground">The role exists once it is allowed something below.</p>}
      </div>

      {composed ? (
        <Empty title={`${role} is made of other roles`}>
          It may do what {composed.roles.join(", ")} may. Change those, or the list under <code>inherited_roles</code> in the JSON.
        </Empty>
      ) : tables.length === 0 ? (
        <Empty title="No tables are served yet">Add one below by its name, once a migration has created it.</Empty>
      ) : (
        <div className="overflow-hidden rounded-lg border">
          <Table>
            <TableHeader className="bg-muted/50">
              <TableRow>
                <TableHead className="px-3">Table</TableHead>
                <TableHead>Read</TableHead>
                <TableHead>Insert</TableHead>
                <TableHead>Update</TableHead>
                <TableHead>Delete</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {tables.map((name) => {
                const rights = rightsOf(grantOf(metadata, role, name))
                return (
                  <TableRow key={name} className="cursor-pointer" onClick={() => role && go("permissions", `${role}/${name}`)}>
                    <TableCell className="px-3">
                      <button
                        type="button"
                        disabled={!role}
                        aria-label={`Edit what ${role || "a role"} may do with ${name}`}
                        className="rounded font-mono text-[13px] outline-none hover:underline focus-visible:ring-3 focus-visible:ring-ring/50"
                      >
                        {name}
                      </button>
                    </TableCell>
                    {[rights.read, rights.insert, rights.update, rights.delete].map((right, index) => (
                      <TableCell key={index} className={right ? "" : "text-muted-foreground"}>
                        {right ? (
                          <span className="inline-flex items-center gap-1.5">
                            <span className={`size-1.5 rounded-full ${/some|checked/.test(right) ? "bg-primary" : "bg-warning"}`} aria-hidden="true" />
                            {right}
                          </span>
                        ) : (
                          "no"
                        )}
                      </TableCell>
                    ))}
                  </TableRow>
                )
              })}
            </TableBody>
          </Table>
        </div>
      )}

      <form
        className="flex flex-wrap items-center gap-2"
        onSubmit={add(() => {
          if (!newTable.trim()) return
          onChange(withTable(draft, newTable.trim()))
          setNewTable("")
        })}
      >
        <Input aria-label="Table to serve" placeholder="Serve another table" value={newTable} onChange={(event) => setNewTable(event.target.value)} className="w-56" />
        <Button type="submit" variant="outline" disabled={!newTable.trim()}>
          Add table
        </Button>
      </form>

      {role && table && (
        <GrantDialog
          key={`${role}/${table}`}
          role={role}
          grant={grantOf(metadata, role, table) ?? { collection: table, columns: [] }}
          onClose={() => go("permissions", role)}
          onSave={(text) => {
            onChange(text)
            go("permissions", role)
          }}
        />
      )}
    </div>
  )
}
