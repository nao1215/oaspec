/// Shared schema analysis utilities used by types.gleam, ir_build.gleam
/// and the other codegen modules.
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set
import gleam/string
import oaspec/internal/codegen/context.{type Context}
import oaspec/internal/openapi/resolver
import oaspec/internal/util/http
import oaspec/openapi.{
  type HttpStatusCode, type MediaType, type Operation, type Resolved,
  type SchemaObject, type SchemaRef, AllOfSchema, AnyOfSchema, ArraySchema,
  BooleanSchema, Forbidden, Inline, IntegerSchema, NumberSchema, ObjectSchema,
  OneOfSchema, Ref, Reference, StringSchema, Typed, Untyped, Value,
}

/// Whether `leaf` holds for the schema or for a schema it is built from:
/// the `children` of an inline schema (allOf members, and for some
/// checks oneOf members) and the target of a `$ref`. Each `$ref` is
/// followed at most once, so a schema whose allOf includes itself
/// (`RecursiveObject: allOf: [$ref: RecursiveObject, ...]`) terminates;
/// following it again could only find what the first visit found.
fn reaches(
  schema_ref: SchemaRef,
  ctx: Context,
  visited: set.Set(String),
  leaf: fn(SchemaObject) -> Bool,
  children: fn(SchemaObject) -> List(SchemaRef),
) -> Bool {
  case schema_ref {
    Inline(schema_obj) ->
      leaf(schema_obj)
      || list.any(children(schema_obj), fn(child) {
        reaches(child, ctx, visited, leaf, children)
      })
    Reference(ref:, ..) ->
      case set.contains(visited, ref) {
        True -> False
        False ->
          case context.resolve_schema_ref(schema_ref, ctx) {
            Ok(schema_obj) ->
              reaches(
                Inline(schema_obj),
                ctx,
                set.insert(visited, ref),
                leaf,
                children,
              )
            // nolint: thrown_away_error -- an unresolved ref contributes nothing here; the resolver reports the ref error separately
            Error(_) -> False
          }
      }
  }
}

fn allof_members(schema_obj: SchemaObject) -> List(SchemaRef) {
  case schema_obj {
    AllOfSchema(schemas:, ..) -> schemas
    _ -> []
  }
}

/// Check if a schema has typed or untyped additionalProperties that would need Dict.
pub fn schema_has_additional_properties(
  schema_ref: SchemaRef,
  ctx: Context,
) -> Bool {
  reaches(
    schema_ref,
    ctx,
    set.new(),
    fn(schema_obj) {
      case schema_obj {
        ObjectSchema(additional_properties: Typed(_), ..) -> True
        ObjectSchema(additional_properties: Untyped, ..) -> True
        _ -> False
      }
    },
    allof_members,
  )
}

/// Check if a schema has `additionalProperties: false` (needs Dict for the
/// closed-schema unknown-key check at decode time). Recurses through allOf
/// children and resolves `$ref` so nested closed schemas are surfaced too.
pub fn schema_has_forbidden_additional_properties(
  schema_ref: SchemaRef,
  ctx: Context,
) -> Bool {
  reaches(
    schema_ref,
    ctx,
    set.new(),
    fn(schema_obj) {
      case schema_obj {
        ObjectSchema(additional_properties: Forbidden, ..) -> True
        _ -> False
      }
    },
    allof_members,
  )
}

/// Check if a schema is — or transitively contains — a `oneOf` with at least
/// one $ref variant and no discriminator. The strict-oneOf decoder body
/// generated for that shape uses `list.filter_map` and `result.map`, so the
/// generator must add `gleam/list` and `gleam/result` to the imports of
/// `decode.gleam` when this returns True.
pub fn schema_has_non_discriminator_oneof(
  schema_ref: SchemaRef,
  ctx: Context,
) -> Bool {
  reaches(
    schema_ref,
    ctx,
    set.new(),
    fn(schema_obj) {
      case schema_obj {
        OneOfSchema(schemas:, discriminator: option.None, ..) ->
          list.any(schemas, fn(s) {
            case s {
              Reference(..) -> True
              _ -> False
            }
          })
        _ -> False
      }
    },
    fn(schema_obj) {
      case schema_obj {
        // A oneOf without a discriminator is decided by its own variants.
        OneOfSchema(discriminator: option.None, ..) -> []
        OneOfSchema(schemas:, ..) -> schemas
        AllOfSchema(schemas:, ..) -> schemas
        _ -> []
      }
    },
  )
}

/// Check if a schema has untyped additionalProperties (needs Dynamic import).
pub fn schema_has_untyped_additional_properties(
  schema_ref: SchemaRef,
  ctx: Context,
) -> Bool {
  reaches(
    schema_ref,
    ctx,
    set.new(),
    fn(schema_obj) {
      case schema_obj {
        ObjectSchema(additional_properties: Untyped, ..) -> True
        _ -> False
      }
    },
    allof_members,
  )
}

