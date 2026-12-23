//// Schema-object parsing. Split out of `parser.gleam` so top-level spec
//// flow (paths / operations / components) and schema traversal can evolve
//// independently. The only public entry point is `parse_schema_ref`; the
//// rest (object/allOf/oneOf/anyOf/typed/properties/discriminator) is
//// recursive internal machinery.

import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import oaspec/internal/openapi/diagnostic
import oaspec/internal/openapi/location_index.{type LocationIndex}
import oaspec/internal/openapi/parser_value
import oaspec/internal/openapi/parser_yay_error
import oaspec/internal/openapi/schema
import oaspec/openapi.{
  type Diagnostic, type Discriminator, type SchemaObject, type SchemaRef,
  AllOfSchema, AnyOfSchema, ArraySchema, BooleanSchema, Discriminator, Inline,
  IntegerSchema, NumberSchema, ObjectSchema, OneOfSchema, StringSchema,
}
import yay

/// Parse a schema ref (`$ref`) or an inline schema object.
pub fn parse_schema_ref(
  node: yay.Node,
  path: String,
  index: LocationIndex,
) -> Result(SchemaRef, Diagnostic) {
  case yay.extract_optional_string(node, "$ref") {
    Ok(Some(ref)) -> Ok(schema.make_reference(ref))
    _ -> {
      use schema_obj <- result.try(parse_schema_object(node, path, index))
      Ok(Inline(schema_obj))
    }
  }
}

/// Parse a schema object.
fn parse_schema_object(
  node: yay.Node,
  path: String,
  index: LocationIndex,
) -> Result(SchemaObject, Diagnostic) {
  let nullable = parser_value.bool_default(node, "nullable", False)
  let description = parser_value.optional_string(node, "description")
  let deprecated = parser_value.bool_default(node, "deprecated", False)
  let title = parser_value.optional_string(node, "title")
  let read_only = parser_value.bool_default(node, "readOnly", False)
  let write_only = parser_value.bool_default(node, "writeOnly", False)

  let default = parser_value.extract_optional(node, "default")

  let example = parser_value.extract_optional(node, "example")

  let const_value = parser_value.extract_optional(node, "const")

  let unsupported_keywords = detect_unsupported_keywords(node)

  let metadata =
    openapi.SchemaMetadata(
      description:,
      nullable:,
      deprecated:,
      title:,
      read_only:,
      write_only:,
      default:,
      example:,
      const_value:,
      raw_type: None,
      unsupported_keywords:,
      internal: False,
      provenance: openapi.UserAuthored,
    )

  // Check for composition keywords first
  let members = fn(keyword) {
    case yay.select_sugar(from: node, selector: keyword) {
      Ok(yay.NodeSeq(items)) -> Some(items)
      _ -> None
    }
  }
  case members("allOf"), members("oneOf"), members("anyOf") {
    Some(items), _, _ -> {
      use schemas <- result.map(
        list.try_map(items, parse_schema_ref(_, path <> ".allOf", index)),
      )
      AllOfSchema(metadata:, schemas:)
    }
    None, Some(items), _ -> {
      use #(metadata, schemas, discriminator) <- result.map(parse_union(
        node,
        items,
        metadata,
        path <> ".oneOf",
        index,
      ))
      OneOfSchema(metadata:, schemas:, discriminator:)
    }
    None, None, Some(items) -> {
      use #(metadata, schemas, discriminator) <- result.map(parse_union(
        node,
        items,
        metadata,
        path <> ".anyOf",
        index,
      ))
      AnyOfSchema(metadata:, schemas:, discriminator:)
    }
    None, None, None -> parse_typed_schema(node, metadata, path, index)
  }
}

