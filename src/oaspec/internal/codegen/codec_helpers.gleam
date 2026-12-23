//// Helpers shared between `encoders.gleam` and `decoders.gleam`.

import gleam/bool
import gleam/list
import gleam/option.{None}
import gleam/string
import oaspec/internal/codegen/allof_merge
import oaspec/internal/codegen/context.{type Context}
import oaspec/internal/codegen/ir_build
import oaspec/internal/codegen/schema_dispatch
import oaspec/internal/codegen/schema_utils
import oaspec/openapi.{
  type SchemaRef, AllOfSchema, AnyOfSchema, ArraySchema, BooleanSchema, Inline,
  IntegerSchema, NumberSchema, ObjectSchema, OneOfSchema, Reference,
  StringSchema,
}

/// Escape a spec-derived string so it can be safely interpolated
/// inside a generated Gleam string literal (e.g. `json.string("...")`).
/// Constant property values land here — practical
/// values are simple identifiers (`text`, `media`, …) but a spec
/// could in principle declare an enum value containing `"` or `\`.
pub fn escape_for_string_literal(value: String) -> String {
  value
  |> string.replace(each: "\\", with: "\\\\")
  |> string.replace(each: "\"", with: "\\\"")
}

/// Convert a SchemaRef to a qualified Gleam type string (with `types.`
/// prefix for component refs).
pub fn qualified_schema_ref_type(ref: SchemaRef) -> String {
  case ref {
    Inline(schema) -> schema_dispatch.schema_type(schema)
    Reference(name:, ..) -> schema_dispatch.component_type(name)
  }
}

/// The import line for `gleam/option`.
///
/// When any top-level component schema is a `nullable: true` primitive or
/// array (or anyOf/oneOf hoists one), its codec functions name the bare
/// type `Option(<inner>)`, which only resolves if `type Option` is brought
/// into scope explicitly. For specs that only use `Option` indirectly
/// (e.g. via `decode.optional`), the plain import is enough.
pub fn option_import(schemas: List(#(String, SchemaRef))) -> String {
  let is_bare = list.any(schemas, fn(entry) { has_bare_option_type(entry.1) })
  use <- bool.guard(is_bare, "gleam/option.{type Option}")
  "gleam/option"
}

/// True when the top-level codec of this schema takes or returns a bare
/// `Option(...)`.
/// Object / allOf / oneOf / anyOf / enum schemas wrap optionality through
/// `decode.optional` / `json.nullable` inside their bodies and never
/// declare `Option(...)` as the outer type.
pub fn has_bare_option_type(ref: SchemaRef) -> Bool {
  case ref {
    Inline(StringSchema(metadata:, enum_values: [], ..))
    | Inline(IntegerSchema(metadata:, ..))
    | Inline(NumberSchema(metadata:, ..))
    | Inline(BooleanSchema(metadata:))
    | Inline(ArraySchema(metadata:, ..)) -> metadata.nullable
    Inline(StringSchema(enum_values: [_, ..], ..))
    | Inline(ObjectSchema(..))
    | Inline(AllOfSchema(..))
    | Inline(OneOfSchema(..))
    | Inline(AnyOfSchema(..))
    | Reference(..) -> False
  }
}

/// True when one of the component schemas is generated as a type in
/// `types.gleam` (an object, a composite or a string enum), so the codec
/// module has to import it.
pub fn needs_types(schemas: List(#(String, SchemaRef))) -> Bool {
  list.any(schemas, fn(entry) {
    case entry.1 {
      Inline(ObjectSchema(..))
      | Inline(AllOfSchema(..))
      | Inline(OneOfSchema(..))
      | Inline(AnyOfSchema(..)) -> True
      Inline(StringSchema(enum_values:, ..)) -> enum_values != []
      _ -> False
    }
  })
}

/// Every inline string enum among the properties of an object or allOf
/// schema, with the name of the type generated for it.
///
/// A required inline single-value string-enum is a constant: it has no
/// type in `types.gleam` (the IR pass elided it), so it gets no codec
/// function either. The object's own codec handles the constant inline.
pub fn inline_enums(
  parent_name: String,
  schema_ref: SchemaRef,
  ctx: Context,
) -> List(#(String, SchemaRef)) {
  let #(properties, required) = object_properties(schema_ref, ctx)
  use #(name, property) <- list.filter_map(properties)
  case
    schema_utils.constant_property_value(property, name, required),
    property
  {
    None, Inline(StringSchema(enum_values: [_, ..], ..)) ->
      Ok(#(ir_build.inline_enum_type_name_for(parent_name, name, ctx), property))
    _, _ -> Error(Nil)
  }
}

/// The sorted properties and the required names of an inline object or
/// allOf schema; empty for every other schema.
pub fn object_properties(
  schema_ref: SchemaRef,
  ctx: Context,
) -> #(List(#(String, SchemaRef)), List(String)) {
  case schema_ref {
    Inline(ObjectSchema(properties:, required:, ..)) -> #(
      schema_utils.sorted_entries(properties),
      required,
    )
    Inline(AllOfSchema(metadata:, schemas:)) ->
      object_properties(
        Inline(allof_merge.object(allof_merge.merge(metadata, schemas, ctx))),
        ctx,
      )
    _ -> #([], [])
  }
}