/// Check if a schema has any optional or nullable fields that would need Option.
pub fn schema_has_optional_fields(schema_ref: SchemaRef, ctx: Context) -> Bool {
  reaches(
    schema_ref,
    ctx,
    set.new(),
    fn(schema_obj) {
      case schema_obj {
        ObjectSchema(properties:, required:, ..) ->
          dict.to_list(properties)
          |> list.any(fn(entry) {
            let #(prop_name, prop_ref) = entry
            !list.contains(required, prop_name)
            || schema_ref_is_nullable(prop_ref, ctx)
          })
        _ -> False
      }
    },
    allof_members,
  )
}

/// Detect a property that is fully determined by the
/// schema — an inline string-enum with exactly one allowed value that
/// the parent schema lists as required. Such a property is a constant
/// marker on the wire (e.g. a `kind: type: string, enum: [text]`
/// discriminator on a oneOf variant): the only legal value is known
/// at codegen time, so the generated record drops the field, the
/// encoder emits the constant, and the decoder validates it.
///
/// Returns `Some(value)` for an elidable constant property; `None`
/// otherwise (including `$ref`s, multi-value enums, optional
/// properties, and non-string schemas — those keep their current
/// record-field shape).
pub fn constant_property_value(
  prop_ref: SchemaRef,
  prop_name: String,
  required: List(String),
) -> Option(String) {
  case list.contains(required, prop_name), prop_ref {
    // A `nullable: true` enum admits two wire values (the single
    // declared variant AND `null`), so it is not a true constant.
    // Treating it as one would elide the field from the record but
    // leave the encoder reading `value.<field>` from a type that no
    // longer carries it.
    True, Inline(StringSchema(metadata:, enum_values: [single_value], ..)) ->
      case metadata.nullable {
        True -> None
        False -> Some(single_value)
      }
    _, _ -> None
  }
}

/// Check if a SchemaRef is nullable, resolving $ref if needed.
pub fn schema_ref_is_nullable(ref: SchemaRef, ctx: Context) -> Bool {
  case context.schema_metadata(ref, ctx) {
    Some(metadata) -> metadata.nullable
    None -> False
  }
}

/// Check if a SchemaRef has readOnly metadata, resolving $ref if needed.
pub fn schema_ref_is_read_only(ref: SchemaRef, ctx: Context) -> Bool {
  case context.schema_metadata(ref, ctx) {
    Some(metadata) -> metadata.read_only
    None -> False
  }
}

/// Check if a SchemaRef has writeOnly metadata, resolving $ref if needed.
pub fn schema_ref_is_write_only(ref: SchemaRef, ctx: Context) -> Bool {
  case context.schema_metadata(ref, ctx) {
    Some(metadata) -> metadata.write_only
    None -> False
  }
}

/// Filter readOnly properties from an ObjectSchema for request body context.
/// Returns a new schema with readOnly properties removed.
fn filter_read_only_properties(
  schema_obj: SchemaObject,
  ctx: Context,
) -> SchemaObject {
  reject_properties(schema_obj, schema_ref_is_read_only(_, ctx))
}

fn reject_properties(
  schema_obj: SchemaObject,
  reject: fn(SchemaRef) -> Bool,
) -> SchemaObject {
  case schema_obj {
    ObjectSchema(properties:, required:, ..) -> {
      let properties =
        dict.filter(properties, fn(_name, property) { !reject(property) })
      let required = list.filter(required, dict.has_key(properties, _))
      ObjectSchema(..schema_obj, properties:, required:)
    }
    _ -> schema_obj
  }
}

/// Filter writeOnly properties from an ObjectSchema for response body context.
/// Returns a new schema with writeOnly properties removed.
fn filter_write_only_properties(
  schema_obj: SchemaObject,
  ctx: Context,
) -> SchemaObject {
  reject_properties(schema_obj, schema_ref_is_write_only(_, ctx))
}