/// Parse what `oneOf` and `anyOf` have in common. A `type: "null"` branch,
/// or `"null"` in a sibling `type` list, becomes `nullable: True`.
fn parse_union(
  node: yay.Node,
  items: List(yay.Node),
  metadata: openapi.SchemaMetadata,
  path: String,
  index: LocationIndex,
) -> Result(
  #(openapi.SchemaMetadata, List(SchemaRef), Option(Discriminator)),
  Diagnostic,
) {
  let #(null_branches, branches) = list.partition(items, is_null_branch)
  let nullable =
    metadata.nullable || null_branches != [] || has_null_in_sibling_type(node)
  use schemas <- result.try(
    list.try_map(branches, parse_schema_ref(_, path, index)),
  )
  use discriminator <- result.map(
    parser_value.try_optional(node, "discriminator", parse_discriminator(
      _,
      index,
    )),
  )
  #(openapi.SchemaMetadata(..metadata, nullable:), schemas, discriminator)
}

/// Detect a schema branch that is a standalone `type: "null"` (the
/// OpenAPI 3.1 way to express nullability inside a oneOf/anyOf).
///
/// Returns `True` only if the node is an inline schema whose only
/// shape-bearing key is `type: "null"`. A `$ref` to a separately-
/// defined `type: "null"` schema is not detected here — those are
/// handled by the standalone `parse_typed_schema` "null" branch.
fn is_null_branch(node: yay.Node) -> Bool {
  // A `$ref` branch is never a null literal at this level.
  case yay.extract_optional_string(node, "$ref") {
    Ok(Some(_)) -> False
    _ ->
      case yay.select_sugar(from: node, selector: "type") {
        Ok(yay.NodeStr("null")) -> True
        _ -> False
      }
  }
}

/// Check if a sibling `type` field (array form) contains `"null"`.
/// OpenAPI 3.1 allows `type: ['null', 'object']` alongside `oneOf`/`anyOf`
/// to express nullability, in addition to the branch-based `type: "null"`
/// pattern that `is_null_branch` detects.
fn has_null_in_sibling_type(node: yay.Node) -> Bool {
  case yay.select_sugar(from: node, selector: "type") {
    Ok(yay.NodeSeq(type_nodes)) ->
      list.contains(type_nodes, yay.NodeStr("null"))
    _ -> False
  }
}

/// Detect unsupported JSON Schema 2020-12 keywords present in a schema node.
/// Returns a list of keyword names found (does NOT fail — stores them for later).
/// Note: `const` is NOT in this list because it is parsed into `const_value`.
fn detect_unsupported_keywords(node: yay.Node) -> List(String) {
  let keywords = [
    "$defs", "prefixItems", "if", "then", "else", "dependentSchemas",
    "unevaluatedProperties", "unevaluatedItems", "contentEncoding",
    "contentMediaType", "contentSchema", "not",
  ]
  list.filter(keywords, fn(keyword) {
    result.is_ok(yay.select_sugar(from: node, selector: keyword))
  })
}

/// Parse a typed schema (string, integer, number, boolean, array, object).
fn parse_typed_schema(
  node: yay.Node,
  metadata: openapi.SchemaMetadata,
  path: String,
  index: LocationIndex,
) -> Result(SchemaObject, Diagnostic) {
  let #(type_name, metadata) = parse_type(node, metadata)
  case type_name {
    "string" -> parse_string_schema(node, metadata, path, index)
    "integer" -> parse_integer_schema(node, metadata, path, index)
    "number" -> parse_number_schema(node, metadata, path, index)
    "boolean" -> Ok(BooleanSchema(metadata:))
    "array" -> parse_array_schema(node, metadata, path, index)
    "object" -> parse_object_schema(node, metadata, path, index)
    unrecognized ->
      Error(diagnostic.invalid_value(
        path: path <> ".type",
        detail: "Unrecognized schema type '"
          <> unrecognized
          <> "'. Supported types: string, integer, number, boolean, array, object.",
        loc: location_index.lookup(index, path <> ".type"),
      ))
  }
}

