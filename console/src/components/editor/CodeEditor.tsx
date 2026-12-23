import { useEffect, useRef } from "react"
import { basicSetup } from "codemirror"
import { indentWithTab } from "@codemirror/commands"
import { json, jsonParseLinter } from "@codemirror/lang-json"
import { PostgreSQL, sql } from "@codemirror/lang-sql"
import { HighlightStyle, syntaxHighlighting } from "@codemirror/language"
import { linter } from "@codemirror/lint"
import { Compartment, EditorState, Prec, type Extension } from "@codemirror/state"
import { EditorView, keymap, placeholder as placeholderText } from "@codemirror/view"
import { tags } from "@lezer/highlight"
import { graphql, updateSchema } from "cm6-graphql"
import type { GraphQLSchema } from "graphql"
import { cn } from "@/lib/utils"

export type Language = "graphql" | "json" | "sql"

const look = EditorView.theme({
  "&": { height: "100%", fontSize: "13px", backgroundColor: "transparent", color: "var(--foreground)" },
  "&.cm-focused": { outline: "none" },
  ".cm-scroller": { fontFamily: "var(--font-mono)", lineHeight: "1.6" },
  ".cm-content": { caretColor: "var(--foreground)" },
  ".cm-cursor": { borderLeftColor: "var(--foreground)" },
  ".cm-gutters": { backgroundColor: "transparent", color: "var(--muted-foreground)", border: "none" },
  ".cm-activeLine, .cm-activeLineGutter": { backgroundColor: "color-mix(in oklch, var(--muted) 60%, transparent)" },
  "&.cm-focused > .cm-scroller > .cm-selectionLayer .cm-selectionBackground, .cm-selectionBackground": {
    backgroundColor: "color-mix(in oklch, var(--primary) 25%, transparent)",
  },
  ".cm-tooltip": {
    backgroundColor: "var(--popover)",
    color: "var(--popover-foreground)",
    border: "1px solid var(--border)",
    borderRadius: "var(--radius)",
  },
  ".cm-tooltip-autocomplete > ul > li[aria-selected]": { backgroundColor: "var(--accent)", color: "var(--accent-foreground)" },
  ".cm-placeholder": { color: "var(--muted-foreground)" },
  ".cm-foldPlaceholder": { backgroundColor: "var(--muted)", border: "none", color: "var(--muted-foreground)" },
})

const colours = HighlightStyle.define([
  { tag: [tags.keyword, tags.operatorKeyword, tags.definitionKeyword], color: "var(--primary)" },
  { tag: [tags.string, tags.special(tags.string)], color: "var(--success)" },
  { tag: [tags.number, tags.bool, tags.null, tags.atom, tags.variableName], color: "var(--warning)" },
  { tag: tags.comment, color: "var(--muted-foreground)", fontStyle: "italic" },
  { tag: tags.propertyName, color: "var(--foreground)" },
  { tag: [tags.typeName, tags.attributeName], color: "var(--primary)" },
])

function languageOf(language: Language, readOnly: boolean, schema?: GraphQLSchema): Extension {
  if (language === "sql") return sql({ dialect: PostgreSQL })
  if (language === "graphql") return graphql(schema)
  if (readOnly) return json()
  // An empty pane is not a mistake.
  const problems = jsonParseLinter()
  return [json(), linter((view) => (view.state.doc.toString().trim() ? problems(view) : []))]
}

/** A code editor. `onRun` answers Cmd/Ctrl+Enter. Escape, then Tab, leaves it. */
export default function CodeEditor({
  value,
  onChange,
  language,
  label,
  schema,
  onRun,
  placeholder = "",
  readOnly = false,
  className,
}: {
  value: string
  onChange?: (value: string) => void
  language: Language
  label: string
  /** For completion and checking of GraphQL. */
  schema?: GraphQLSchema
  onRun?: () => void
  placeholder?: string
  readOnly?: boolean
  className?: string
}) {
  const holder = useRef<HTMLDivElement>(null)
  const editor = useRef<EditorView | null>(null)
  const latest = useRef({ onChange, onRun })
  const fixed = useRef(new Compartment())
  useEffect(() => {
    latest.current = { onChange, onRun }
  })

  useEffect(() => {
    const view = new EditorView({
      parent: holder.current!,
      state: EditorState.create({
        doc: value,
        extensions: [
          Prec.highest(
            keymap.of([
              {
                key: "Mod-Enter",
                run: () => {
                  latest.current.onRun?.()
                  return latest.current.onRun !== undefined
                },
              },
            ]),
          ),
          basicSetup,
          keymap.of([indentWithTab]),
          languageOf(language, readOnly, schema),
          look,
          syntaxHighlighting(colours),
          placeholderText(placeholder),
          EditorView.contentAttributes.of({ "aria-label": label, tabindex: "0" }),
          fixed.current.of(EditorState.readOnly.of(readOnly)),
          EditorView.updateListener.of((update) => {
            if (update.docChanged) latest.current.onChange?.(update.state.doc.toString())
          }),
        ],
      }),
    })
    editor.current = view
    return () => view.destroy()
    // The value, the schema and `readOnly` are put in below without a new editor.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [language, label, placeholder])

  useEffect(() => {
    const view = editor.current
    if (view && view.state.doc.toString() !== value)
      view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: value } })
  }, [value])

  useEffect(() => {
    if (editor.current && language === "graphql") updateSchema(editor.current, schema)
  }, [schema, language])

  useEffect(() => {
    editor.current?.dispatch({ effects: fixed.current.reconfigure(EditorState.readOnly.of(readOnly)) })
  }, [readOnly])

  return <div ref={holder} className={cn("min-h-0 overflow-hidden", className)} />
}