/// The schema of the first media type when it is inline, as the generators
/// name an anonymous type after it.
fn first_inline_schema(
  content: Dict(String, MediaType),
) -> Option(SchemaObject) {
  case sorted_entries(content) {
    [#(_, openapi.MediaType(schema: Some(Inline(schema_obj)), ..)), ..] ->
      Some(schema_obj)
    _ -> None
  }
}

/// The inline response schemas an anonymous type is generated for, in
/// status order, without the writeOnly properties a response cannot carry.
pub fn inline_response_schemas(
  operation: Operation(Resolved),
  ctx: Context,
) -> List(#(HttpStatusCode, SchemaObject)) {
  dict.to_list(operation.responses)
  |> http.sort_response_entries
  |> list.filter_map(fn(entry) {
    case entry.1 {
      Value(response) ->
        first_inline_schema(response.content)
        |> option.map(fn(schema_obj) {
          #(entry.0, filter_write_only_properties(schema_obj, ctx))
        })
        |> option.to_result(Nil)
      Ref(_) -> Error(Nil)
    }
  })
}

/// The inline request body schema an anonymous type is generated for,
/// without the readOnly properties a request must not carry.
pub fn inline_request_body_schema(
  operation: Operation(Resolved),
  ctx: Context,
) -> Option(SchemaObject) {
  case operation.request_body {
    Some(Value(body)) ->
      first_inline_schema(body.content)
      |> option.map(filter_read_only_properties(_, ctx))
    Some(Ref(_)) | None -> None
  }
}

/// Whether every branch of a oneOf / anyOf is a `$ref`.
pub fn all_references(schemas: List(SchemaRef)) -> Bool {
  list.all(schemas, fn(schema_ref) {
    case schema_ref {
      Reference(..) -> True
      Inline(_) -> False
    }
  })
}

/// Sort dict entries by key for deterministic output ordering.
/// Gleam Dict does not guarantee iteration order, so all codegen paths
/// that produce output from dict entries must sort first.
pub fn sorted_entries(entries: Dict(String, a)) -> List(#(String, a)) {
  dict.to_list(entries)
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
}

/// True when `schema_ref` is, or is a `$ref` to, a string, integer, number
/// or boolean schema.
pub fn resolves_to_primitive(schema_ref: SchemaRef, ctx: Context) -> Bool {
  case context.resolve_schema_ref(schema_ref, ctx) {
    Ok(StringSchema(..))
    | Ok(IntegerSchema(..))
    | Ok(NumberSchema(..))
    | Ok(BooleanSchema(..)) -> True
    _ -> False
  }
}

/// The items schema when `schema_ref` is, or is a `$ref` to, an array.
pub fn array_items(schema_ref: SchemaRef, ctx: Context) -> Option(SchemaRef) {
  case context.resolve_schema_ref(schema_ref, ctx) {
    Ok(ArraySchema(items:, ..)) -> Some(items)
    _ -> None
  }
}

/// The sorted properties and the required names of the object schema that
/// `schema_ref` is, or is a `$ref` to; empty for anything else.
pub fn resolved_object_properties(
  schema_ref: Option(SchemaRef),
  ctx: Context,
) -> #(List(#(String, SchemaRef)), List(String)) {
  case option.map(schema_ref, context.resolve_schema_ref(_, ctx)) {
    Some(Ok(ObjectSchema(properties:, required:, ..))) -> #(
      sorted_entries(properties),
      required,
    )
    _ -> #([], [])
  }
}

/// Whether `predicate` holds for the schema or for one nested in its object
/// properties and array items.
pub fn contains(
  schema_ref: SchemaRef,
  ctx: Context,
  predicate: fn(SchemaObject) -> Bool,
) -> Bool {
  case context.resolve_schema_ref(schema_ref, ctx) {
    Ok(schema_obj) ->
      predicate(schema_obj)
      || case schema_obj {
        ArraySchema(items:, ..) -> contains(items, ctx, predicate)
        ObjectSchema(properties:, ..) ->
          list.any(dict.values(properties), contains(_, ctx, predicate))
        _ -> False
      }
    // nolint: thrown_away_error -- an unresolved ref contributes nothing here; the resolver reports the ref error separately
    Error(_) -> False
  }
}

/// Whether the schema is a oneOf, anyOf or allOf, or has one nested in its
/// object properties and array items.
///
/// There is no agreed-upon bracket-or-repeat wire format for composite
/// shapes (a 2025 Stripe spec hits this on `metadata`, `address`,
/// `documents`, `tags`, etc.), so the client sends a form field or
/// deep-object property that contains one as a single percent-encoded JSON
/// string.
pub fn contains_composite(schema_ref: SchemaRef, ctx: Context) -> Bool {
  use schema_obj <- contains(schema_ref, ctx)
  case schema_obj {
    OneOfSchema(..) | AnyOfSchema(..) | AllOfSchema(..) -> True
    _ -> False
  }
}

/// Get the discriminator value for a $ref.
/// OpenAPI discriminator.mapping is keyed by payload values, with $ref paths
/// as values: { "dog": "#/components/schemas/Dog" }.
/// Given a ref_name like "Dog", find the mapping key that points to it.
/// Falls back to ref_name if no explicit mapping exists.
pub fn discriminator_value(
  disc: openapi.Discriminator,
  ref: String,
  ref_name: String,
) -> String {
  // Search mapping entries: key = discriminator value, value = $ref path or schema name
  let found =
    dict.to_list(disc.mapping)
    |> list.find(fn(entry) {
      let #(_disc_value, target) = entry
      // The target may be a full $ref path or just the schema name
      target == ref || resolver.ref_to_name(target) == ref_name
    })
  case found {
    Ok(#(disc_value, _)) -> disc_value
    // nolint: thrown_away_error -- missing mapping entry is expected; fall back to the ref name
    Error(_) -> ref_name
  }
}