/// Read the `type` keyword. OpenAPI 3.1 allows an array, e.g.
/// `type: [string, 'null']`: `'null'` turns into `nullable`, and the first
/// other type is the primary one. When several types are left they are kept
/// in `raw_type` for the normalize pass, which converts them to `oneOf`.
fn parse_type(
  node: yay.Node,
  metadata: openapi.SchemaMetadata,
) -> #(String, openapi.SchemaMetadata) {
  case yay.select_sugar(from: node, selector: "type") {
    Ok(yay.NodeSeq(type_nodes)) -> {
      let #(nulls, types) =
        list.filter_map(type_nodes, fn(type_node) {
          case type_node {
            yay.NodeStr(type_name) -> Ok(type_name)
            _ -> Error(Nil)
          }
        })
        |> list.partition(fn(type_name) { type_name == "null" })
      let metadata =
        openapi.SchemaMetadata(
          ..metadata,
          nullable: metadata.nullable || nulls != [],
        )
      case types {
        [] -> #("object", metadata)
        [single] -> #(single, metadata)
        [primary, ..] -> #(
          primary,
          openapi.SchemaMetadata(..metadata, raw_type: Some(types)),
        )
      }
    }
    // OpenAPI 3.1 allows `type: "null"` to mean "the value is JSON null".
    // Treat it like `type: ["null"]`: an unrestricted nullable schema,
    // with the regular "object" branch reading any sibling keywords.
    Ok(yay.NodeStr("null")) -> #(
      "object",
      openapi.SchemaMetadata(..metadata, nullable: True),
    )
    // When type is absent, default to "object". Unsupported keywords
    // (const, if/then/else, etc.) are recorded in the metadata and
    // rejected by capability_check, so this fallback is safe for
    // legitimate type-less schemas.
    _ -> #(parser_value.string_default(node, "type", "object"), metadata)
  }
}

fn parse_string_schema(
  node: yay.Node,
  metadata: openapi.SchemaMetadata,
  path: String,
  index: LocationIndex,
) -> Result(SchemaObject, Diagnostic) {
  use #(min_length, max_length) <- result.map(parse_size_bounds(
    node,
    "minLength",
    "maxLength",
    path,
    index,
  ))
  StringSchema(
    metadata:,
    format: parser_value.optional_string(node, "format"),
    enum_values: parser_value.string_list(node, "enum"),
    min_length:,
    max_length:,
    pattern: parser_value.optional_string(node, "pattern"),
  )
}

fn parse_integer_schema(
  node: yay.Node,
  metadata: openapi.SchemaMetadata,
  path: String,
  index: LocationIndex,
) -> Result(SchemaObject, Diagnostic) {
  let #(minimum, exclusive_minimum) =
    parse_bound(node, "minimum", "exclusiveMinimum", parser_value.optional_int)
  let #(maximum, exclusive_maximum) =
    parse_bound(node, "maximum", "exclusiveMaximum", parser_value.optional_int)
  let multiple_of = parser_value.optional_int(node, "multipleOf")
  use _ <- result.try(check_strictly_positive_int(
    multiple_of,
    "multipleOf",
    path,
    index,
  ))
  use _ <- result.map(check_min_le_max_int(
    minimum,
    maximum,
    "minimum",
    "maximum",
    path,
    index,
  ))
  IntegerSchema(
    metadata:,
    format: parser_value.optional_string(node, "format"),
    minimum:,
    maximum:,
    exclusive_minimum:,
    exclusive_maximum:,
    multiple_of:,
  )
}

fn parse_number_schema(
  node: yay.Node,
  metadata: openapi.SchemaMetadata,
  path: String,
  index: LocationIndex,
) -> Result(SchemaObject, Diagnostic) {
  let #(minimum, exclusive_minimum) =
    parse_bound(
      node,
      "minimum",
      "exclusiveMinimum",
      parser_value.optional_float,
    )
  let #(maximum, exclusive_maximum) =
    parse_bound(
      node,
      "maximum",
      "exclusiveMaximum",
      parser_value.optional_float,
    )
  let multiple_of = parser_value.optional_float(node, "multipleOf")
  use _ <- result.try(check_strictly_positive_float(
    multiple_of,
    "multipleOf",
    path,
    index,
  ))
  use _ <- result.map(check_min_le_max_float(
    minimum,
    maximum,
    "minimum",
    "maximum",
    path,
    index,
  ))
  NumberSchema(
    metadata:,
    format: parser_value.optional_string(node, "format"),
    minimum:,
    maximum:,
    exclusive_minimum:,
    exclusive_maximum:,
    multiple_of:,
  )
}

