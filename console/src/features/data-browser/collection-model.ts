import type { SchemaModel, TypeInfo } from "@/lib/graphql/introspection"

/**
 * Derives the data browser's view of the schema from the introspected
 * SchemaModel: which root fields are browsable collections, what their
 * columns are, and which generated mutation surface (pg-gql's
 * insert_<t> / update_<t>_by_pk / delete_<t>_by_pk, ADR 0010/0018) each
 * one supports. Everything is discovered, nothing assumed: a collection
 * without, say, a pk_columns input simply gets no edit/delete actions.
 */

export interface ColumnModel {
  name: string
  /** Named scalar type: Int, String, Boolean, Float, ... */
  scalarType: string
  /** From the object type's field (result nullability). */
  displayType: string
}

export interface InputFieldModel {
  name: string
  scalarType: string
  required: boolean
}

export interface CollectionModel {
  /** Root query field name, e.g. "album". */
  name: string
  /** Result object type name (usually the same). */
  typeName: string
  columns: ColumnModel[]
  /** Root aggregate field name if the schema exposes one. */
  aggregateField: string | null
  /** Primary-key inputs, from <t>_pk_columns_input; empty when unknown. */
  pkColumns: InputFieldModel[]
  insert: { mutation: string; fields: InputFieldModel[] } | null
  update: { mutation: string; setFields: InputFieldModel[] } | null
  delete: { mutation: string; args: string[] } | null
}

function scalarColumns(type: TypeInfo | undefined): ColumnModel[] {
  return (type?.fields ?? [])
    .filter((f) => f.type.baseKind === "SCALAR" || f.type.baseKind === "ENUM")
    .map((f) => ({ name: f.name, scalarType: f.type.baseType, displayType: f.type.display }))
}

function inputFields(schema: SchemaModel, typeName: string): InputFieldModel[] {
  const scalars = (schema.types.get(typeName)?.inputFields ?? []).filter(
    (f) => f.type.baseKind === "SCALAR" || f.type.baseKind === "ENUM",
  )
  return scalars.map((f) => ({
    name: f.name,
    scalarType: f.type.baseType,
    required: f.type.display.endsWith("!"),
  }))
}

export function deriveCollections(schema: SchemaModel): CollectionModel[] {
  const queryFieldNames = new Set(schema.queryFields.map((f) => f.name))
  const mutationNames = new Set(schema.mutationFields.map((f) => f.name))

  return schema.queryFields
    // A function's rows depend on arguments that nobody has given.
    .filter((f) => f.type.isList && !f.name.endsWith("_aggregate") && !f.args.some((arg) => arg.name === "args"))
    .map((f) => {
      const typeName = f.type.baseType
      const pkColumns = inputFields(schema, `${typeName}_pk_columns_input`)
      const insertFields = inputFields(schema, `${typeName}_insert_input`)
      const setFields = inputFields(schema, `${typeName}_set_input`)

      const insertName = `insert_${typeName}`
      const insertMutation = schema.mutationFields.find((field) => field.name === insertName)
      const updateName = `update_${typeName}_by_pk`
      const deleteName = `delete_${typeName}_by_pk`
      const deleteMutation = schema.mutationFields.find((field) => field.name === deleteName)

      return {
        name: f.name,
        typeName,
        columns: scalarColumns(schema.types.get(typeName)),
        aggregateField: queryFieldNames.has(`${f.name}_aggregate`) ? `${f.name}_aggregate` : null,
        pkColumns,
        insert:
          insertMutation?.args.some((arg) => arg.name === "objects") && insertFields.length > 0
            ? {
                mutation: insertName,
                fields: insertFields,
              }
            : null,
        update:
          mutationNames.has(updateName) && pkColumns.length > 0 && setFields.length > 0
            ? { mutation: updateName, setFields }
            : null,
        delete: deleteMutation
          ? { mutation: deleteName, args: deleteMutation.args.map((arg) => `${arg.name}: ${arg.type.display}`) }
          : null,
      }
    })
}
