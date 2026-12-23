/// Build IR modules from OpenAPI component schemas.
/// Converts schema definitions into IR declarations that ir_render can turn
/// into Gleam source text.  This replaces the direct string-concatenation
/// approach formerly used in types.gleam's generate_types function.
import gleam/bool
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import oaspec/internal/codegen/allof_merge.{type Merged, Merged}
import oaspec/internal/codegen/context.{type Context}
import oaspec/internal/codegen/import_analysis
import oaspec/internal/codegen/ir.{
  type Declaration, type Field, type Module, type Variant, EnumType, Field,
  RecordType, TypeAlias, UnionType, VariantDefault, VariantEmpty,
  VariantWithHeaders, VariantWithType, VariantWithTypeAndHeaders,
}
import oaspec/internal/codegen/schema_dispatch
import oaspec/internal/codegen/schema_utils
import oaspec/internal/openapi/dedup
import oaspec/internal/openapi/spec
import oaspec/internal/util/content_type
import oaspec/internal/util/http
import oaspec/internal/util/naming
import oaspec/openapi.{
  type Resolved, type SchemaObject, type SchemaRef, AllOfSchema, AnyOfSchema,
  ArraySchema, BooleanSchema, Forbidden, Inline, IntegerSchema, NumberSchema,
  ObjectSchema, OneOfSchema, Ref, Reference, StringSchema, Typed, Unspecified,
  Untyped, Value,
}

/// Build an IR Module for the types.gleam file from component schemas.
pub fn build_types_module(ctx: Context) -> Module {
  let schemas = context.component_schemas(ctx)

  // First pass: inline enum types from object properties
  let inline_enums =
    list.flat_map(schemas, fn(entry) {
      inline_enums_for_schema(entry.0, entry.1, ctx)
    })
  // Second pass: main type definitions
  let types =
    list.map(schemas, fn(entry) { type_def_decl(entry.0, entry.1, ctx) })

  ir.module(
    imports: compute_imports(schemas, ctx),
    declarations: list.flatten([inline_enums, types, anonymous_type_decls(ctx)]),
  )
}

/// Build an IR Module for the request_types.gleam file from operations.
/// Each operation with at least one parameter or a request body yields a
/// single `RecordType` declaration. Operations with neither parameters nor
/// body produce no declaration — matching the former string-builder
/// behavior that simply skipped them.
pub fn build_request_types_module(ctx: Context) -> Module {
  let operations = context.operations(ctx)
  ir.module(
    imports: compute_request_type_imports(operations, ctx),
    declarations: list.filter_map(operations, fn(operation) {
      request_type_decl(operation.operation_id, operation.operation)
    }),
  )
}

fn compute_request_type_imports(
  operations: List(context.AnalyzedOperation),
  ctx: Context,
) -> List(String) {
  let needs_option =
    import_analysis.operations_have_optional_params(operations)
    || import_analysis.operations_have_optional_body(operations)
  let needs_types = import_analysis.operations_need_typed_schemas(operations)
  let base_imports = case needs_types {
    True -> [context.config(ctx).package <> "/types"]
    False -> []
  }
  case needs_option {
    True -> ["gleam/option.{type Option}", ..base_imports]
    False -> base_imports
  }
}

fn request_type_decl(
  op_id: String,
  operation: openapi.Operation(Resolved),
) -> Result(Declaration, Nil) {
  case operation.parameters, operation.request_body {
    [], None -> Error(Nil)
    _, _ -> {
      let parameters = list.filter_map(operation.parameters, spec.value)
      let parameter_fields =
        list.map2(
          parameters,
          dedup.dedup_param_field_names(parameters),
          request_param_field,
        )
      let body_field = case operation.request_body {
        Some(Value(body)) -> [request_body_field(body, op_id)]
        Some(Ref(_)) | None -> []
      }
      Ok(ir.declaration(
        doc: operation.description,
        type_def: RecordType(
          name: naming.schema_to_type_name(op_id) <> "Request",
          fields: list.append(parameter_fields, body_field),
        ),
      ))
    }
  }
}

fn optional_unless(required: Bool, type_expr: String) -> String {
  use <- bool.guard(required, type_expr)
  "Option(" <> type_expr <> ")"
}