/// Read one numeric bound as `#(inclusive, exclusive)`. OAS 3.0 expresses
/// an exclusive bound as a boolean companion to `minimum` / `maximum`
/// (`exclusiveMinimum: true` makes `minimum` a strict lower bound); OAS 3.1
/// expresses it as a number with no separate `minimum`. The numeric form
/// wins when present.
fn parse_bound(
  node: yay.Node,
  inclusive_key: String,
  exclusive_key: String,
  extract: fn(yay.Node, String) -> Option(number),
) -> #(Option(number), Option(number)) {
  let inclusive = extract(node, inclusive_key)
  let exclusive = extract(node, exclusive_key)
  let is_strict = parser_value.bool_default(node, exclusive_key, False)
  case exclusive, is_strict {
    None, True -> #(None, inclusive)
    None, False | Some(_), _ -> #(inclusive, exclusive)
  }
}

fn parse_array_schema(
  node: yay.Node,
  metadata: openapi.SchemaMetadata,
  path: String,
  index: LocationIndex,
) -> Result(SchemaObject, Diagnostic) {
  use items <- result.try(case yay.select_sugar(from: node, selector: "items") {
    Ok(items_node) -> parse_schema_ref(items_node, path <> ".items", index)
    _ ->
      Error(diagnostic.missing_field(
        path: path,
        field: "items",
        loc: location_index.lookup_field(index, path, "items"),
      ))
  })
  use #(min_items, max_items) <- result.map(parse_size_bounds(
    node,
    "minItems",
    "maxItems",
    path,
    index,
  ))
  ArraySchema(
    metadata:,
    items:,
    min_items:,
    max_items:,
    unique_items: parser_value.bool_default(node, "uniqueItems", False),
  )
}

/// The "required must be a subset of properties" check is left to a later
/// phase: at parse time we cannot see allOf / discriminator inheritance,
/// and real-world specs (openapi-generator samples among them) routinely
/// list inherited-property names under `required` while leaving the
/// explicit `properties` map narrow. Surfacing those as parse-time errors
/// creates false positives.
fn parse_object_schema(
  node: yay.Node,
  metadata: openapi.SchemaMetadata,
  path: String,
  index: LocationIndex,
) -> Result(SchemaObject, Diagnostic) {
  use properties <- result.try(
    parser_value.try_map_entries(node, "properties", fn(name, property) {
      parse_schema_ref(property, path <> "." <> name, index)
    }),
  )
  use additional_properties <- result.try(
    case yay.select_sugar(from: node, selector: "additionalProperties") {
      Ok(yay.NodeBool(True)) -> Ok(openapi.Untyped)
      Ok(yay.NodeBool(False)) -> Ok(openapi.Forbidden)
      Ok(value_node) ->
        parse_schema_ref(value_node, path <> ".additionalProperties", index)
        |> result.map(openapi.Typed)
      // Per JSON Schema, absent additionalProperties still permits extra
      // keys at runtime, but we surface them in generated types only when
      // the spec asks for them (true / schema).
      _ -> Ok(openapi.Unspecified)
    },
  )
  use #(min_properties, max_properties) <- result.map(parse_size_bounds(
    node,
    "minProperties",
    "maxProperties",
    path,
    index,
  ))
  ObjectSchema(
    metadata:,
    properties:,
    required: parser_value.string_list(node, "required"),
    additional_properties:,
    min_properties:,
    max_properties:,
  )
}

