//// Helpers over the `oaspec/openapi` schema types.

import gleam/dict.{type Dict}
import gleam/option
import oaspec/internal/openapi/resolver
import oaspec/openapi.{
  type Components, type OriginKind, type RefOr, type SchemaMetadata,
  type SchemaObject, type SchemaRef, AllOfSchema, AnyOfSchema, ArraySchema,
  BooleanSchema, Components, IntegerSchema, NumberSchema, ObjectSchema,
  OneOfSchema, Ref, Reference, SchemaMetadata, StringSchema, UserAuthored, Value,
}

/// Create default metadata with no description, not nullable, not deprecated.
pub fn default_metadata() -> SchemaMetadata {
  SchemaMetadata(
    description: option.None,
    nullable: False,
    deprecated: False,
    title: option.None,
    read_only: False,
    write_only: False,
    default: option.None,
    example: option.None,
    const_value: option.None,
    raw_type: option.None,
    unsupported_keywords: [],
    internal: False,
    provenance: UserAuthored,
  )
}

/// Create a Reference from a $ref string, auto-extracting the name.
pub fn make_reference(ref: String) -> SchemaRef {
  Reference(ref:, name: resolver.ref_to_name(ref))
}

/// Components with every section empty.
pub fn empty_components() -> Components(stage) {
  Components(
    schemas: dict.new(),
    parameters: dict.new(),
    request_bodies: dict.new(),
    responses: dict.new(),
    security_schemes: dict.new(),
    path_items: dict.new(),
    headers: dict.new(),
    examples: dict.new(),
    links: dict.new(),
    callbacks: dict.new(),
  )
}

/// Transform an inline value; a `$ref` passes through unchanged.
pub fn map_ref_or(ref_or: RefOr(a), transform: fn(a) -> b) -> RefOr(b) {
  case ref_or {
    Ref(ref) -> Ref(ref)
    Value(value) -> Value(transform(value))
  }
}

/// `map_ref_or` over every value of a dict.
pub fn map_ref_or_dict(
  entries: Dict(key, RefOr(a)),
  transform: fn(a) -> b,
) -> Dict(key, RefOr(b)) {
  dict.map_values(entries, fn(_key, ref_or) { map_ref_or(ref_or, transform) })
}

/// Check if a schema is nullable.
pub fn is_nullable(schema: SchemaObject) -> Bool {
  get_metadata(schema).nullable
}

/// Extract the shared metadata from any schema variant.
pub fn get_metadata(schema: SchemaObject) -> SchemaMetadata {
  case schema {
    StringSchema(metadata:, ..) -> metadata
    IntegerSchema(metadata:, ..) -> metadata
    NumberSchema(metadata:, ..) -> metadata
    BooleanSchema(metadata:) -> metadata
    ArraySchema(metadata:, ..) -> metadata
    ObjectSchema(metadata:, ..) -> metadata
    AllOfSchema(metadata:, ..) -> metadata
    OneOfSchema(metadata:, ..) -> metadata
    AnyOfSchema(metadata:, ..) -> metadata
  }
}

/// Mark a schema as internal (not part of the public generated API).
pub fn set_internal(schema: SchemaObject) -> SchemaObject {
  let meta = get_metadata(schema)
  let meta = SchemaMetadata(..meta, internal: True)
  set_metadata(schema, meta)
}

/// Stamp the origin of a hoisted schema onto its metadata so downstream
/// consumers (diagnostics, tooling) can distinguish user-authored schemas
/// from synthetic ones created during the hoist pass.
pub fn set_provenance(
  schema: SchemaObject,
  origin: OriginKind,
) -> SchemaObject {
  let meta = get_metadata(schema)
  let meta = SchemaMetadata(..meta, provenance: origin)
  set_metadata(schema, meta)
}

/// Replace the metadata on a schema object.
pub fn set_metadata(
  schema: SchemaObject,
  metadata: SchemaMetadata,
) -> SchemaObject {
  case schema {
    StringSchema(..) -> StringSchema(..schema, metadata:)
    IntegerSchema(..) -> IntegerSchema(..schema, metadata:)
    NumberSchema(..) -> NumberSchema(..schema, metadata:)
    BooleanSchema(..) -> BooleanSchema(metadata:)
    ArraySchema(..) -> ArraySchema(..schema, metadata:)
    ObjectSchema(..) -> ObjectSchema(..schema, metadata:)
    AllOfSchema(..) -> AllOfSchema(..schema, metadata:)
    OneOfSchema(..) -> OneOfSchema(..schema, metadata:)
    AnyOfSchema(..) -> AnyOfSchema(..schema, metadata:)
  }
}