fn request_param_field(
  param: openapi.Parameter(Resolved),
  field_name: String,
) -> Field {
  let field_type = case param.payload {
    openapi.ParameterSchema(Inline(ArraySchema(items:, ..))) ->
      "List(" <> primitive_or_component_type(items) <> ")"
    openapi.ParameterSchema(schema_ref) ->
      primitive_or_component_type(schema_ref)
    openapi.ParameterContent(_) -> "String"
  }
  Field(
    name: field_name,
    type_expr: optional_unless(param.required, field_type),
  )
}

/// A primitive for an inline primitive schema, the component type for a
/// `$ref`, and `String` for every other shape.
fn primitive_or_component_type(schema_ref: SchemaRef) -> String {
  case schema_ref {
    Inline(IntegerSchema(..)) -> "Int"
    Inline(NumberSchema(..)) -> "Float"
    Inline(BooleanSchema(..)) -> "Bool"
    Reference(name:, ..) -> schema_dispatch.component_type(name)
    Inline(StringSchema(..))
    | Inline(ArraySchema(..))
    | Inline(ObjectSchema(..))
    | Inline(AllOfSchema(..))
    | Inline(OneOfSchema(..))
    | Inline(AnyOfSchema(..)) -> "String"
  }
}

fn request_body_field(
  rb: openapi.RequestBody(Resolved),
  op_id: String,
) -> Field {
  Field(
    name: "body",
    type_expr: optional_unless(rb.required, request_body_type(rb, op_id)),
  )
}

fn request_body_type(
  rb: openapi.RequestBody(Resolved),
  op_id: String,
) -> String {
  let content_entries = schema_utils.sorted_entries(rb.content)
  case content_entries {
    [#(media_type_name, media_type), ..] ->
      // An `application/octet-stream` request body is
      // raw bytes — the README's mode-specific table promises
      // `BitArray`, the client wraps it in `transport.BytesBody`
      // (which expects `BitArray`), and forcing it through `String`
      // means arbitrary binary payloads cannot round-trip. The
      // response side already does this correctly via
      // `response_inner_type` above; mirror that for the request.
      case content_type.from_string(media_type_name) {
        content_type.ApplicationOctetStream | content_type.Wildcard ->
          "BitArray"
        content_type.ApplicationJson
        | content_type.TextPlain
        | content_type.MultipartFormData
        | content_type.FormUrlEncoded
        | content_type.ApplicationXml
        | content_type.TextXml
        | content_type.UnsupportedContentType(_) ->
          case media_type.schema {
            Some(Reference(name:, ..)) -> schema_dispatch.component_type(name)
            Some(Inline(schema_obj)) ->
              inline_request_body_type(schema_obj, op_id)
            None -> "String"
          }
      }
    [] -> "String"
  }
}

/// Build an IR Module for the response_types.gleam file from operations.
/// Each operation with at least one response yields a `UnionType`
/// declaration whose variants correspond to HTTP status codes. Variant
/// payloads follow the same rules the former string-builder applied:
/// empty responses become `VariantEmpty`; text/XML/octet-stream bodies
/// become `VariantWithType("String")`; JSON (and other structured) bodies
/// become `VariantWithType(<qualified schema type>)`.
pub fn build_response_types_module(ctx: Context) -> Module {
  let operations = context.operations(ctx)
  let headers = list.flat_map(operations, response_header_records)
  let option_import = case list.any(headers, has_optional_field) {
    True -> ["gleam/option.{type Option}"]
    False -> []
  }
  let types_import = case responses_need_types_import(operations) {
    True -> [context.config(ctx).package <> "/types"]
    False -> []
  }
  let responses =
    list.filter_map(operations, fn(operation) {
      response_type_decl(operation.operation_id, operation.operation)
    })
  let header_types =
    list.map(headers, fn(headers) {
      ir.declaration(
        doc: None,
        type_def: RecordType(name: headers.0, fields: headers.1),
      )
    })
  ir.module(
    imports: list.append(option_import, types_import),
    declarations: list.append(responses, header_types),
  )
}

/// The name and the fields of the headers record of every response that
/// declares headers.
fn response_header_records(
  operation: context.AnalyzedOperation,
) -> List(#(String, List(Field))) {
  let context.AnalyzedOperation(op_id, operation, _path, _method) = operation
  let type_name = naming.schema_to_type_name(op_id) <> "Response"
  http.sort_response_entries(dict.to_list(operation.responses))
  |> list.filter_map(fn(entry) {
    let #(status_code, ref_or) = entry
    use response <- result.try(spec.value(ref_or))
    case schema_utils.sorted_entries(response.headers) {
      [] -> Error(Nil)
      headers -> {
        let fields =
          list.map(headers, fn(entry) {
            let #(name, header) = entry
            Field(
              name: naming.to_snake_case(name),
              type_expr: optional_unless(
                header.required,
                header_schema_to_type(header.schema),
              ),
            )
          })
        Ok(#(
          type_name <> http.status_code_suffix(status_code) <> "Headers",
          fields,
        ))
      }
    }
  })
}