/// Parse the discriminator object of a union.
fn parse_discriminator(
  node: yay.Node,
  index: LocationIndex,
) -> Result(Discriminator, Diagnostic) {
  use property_name <- result.map(parser_yay_error.require_string(
    node,
    "discriminator",
    "propertyName",
    index,
  ))
  let mapping = case yay.extract_string_map(node, "mapping") {
    Ok(mapping) -> mapping
    _ -> dict.new()
  }
  Discriminator(property_name:, mapping:)
}

// Helpers that catch schema constraint violations at parse
// time, such as `multipleOf: 0` or `minLength: 10, maxLength: 5`, for
// which codegen would emit guards that are never satisfied. Each helper returns Ok(Nil) when
// the constraint holds and surfaces an invalid_value diagnostic
// otherwise.

/// Read a pair of size limits such as `minLength` / `maxLength`.
fn parse_size_bounds(
  node: yay.Node,
  min_field: String,
  max_field: String,
  path: String,
  index: LocationIndex,
) -> Result(#(Option(Int), Option(Int)), Diagnostic) {
  let min = parser_value.optional_int(node, min_field)
  let max = parser_value.optional_int(node, max_field)
  use _ <- result.try(check_non_negative(min, min_field, path, index))
  use _ <- result.try(check_non_negative(max, max_field, path, index))
  use _ <- result.map(check_min_le_max_int(
    min,
    max,
    min_field,
    max_field,
    path,
    index,
  ))
  #(min, max)
}

fn check_non_negative(
  value: Option(Int),
  field: String,
  path: String,
  index: LocationIndex,
) -> Result(Nil, Diagnostic) {
  case value {
    Some(n) if n < 0 ->
      Error(diagnostic.invalid_value(
        path: path <> "." <> field,
        detail: field
          <> " must be non-negative, got "
          <> int.to_string(n)
          <> ".",
        loc: location_index.lookup_field(index, path, field),
      ))
    _ -> Ok(Nil)
  }
}

fn check_strictly_positive_int(
  value: Option(Int),
  field: String,
  path: String,
  index: LocationIndex,
) -> Result(Nil, Diagnostic) {
  case value {
    Some(n) if n <= 0 ->
      Error(diagnostic.invalid_value(
        path: path <> "." <> field,
        detail: field
          <> " must be strictly greater than 0, got "
          <> int.to_string(n)
          <> ".",
        loc: location_index.lookup_field(index, path, field),
      ))
    _ -> Ok(Nil)
  }
}

fn check_strictly_positive_float(
  value: Option(Float),
  field: String,
  path: String,
  index: LocationIndex,
) -> Result(Nil, Diagnostic) {
  case value {
    Some(n) if n <=. 0.0 ->
      Error(diagnostic.invalid_value(
        path: path <> "." <> field,
        detail: field <> " must be strictly greater than 0.",
        loc: location_index.lookup_field(index, path, field),
      ))
    _ -> Ok(Nil)
  }
}

fn check_min_le_max_int(
  min: Option(Int),
  max: Option(Int),
  min_field: String,
  max_field: String,
  path: String,
  index: LocationIndex,
) -> Result(Nil, Diagnostic) {
  case min, max {
    Some(lo), Some(hi) if lo > hi ->
      Error(diagnostic.invalid_value(
        path: path,
        detail: min_field
          <> " ("
          <> int.to_string(lo)
          <> ") must be less than or equal to "
          <> max_field
          <> " ("
          <> int.to_string(hi)
          <> ").",
        loc: location_index.lookup(index, path),
      ))
    _, _ -> Ok(Nil)
  }
}

fn check_min_le_max_float(
  min: Option(Float),
  max: Option(Float),
  min_field: String,
  max_field: String,
  path: String,
  index: LocationIndex,
) -> Result(Nil, Diagnostic) {
  case min, max {
    Some(lo), Some(hi) if lo >. hi ->
      Error(diagnostic.invalid_value(
        path: path,
        detail: min_field
          <> " must be less than or equal to "
          <> max_field
          <> ".",
        loc: location_index.lookup(index, path),
      ))
    _, _ -> Ok(Nil)
  }
}