/// The Gleam type of a response header field: a primitive for an inline
/// primitive schema, the component type for a `$ref`, and `String` for
/// every other shape.
pub fn header_schema_to_type(
  schema_opt: option.Option(openapi.SchemaRef),
) -> String {
  case schema_opt {
    Some(schema_ref) -> primitive_or_component_type(schema_ref)
    None -> "String"
  }
}

/// Check if any response header record has optional fields.
fn has_optional_field(record: #(String, List(Field))) -> Bool {
  list.any(record.1, fn(field) {
    string.starts_with(field.type_expr, "Option(")
  })
}

fn responses_need_types_import(
  operations: List(context.AnalyzedOperation),
) -> Bool {
  use operation <- list.any(operations)
  use ref_or <- list.any(dict.values(operation.operation.responses))
  case ref_or {
    Value(response) ->
      case dict.to_list(response.content) {
        [#(media_type_name, openapi.MediaType(schema: Some(schema_ref), ..))] ->
          carries_schema_type(media_type_name)
          && refers_to_types_module(schema_ref)
        _ -> False
      }
    Ref(_) -> False
  }
}

/// Text, XML and binary responses reach the handler as `String` or
/// `BitArray`, whatever their schema says.
fn carries_schema_type(media_type_name: String) -> Bool {
  case content_type.from_string(media_type_name) {
    content_type.TextPlain
    | content_type.ApplicationXml
    | content_type.TextXml
    | content_type.ApplicationOctetStream
    | content_type.Wildcard -> False
    content_type.ApplicationJson
    | content_type.MultipartFormData
    | content_type.FormUrlEncoded
    | content_type.UnsupportedContentType(_) -> True
  }
}

fn refers_to_types_module(schema_ref: SchemaRef) -> Bool {
  case schema_ref {
    Reference(..)
    | Inline(ArraySchema(items: Reference(..), ..))
    | Inline(ObjectSchema(..))
    | Inline(OneOfSchema(..))
    | Inline(AnyOfSchema(..))
    | Inline(AllOfSchema(..)) -> True
    Inline(ArraySchema(items: Inline(_), ..))
    | Inline(StringSchema(..))
    | Inline(IntegerSchema(..))
    | Inline(NumberSchema(..))
    | Inline(BooleanSchema(..)) -> False
  }
}

fn response_type_decl(
  op_id: String,
  operation: openapi.Operation(Resolved),
) -> Result(Declaration, Nil) {
  let type_name = naming.schema_to_type_name(op_id) <> "Response"
  case http.sort_response_entries(dict.to_list(operation.responses)) {
    [] -> Error(Nil)
    responses -> {
      let variants =
        list.filter_map(responses, fn(entry) {
          let #(status_code, ref_or) = entry
          spec.value(ref_or)
          |> result.map(response_variant(type_name, op_id, status_code, _))
        })
      Ok(ir.declaration(
        doc: None,
        type_def: UnionType(name: type_name, variants:),
      ))
    }
  }
}

fn response_variant(
  type_name: String,
  op_id: String,
  status_code: openapi.HttpStatusCode,
  response: openapi.Response(Resolved),
) -> Variant {
  let name = type_name <> http.status_code_suffix(status_code)
  // When the response declares headers, the variant carries
  // an additional typed headers record so handlers can supply values
  // and the router can serialise them onto the wire.
  let headers_type = case dict.is_empty(response.headers) {
    True -> None
    False -> Some(name <> "Headers")
  }
  let inner_type =
    response_inner_type(
      schema_utils.sorted_entries(response.content),
      status_code,
      op_id,
    )
  // The OpenAPI `default` response is the catch-all for
  // status codes not declared explicitly. The `VariantDefault`
  // shape adds a leading `Int` field that the router and client
  // decoder both pass through, so a handler can surface
  // 401/403/404/... through the default branch.
  case status_code, inner_type, headers_type {
    openapi.DefaultStatus, _, _ ->
      VariantDefault(name:, inner_type:, headers_type:)
    _, Some(inner_type), Some(headers_type) ->
      VariantWithTypeAndHeaders(name:, inner_type:, headers_type:)
    _, Some(inner_type), None -> VariantWithType(name:, inner_type:)
    _, None, Some(headers_type) -> VariantWithHeaders(name:, headers_type:)
    _, None, None -> VariantEmpty(name:)
  }
}

/// Resolve a response's `content` entries to the body type that the
/// generated variant carries, or `None` for empty responses. Extracted
/// from `response_variant` so the DefaultStatus dispatch can
/// reuse the same per-content-type logic.
fn response_inner_type(
  content_entries: List(#(String, openapi.MediaType)),
  status_code: openapi.HttpStatusCode,
  op_id: String,
) -> option.Option(String) {
  case content_entries {
    [] -> None
    [_, _, ..] -> Some("String")
    [#(media_type_name, media_type)] -> {
      use schema_ref <- option.map(media_type.schema)
      case content_type.from_string(media_type_name) {
        content_type.TextPlain
        | content_type.ApplicationXml
        | content_type.TextXml -> "String"
        // Binary response payloads ride a BitArray variant
        // so handlers can produce real bytes instead of forcing the
        // payload through `String`. */* shares the same
        // path; wildcard responses are handed back as raw BitArray.
        content_type.ApplicationOctetStream | content_type.Wildcard ->
          "BitArray"
        content_type.ApplicationJson
        | content_type.MultipartFormData
        | content_type.FormUrlEncoded
        | content_type.UnsupportedContentType(_) ->
          schema_ref_to_type_qualified(
            schema_ref,
            op_id,
            "Response" <> http.status_code_suffix(status_code),
          )
      }
    }
  }
}

fn schema_ref_to_type_qualified(
  ref: SchemaRef,
  op_id: String,
  suffix: String,
) -> String {
  case ref {
    Inline(schema_obj) ->
      schema_to_gleam_type_qualified(schema_obj, op_id, suffix)
    Reference(name:, ..) -> schema_dispatch.component_type(name)
  }
}

fn schema_to_gleam_type_qualified(
  schema_obj: SchemaObject,
  op_id: String,
  suffix: String,
) -> String {
  let anonymous_type = schema_dispatch.component_type(op_id) <> suffix
  case schema_obj {
    ArraySchema(items: Reference(name:, ..), ..) ->
      "List(" <> schema_dispatch.component_type(name) <> ")"
    ObjectSchema(..) | AllOfSchema(..) -> anonymous_type
    OneOfSchema(schemas:, ..) | AnyOfSchema(schemas:, ..) ->
      case schema_utils.all_references(schemas) {
        True -> anonymous_type
        False -> schema_dispatch.schema_type(schema_obj)
      }
    ArraySchema(items: Inline(_), ..)
    | StringSchema(..)
    | IntegerSchema(..)
    | NumberSchema(..)
    | BooleanSchema(..) -> schema_dispatch.schema_type(schema_obj)
  }
}

fn inline_request_body_type(schema_obj: SchemaObject, op_id: String) -> String {
  case schema_obj {
    ObjectSchema(..) | AllOfSchema(..) ->
      schema_dispatch.component_type(op_id) <> "RequestBody"
    StringSchema(..)
    | IntegerSchema(..)
    | NumberSchema(..)
    | BooleanSchema(..) -> schema_dispatch.schema_base_type(schema_obj)
    ArraySchema(..) | OneOfSchema(..) | AnyOfSchema(..) ->
      schema_dispatch.schema_type(schema_obj)
  }
}

// ---------------------------------------------------------------------------
// Imports
// ---------------------------------------------------------------------------

fn compute_imports(
  schemas: List(#(String, SchemaRef)),
  ctx: Context,
) -> List(String) {
  let any_schema = fn(check) {
    list.any(schemas, fn(entry: #(String, SchemaRef)) { check(entry.1) })
  }
  let needs_dict =
    any_schema(schema_utils.schema_has_additional_properties(_, ctx))
  let needs_dynamic =
    any_schema(schema_utils.schema_has_untyped_additional_properties(_, ctx))
  let needs_option =
    any_schema(fn(schema_ref) {
      case schema_ref {
        Inline(AnyOfSchema(..)) -> True
        _ -> schema_utils.schema_has_optional_fields(schema_ref, ctx)
      }
    })
  import_analysis.needed_modules([
    #(needs_dict, "gleam/dict.{type Dict}"),
    #(needs_dynamic, "gleam/dynamic.{type Dynamic}"),
    #(needs_option, "gleam/option.{type Option}"),
  ])
}

// ---------------------------------------------------------------------------
// Inline enums
// ---------------------------------------------------------------------------

fn inline_enums_for_schema(
  parent_name: String,
  schema_ref: SchemaRef,
  ctx: Context,
) -> List(Declaration) {
  case schema_ref {
    Inline(ObjectSchema(properties:, required:, ..)) ->
      inline_enums_from_properties(parent_name, properties, required, ctx)
    Inline(AllOfSchema(metadata:, schemas:)) ->
      inline_enums_for_schema(
        parent_name,
        Inline(allof_merge.object(allof_merge.merge(metadata, schemas, ctx))),
        ctx,
      )
    _ -> []
  }
}

fn inline_enums_from_properties(
  parent_name: String,
  properties: dict.Dict(String, SchemaRef),
  required: List(String),
  ctx: Context,
) -> List(Declaration) {
  use #(prop_name, prop_ref) <- list.filter_map(schema_utils.sorted_entries(
    properties,
  ))
  // A required property whose schema is an inline
  // string-enum with exactly one allowed value is fully determined
  // — the dispatching union variant or the single legal wire value
  // already carries the choice. Skip emitting a tautological
  // one-variant `*Kind` enum for it.
  case
    schema_utils.constant_property_value(prop_ref, prop_name, required),
    prop_ref
  {
    None, Inline(StringSchema(metadata:, enum_values: [_, ..] as values, ..)) -> {
      let type_name = inline_enum_type_name_for(parent_name, prop_name, ctx)
      Ok(enum_decl(type_name, metadata, values, ctx))
    }
    _, _ -> Error(Nil)
  }
}

fn enum_decl(
  type_name: String,
  metadata: openapi.SchemaMetadata,
  enum_values: List(String),
  ctx: Context,
) -> Declaration {
  ir.declaration(
    doc: metadata.description,
    type_def: EnumType(
      name: type_name,
      variants: enum_variant_names(type_name, enum_values, ctx),
    ),
  )
}

/// The variant names of an enum type, in the order of `enum_values`.
pub fn enum_variant_names(
  type_name: String,
  enum_values: List(String),
  ctx: Context,
) -> List(String) {
  use suffix <- list.map(dedup.dedup_enum_variants(enum_values))
  naming.dedup_enum_variant_name(
    naming.schema_to_type_name(type_name) <> suffix,
    context.component_type_names(ctx),
  )
}

// ---------------------------------------------------------------------------
// Main type definitions
// ---------------------------------------------------------------------------

fn type_def_decl(
  name: String,
  schema_ref: SchemaRef,
  ctx: Context,
) -> Declaration {
  let type_name = naming.schema_to_type_name(name)
  case schema_ref {
    Inline(schema) -> schema_type_decl(type_name, name, schema, ctx)
    Reference(name: target, ..) ->
      ir.declaration(
        doc: None,
        type_def: TypeAlias(
          name: type_name,
          target: naming.schema_to_type_name(target),
        ),
      )
  }
}

fn schema_type_decl(
  type_name: String,
  raw_name: String,
  schema: SchemaObject,
  ctx: Context,
) -> Declaration {
  case schema {
    ObjectSchema(metadata:, properties:, required:, additional_properties:, ..) ->
      record_decl(
        type_name,
        raw_name,
        allof_merge.from_object(
          metadata,
          properties,
          required,
          additional_properties,
        ),
        ctx,
      )

    StringSchema(metadata:, enum_values: [_, ..] as enum_values, ..) ->
      enum_decl(type_name, metadata, enum_values, ctx)

    OneOfSchema(metadata:, schemas:, ..) ->
      union_decl(type_name, metadata.description, schemas)

    AnyOfSchema(metadata:, schemas:, ..) -> {
      let fields =
        list.map(schemas, fn(schema_ref) {
          let variant_type = schema_ref_to_type(schema_ref)
          Field(
            name: naming.to_snake_case(variant_type),
            type_expr: "Option(" <> variant_type <> ")",
          )
        })
      ir.declaration(
        doc: metadata.description,
        type_def: RecordType(name: type_name, fields:),
      )
    }

    AllOfSchema(metadata:, schemas:) ->
      record_decl(
        type_name,
        raw_name,
        allof_merge.merge(metadata, schemas, ctx),
        ctx,
      )

    StringSchema(enum_values: [], ..)
    | IntegerSchema(..)
    | NumberSchema(..)
    | BooleanSchema(..)
    | ArraySchema(..) ->
      ir.declaration(
        doc: None,
        type_def: TypeAlias(
          name: type_name,
          target: schema_dispatch.schema_type(schema),
        ),
      )
  }
}

/// The record of an object schema, with a field for each union of an allOf.
fn record_decl(
  type_name: String,
  raw_name: String,
  object: Merged,
  ctx: Context,
) -> Declaration {
  let Merged(
    metadata:,
    properties:,
    required:,
    additional_properties:,
    unions:,
    ..,
  ) = object
  let union_fields =
    list.map(unions, fn(union) {
      Field(
        name: union.field_name,
        type_expr: naming.schema_to_type_name(union.name),
      )
    })
  ir.declaration(
    doc: metadata.description,
    type_def: RecordType(
      name: type_name,
      fields: list.flatten([
        property_fields(raw_name, properties, required, ctx),
        union_fields,
        additional_properties_field(additional_properties),
      ]),
    ),
  )
}

/// One variant per oneOf branch, named after the type it wraps.
fn union_decl(
  type_name: String,
  doc: option.Option(String),
  schemas: List(SchemaRef),
) -> Declaration {
  let variants =
    list.map(schemas, fn(schema_ref) {
      let inner_type = schema_ref_to_type(schema_ref)
      VariantWithType(name: type_name <> inner_type, inner_type:)
    })
  ir.declaration(doc:, type_def: UnionType(name: type_name, variants:))
}

fn property_fields(
  raw_name: String,
  properties: dict.Dict(String, SchemaRef),
  required: List(String),
  ctx: Context,
) -> List(Field) {
  // Drop constant properties (required, inline,
  // single-value string enums) from the generated record. The
  // value is fixed at codegen time, so encoder emits the literal
  // and decoder validates it — keeping the field would force
  // every constructor call to restate `kind: KindOnly`.
  let properties =
    schema_utils.sorted_entries(properties)
    |> list.filter(fn(property) {
      schema_utils.constant_property_value(property.1, property.0, required)
      == None
    })
  let field_names =
    dedup.dedup_property_names(list.map(properties, fn(entry) { entry.0 }))
  use #(name, schema_ref), field_name <- list.map2(properties, field_names)
  let field_type =
    schema_ref_to_type_with_inline_enum(schema_ref, raw_name, name, ctx)
  let is_nullable = schema_utils.schema_ref_is_nullable(schema_ref, ctx)
  // For an inline nullable schema, `field_type`
  // already includes the `Option(...)` wrapper (added inside
  // `schema_dispatch.schema_type`). For a $ref to a nullable
  // schema (which `hoist` produces for any non-trivial inline
  // shape, e.g. a `nullable: true` object with
  // `additionalProperties: ...`), the type renderer drops the
  // Option, but the matching decoder/encoder treat the field
  // as `Option(T)`, so wrap it here.
  let type_expr = case schema_ref, is_nullable {
    Reference(..), True -> "Option(" <> field_type <> ")"
    Inline(_), True -> field_type
    _, False -> optional_unless(list.contains(required, name), field_type)
  }
  Field(name: field_name, type_expr:)
}

/// The spec has to opt in to the field: Forbidden (explicit false) and
/// Unspecified (key absent) both suppress it; the latter avoids
/// constructor-noise on closed-object schemas.
fn additional_properties_field(
  additional_properties: openapi.AdditionalProperties,
) -> List(Field) {
  let field = fn(value_type) {
    Field(
      name: "additional_properties",
      type_expr: "Dict(String, " <> value_type <> ")",
    )
  }
  case additional_properties {
    Typed(schema_ref) -> [field(schema_ref_to_type(schema_ref))]
    Untyped -> [field("Dynamic")]
    Forbidden | Unspecified -> []
  }
}

// ---------------------------------------------------------------------------
// Anonymous types from operations
// ---------------------------------------------------------------------------

fn anonymous_type_decls(ctx: Context) -> List(Declaration) {
  use operation <- list.flat_map(context.operations(ctx))
  let context.AnalyzedOperation(op_id, operation, _path, _method) = operation
  let responses =
    schema_utils.inline_response_schemas(operation, ctx)
    |> list.filter_map(fn(entry) {
      let #(status_code, schema_obj) = entry
      let suffix = "Response" <> http.status_code_suffix(status_code)
      anonymous_type_for_schema(op_id, suffix, schema_obj, ctx)
    })
  let request_body =
    schema_utils.inline_request_body_schema(operation, ctx)
    |> option.to_result(Nil)
    |> result.try(anonymous_type_for_schema(op_id, "RequestBody", _, ctx))
  case request_body {
    Ok(request_body) -> list.append(responses, [request_body])
    Error(Nil) -> responses
  }
}

fn anonymous_type_for_schema(
  op_id: String,
  suffix: String,
  schema_obj: SchemaObject,
  ctx: Context,
) -> Result(Declaration, Nil) {
  let type_name = naming.schema_to_type_name(op_id) <> suffix
  let raw_name = op_id <> "_" <> suffix
  case schema_obj {
    ObjectSchema(..) | AnyOfSchema(..) | AllOfSchema(..) ->
      Ok(schema_type_decl(type_name, raw_name, schema_obj, ctx))
    OneOfSchema(schemas:, ..) ->
      case schema_utils.all_references(schemas) {
        True -> Ok(union_decl(type_name, None, schemas))
        False -> Error(Nil)
      }
    StringSchema(..)
    | IntegerSchema(..)
    | NumberSchema(..)
    | BooleanSchema(..)
    | ArraySchema(..) -> Error(Nil)
  }
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn schema_ref_to_type_with_inline_enum(
  ref: SchemaRef,
  parent_name: String,
  prop_name: String,
  ctx: Context,
) -> String {
  case ref {
    // Inline string-enum properties produce a per-property
    // enum type and a bare type expression. When the spec also marks
    // the property `nullable: true`, the surrounding record wraps it
    // through `is_already_optional` — but that path assumes the type
    // expression already contains the `Option(...)` wrapper (matching
    // what `schema_dispatch.schema_type` returns for non-enum inline
    // schemas). Wrap explicitly here so the type, decoder, and
    // encoder agree on `Option(EnumType)`.
    Inline(StringSchema(metadata:, enum_values:, ..)) if enum_values != [] -> {
      let base = inline_enum_type_name_for(parent_name, prop_name, ctx)
      case metadata.nullable {
        True -> "Option(" <> base <> ")"
        False -> base
      }
    }
    _ -> schema_ref_to_type(ref)
  }
}

/// Resolve the disambiguated inline-enum type name for
/// `<parent_name>.<prop_name>` against the current context's component
/// schema names. Returns the bare `<Parent><Prop>` PascalCase concat
/// when no collision exists, or a numerically-suffixed variant
/// (`<Parent><Prop>2`, `<Parent><Prop>3`, …) when a component schema
/// already maps to the same Gleam type name.
///
/// Reads the precomputed `component_type_names` set on `Context` so
/// the collision check is O(log N) and the per-spec
/// `schema_to_type_name` mapping work happens exactly once.
pub fn inline_enum_type_name_for(
  parent_name: String,
  prop_name: String,
  ctx: Context,
) -> String {
  naming.inline_enum_type_name(
    parent_name,
    prop_name,
    context.component_type_names(ctx),
  )
}

fn schema_ref_to_type(ref: SchemaRef) -> String {
  case ref {
    Inline(s) -> schema_dispatch.schema_type(s)
    Reference(name:, ..) -> naming.schema_to_type_name(name)
  }
}
