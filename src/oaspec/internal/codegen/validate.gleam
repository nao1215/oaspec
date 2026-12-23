import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/regexp
import gleam/string
import oaspec/config
import oaspec/internal/codegen/allof_union
import oaspec/internal/codegen/context.{type Context}
import oaspec/internal/codegen/schema_utils
import oaspec/internal/openapi/diagnostic
import oaspec/internal/openapi/spec
import oaspec/internal/util/content_type
import oaspec/internal/util/http
import oaspec/internal/util/naming
import oaspec/openapi.{
  type Diagnostic, type Resolved, type SchemaObject, type SchemaRef, AllOfSchema,
  AnyOfSchema, ArraySchema, BooleanSchema, Forbidden, Inline, IntegerSchema,
  NumberSchema, ObjectSchema, OneOfSchema, Reference, StringSchema, Typed,
  Unspecified, Untyped,
}

/// Validate the parsed spec for unsupported patterns.
/// Returns a list of errors; empty list means validation passed.
///
/// operationId uniqueness is enforced here with a hard error:
/// silently renaming duplicates would mutate the generated public API
/// surface without telling the user, which is worse than failing the spec.
pub fn validate(ctx: Context) -> List(Diagnostic) {
  let operations = context.operations(ctx)
  // A spec may declare both `Foo` and `FooList` (Kubernetes and Stripe
  // do); the codegen names the synthetic `List(Foo)` decoder
  // `decode_foo_list_items` in that case (see
  // `naming.synthetic_list_suffix`), so no collision check is needed.
  list.flatten([
    list.flat_map(operations, validate_operation(_, ctx)),
    validate_unique_operation_ids(operations),
    validate_component_schemas(ctx),
    validate_allof_unions(ctx),
    validate_unique_schema_names(ctx),
    validate_security_schemes(ctx, operations),
  ])
}

/// Fail the spec if two operations end up sharing an operationId, either
/// literally or after snake_case conversion to the generated function
/// name. Returns one diagnostic per distinct colliding name, listing all
/// `METHOD /path` sites that claimed it.
fn validate_unique_operation_ids(
  operations: List(context.AnalyzedOperation),
) -> List(Diagnostic) {
  let sites_by = fn(to_key: fn(String) -> String) {
    list.map(operations, fn(entry) {
      let context.AnalyzedOperation(op_id, _operation, path, method) = entry
      let site = string.uppercase(spec.method_to_string(method)) <> " " <> path
      #(to_key(op_id), site)
    })
    |> group_values
  }
  let literal = sites_by(fn(op_id) { op_id })
  let literal_errors =
    list.filter_map(dict.to_list(literal), fn(entry) {
      case entry {
        #(op_id, [_, _, ..] as sites) ->
          Ok(duplicate_operation_id_diagnostic(op_id, sites))
        _ -> Error(Nil)
      }
    })

  // A spec with "listItems" and "list_items" has no literal collision but
  // generates two functions called `list_items/N` — catch that too.
  // Skip cases where every site is already covered by a literal-duplicate
  // diagnostic (same sites, same name), to avoid emitting two diagnostics
  // for the same root cause.
  let function_errors =
    dict.to_list(sites_by(naming.operation_to_function_name))
    |> list.filter_map(fn(entry) {
      case entry {
        #(fn_name, [_, _, ..] as sites) ->
          case dict.get(literal, fn_name) == Ok(sites) {
            True -> Error(Nil)
            False -> Ok(duplicate_function_name_diagnostic(fn_name, sites))
          }
        _ -> Error(Nil)
      }
    })

  list.append(literal_errors, function_errors)
}

/// The values of each key, in the order they appear.
fn group_values(
  entries: List(#(String, String)),
) -> Dict(String, List(String)) {
  // Accumulate each list in reverse (prepend is O(1)), so a large spec that
  // collides many names under the same key stays O(N).
  list.fold(entries, dict.new(), fn(groups, entry) {
    use values <- dict.upsert(groups, entry.0)
    [entry.1, ..option.unwrap(values, [])]
  })
  |> dict.map_values(fn(_key, values) { list.reverse(values) })
}

fn duplicate_operation_id_diagnostic(
  op_id: String,
  sites: List(String),
) -> Diagnostic {
  diagnostic.invalid_value(
    path: "paths.*.operationId",
    detail: "Duplicate operationId '"
      <> op_id
      <> "' found on: "
      <> string.join(sites, ", ")
      <> ". operationId must be unique across the entire spec; "
      <> "rename one of the operations to keep the generated API stable.",
    loc: openapi.NoSourceLoc,
  )
}

fn duplicate_function_name_diagnostic(
  fn_name: String,
  sites: List(String),
) -> Diagnostic {
  diagnostic.invalid_value(
    path: "paths.*.operationId",
    detail: "operationIds that normalize to the same generated function name '"
      <> fn_name
      <> "' found on: "
      <> string.join(sites, ", ")
      <> ". oaspec converts operationIds to snake_case, so values like "
      <> "'listItems' and 'list_items' collide; rename one of them.",
    loc: openapi.NoSourceLoc,
  )
}

/// Validate an operation for unsupported patterns.
fn validate_operation(
  operation: context.AnalyzedOperation,
  ctx: Context,
) -> List(Diagnostic) {
  let context.AnalyzedOperation(op_id, operation, path, _method) = operation
  // All refs are guaranteed to be resolved by this point
  let params = list.map(operation.parameters, spec.unwrap_ref)
  let body_errors = case operation.request_body {
    Some(body) -> validate_request_body(op_id, spec.unwrap_ref(body), ctx)
    None -> []
  }
  let missing_responses_errors = case dict.is_empty(operation.responses) {
    True -> [
      validation_error(
        op_id,
        "Operation has no responses defined. OpenAPI 3.x requires at least one response.",
        "Add at least one response (e.g., '200': { description: ok }) to this operation.",
      ),
    ]
    False -> []
  }
  list.flatten([
    validate_path_template_params(op_id, path, params),
    list.flat_map(params, validate_parameter(op_id, _, ctx)),
    body_errors,
    validate_responses(op_id, operation.responses, ctx),
    missing_responses_errors,
  ])
}

fn validation_error(path: String, detail: String, hint: String) -> Diagnostic {
  diagnostic.validation_error_both(path:, detail:, hint: Some(hint))
}

fn server_error(path: String, detail: String, hint: String) -> Diagnostic {
  diagnostic.validation_error_server(path:, detail:, hint: Some(hint))
}

/// Run a check that only applies when server code is generated.
fn when_server(
  ctx: Context,
  check: fn() -> List(Diagnostic),
) -> List(Diagnostic) {
  case context.config(ctx).mode {
    config.Client -> []
    config.Server | config.Both -> check()
  }
}

/// The object a schema or `$ref` stands for; None when there is no schema
/// or the `$ref` does not resolve, which has a diagnostic of its own.
fn resolve_optional(
  schema_ref: Option(SchemaRef),
  ctx: Context,
) -> Option(SchemaObject) {
  use schema_ref <- option.then(schema_ref)
  context.resolve_schema_ref(schema_ref, ctx) |> option.from_result
}

/// Validate that all {param} templates in the path have a corresponding
/// path parameter definition. Reports unbound templates that would produce
/// invalid generated code with literal {param} in URLs.
fn validate_path_template_params(
  op_id: String,
  path: String,
  params: List(openapi.Parameter(Resolved)),
) -> List(Diagnostic) {
  let defined_names =
    list.filter(params, fn(param) { param.in_ == openapi.InPath })
    |> list.map(fn(param) { param.name })
  let defined = case defined_names {
    [] -> ""
    names -> " Defined path parameters: " <> string.join(names, ", ") <> "."
  }
  extract_path_template_names(path)
  |> list.filter(fn(name) { !list.contains(defined_names, name) })
  |> list.map(fn(name) {
    validation_error(
      op_id <> ".path",
      "Path template parameter '{"
        <> name
        <> "}' in '"
        <> path
        <> "' has no corresponding parameter definition.",
      "Add a parameter definition with 'in: path' for this variable, or remove it from the path template."
        <> defined,
    )
  })
}

/// Extract parameter names from path template, e.g. "/items/{id}" -> ["id"].
fn extract_path_template_names(path: String) -> List(String) {
  // nolint: assert_ok_pattern -- compile-time constant regex literal cannot fail to parse
  let assert Ok(re) = regexp.from_string("\\{([^}]+)\\}")
    as "the path template placeholder regex literal compiles"
  regexp.scan(re, path)
  |> list.filter_map(fn(match) {
    case match.submatches {
      [Some(name)] -> Ok(name)
      _ -> Error(Nil)
    }
  })
}

/// Validate a parameter for unsupported serialization styles.
/// Supported: form (default), deepObject (query+object), exploded array,
/// pipeDelimited / spaceDelimited (query+array only).
/// Unsupported: matrix, label.
fn validate_parameter(
  op_id: String,
  param: openapi.Parameter(Resolved),
  ctx: Context,
) -> List(Diagnostic) {
  let path = op_id <> ".parameters." <> param.name
  let schema_obj = resolve_optional(spec.parameter_schema(param), ctx)
  let style_errors = case param.style {
    Some(openapi.MatrixStyle) | Some(openapi.LabelStyle) -> [
      validation_error(
        path,
        "Parameter style is not supported. Supported styles: form, simple, deepObject, pipeDelimited, spaceDelimited.",
        "Use style 'form', 'simple', 'deepObject', 'pipeDelimited', or 'spaceDelimited' instead.",
      ),
    ]
    Some(openapi.PipeDelimitedStyle) ->
      validate_delimited_style(path, param, schema_obj, "pipeDelimited")
    Some(openapi.SpaceDelimitedStyle) ->
      validate_delimited_style(path, param, schema_obj, "spaceDelimited")
    Some(openapi.FormStyle)
    | Some(openapi.SimpleStyle)
    | Some(openapi.DeepObjectStyle)
    | None -> []
  }
  let content_errors = case param.payload {
    openapi.ParameterContent(_) -> [
      validation_error(
        path,
        "Parameters using 'content' instead of 'schema' are not supported.",
        "Replace the 'content' field with a 'schema' field in the parameter definition.",
      ),
    ]
    openapi.ParameterSchema(_) -> []
  }
  list.flatten([
    style_errors,
    content_errors,
    // Object/complex schemas in query/header/cookie params require deepObject
    // style. Without it, codegen cannot stringify the value and falls through
    // to raw variable name, producing invalid generated code.
    validate_complex_param_schema(path, param, schema_obj, ctx),
    validate_array_param_items(path, param, schema_obj, ctx),
    validate_server_deep_object_param(path, param, schema_obj, ctx),
  ])
}

/// Validate pipeDelimited / spaceDelimited parameter styles.
/// Both are only meaningful for array-typed query parameters; reject elsewhere.
fn validate_delimited_style(
  path: String,
  param: openapi.Parameter(Resolved),
  schema_obj: Option(SchemaObject),
  style_name: String,
) -> List(Diagnostic) {
  let location_errors = case param.in_ {
    openapi.InQuery -> []
    openapi.InPath | openapi.InHeader | openapi.InCookie -> [
      validation_error(
        path,
        "Parameter style '"
          <> style_name
          <> "' is only supported for 'in: query'.",
        "Move this parameter to 'in: query' or switch to a style valid for its location.",
      ),
    ]
  }
  let schema_errors = case schema_obj {
    Some(ArraySchema(..)) -> []
    _ -> [
      validation_error(
        path,
        "Parameter style '" <> style_name <> "' requires an array schema.",
        "Change the schema to 'type: array' or switch to style 'form'.",
      ),
    ]
  }
  list.append(location_errors, schema_errors)
}

/// Array items without a string form have no wire format in a header or a
/// cookie. In a query the client sends the array as JSON
/// (`<param>=<JSON array string>`, the same shape used for form-urlencoded
/// composite fields), but the server decoder still requires primitive items.
fn validate_array_param_items(
  path: String,
  param: openapi.Parameter(Resolved),
  schema_obj: Option(SchemaObject),
  ctx: Context,
) -> List(Diagnostic) {
  let has_complex_items = case schema_obj {
    Some(ArraySchema(items:, ..)) ->
      !schema_utils.resolves_to_primitive(items, ctx)
    _ -> False
  }
  let single_value_error = fn(location) {
    validation_error(
      path,
      location
        <> " array parameters are only supported for primitive items (string, integer, number, boolean), whether inline or via $ref.",
      "Replace the item schema with a primitive type (string, integer, number, boolean).",
    )
  }
  case has_complex_items, param.in_ {
    False, _ | True, openapi.InPath -> []
    True, openapi.InQuery -> {
      use <- when_server(ctx)
      [
        server_error(
          path,
          "Query array parameters are only supported for primitive items (string, integer, number, boolean), whether inline or via $ref, in server code generation.",
          "Switch to mode: client to use the JSON escape hatch, or replace the item schema with a primitive type.",
        ),
      ]
    }
    True, openapi.InHeader -> [single_value_error("Header")]
    True, openapi.InCookie -> [single_value_error("Cookie")]
  }
}

fn validate_server_deep_object_param(
  path: String,
  param: openapi.Parameter(Resolved),
  schema_obj: Option(SchemaObject),
  ctx: Context,
) -> List(Diagnostic) {
  use <- when_server(ctx)
  case param.in_, param.style, schema_obj {
    openapi.InQuery,
      Some(openapi.DeepObjectStyle),
      Some(ObjectSchema(properties:, ..))
    -> {
      use #(name, property) <- list.filter_map(dict.to_list(properties))
      case deep_object_server_leaf_supported(property, ctx) {
        True -> Error(Nil)
        False ->
          Ok(server_error(
            path <> "." <> name,
            "deepObject properties are only supported for inline primitive scalars and inline primitive array leaves in server code generation.",
            "Simplify deepObject properties to primitive scalars or primitive arrays.",
          ))
      }
    }
    _, _, _ -> []
  }
}

/// Client-mode codegen expands nested object properties into
/// bracketed-bracketed query keys, but server-mode decoding requires
/// primitive scalars / inline-item primitive arrays.
fn deep_object_server_leaf_supported(
  schema_ref: SchemaRef,
  ctx: Context,
) -> Bool {
  case context.resolve_schema_ref(schema_ref, ctx) {
    Ok(ArraySchema(items: Inline(_) as items, ..)) ->
      schema_utils.resolves_to_primitive(items, ctx)
    Ok(ArraySchema(items: Reference(..), ..)) -> False
    _ -> schema_utils.resolves_to_primitive(schema_ref, ctx)
  }
}

/// Check if a parameter has a complex schema (object, oneOf, allOf, anyOf)
/// that is not handled by deepObject style.
///
/// Path parameters: complex schemas in path params are still a hard
/// error for server codegen — there is no sensible way to extract a
/// nested object from a single path segment.
///
/// Query / header / cookie parameters: when the spec author omits
/// `style`, the OpenAPI default is `form`, which only serializes
/// primitives cleanly. Real-world specs (the GitHub REST OpenAPI is
/// the canonical example — `cwes`, `affects`, `has`, `fields` are all
/// `oneOf: [string, array<string>]`) routinely declare complex
/// query parameters without an explicit style. Refusing those was
/// blocking codegen on otherwise-supported specs, so we now emit a
/// warning and let the parameter through. The generated client uses
/// the form-style fallback (the same path that a primitive query
/// parameter takes), which round-trips correctly for `oneOf`-of-
/// primitives and for shallow `object` schemas with primitive
/// properties — the two shapes that show up in practice. Spec
/// authors who need true deepObject serialization should still
/// declare `style: deepObject` explicitly.
fn validate_complex_param_schema(
  path: String,
  param: openapi.Parameter(Resolved),
  schema_obj: Option(SchemaObject),
  ctx: Context,
) -> List(Diagnostic) {
  case param.style, schema_obj {
    Some(openapi.DeepObjectStyle), Some(ObjectSchema(properties:, ..)) ->
      validate_deep_object_composites(path, properties, ctx)
    Some(openapi.DeepObjectStyle), _ -> []
    _, Some(ObjectSchema(..))
    | _, Some(AllOfSchema(..))
    | _, Some(OneOfSchema(..))
    | _, Some(AnyOfSchema(..))
    ->
      case param.in_ {
        openapi.InPath -> {
          use <- when_server(ctx)
          [
            server_error(
              path,
              "Complex path parameters are not supported for server code generation.",
              "Use a simple scalar type (string, integer, number, boolean) for path parameters.",
            ),
          ]
        }
        openapi.InQuery | openapi.InHeader | openapi.InCookie -> [
          diagnostic.validation_warning_both(
            path: path,
            detail: "Complex schema (object/oneOf/allOf/anyOf) parameter has no explicit 'style'; falling back to form-style serialization. This works for oneOf-of-primitives and shallow objects but may not match the spec author's intent for deeply nested objects.",
            hint: Some(
              "Declare 'style: deepObject' explicitly if the parameter encodes a structured object.",
            ),
          ),
        ]
      }
    _, _ -> []
  }
}

/// Composite properties of a deepObject parameter take the JSON escape
/// hatch — `parent[<prop>]=<JSON string>`, the same shape used for
/// form-urlencoded composite fields — on the client side. The server decoder
/// does not handle the JSON-escaped form.
fn validate_deep_object_composites(
  path: String,
  properties: Dict(String, SchemaRef),
  ctx: Context,
) -> List(Diagnostic) {
  use <- when_server(ctx)
  use #(name, property) <- list.filter_map(dict.to_list(properties))
  case context.resolve_schema_ref(property, ctx) {
    Ok(OneOfSchema(..)) | Ok(AnyOfSchema(..)) ->
      Ok(server_error(
        path <> "." <> name,
        "Nested oneOf/anyOf properties in deepObject parameters are not supported in server code generation. Only primitive scalars, primitive arrays, and single-level nested objects (Dict(String, String)) are supported.",
        "Switch to mode: client to use the JSON escape hatch, or flatten the property structure.",
      ))
    _ -> Error(Nil)
  }
}

/// Validate request body for unsupported patterns.
fn validate_request_body(
  op_id: String,
  body: openapi.RequestBody(Resolved),
  ctx: Context,
) -> List(Diagnostic) {
  let path = op_id <> ".requestBody"
  let unsupported =
    list.find(dict.keys(body.content), fn(name) {
      !content_type.is_supported_request(content_type.from_string(name))
    })
  let content_type_errors = case unsupported {
    Error(Nil) -> []
    Ok(name) -> [
      validation_error(
        path,
        "Content type '"
          <> name
          <> "' is not supported. Supported request content types: application/json (and +json suffix types), text/plain, multipart/form-data, application/x-www-form-urlencoded, application/octet-stream, */*.",
        "Use application/json (or a +json suffix type like application/problem+json), text/plain, multipart/form-data, application/x-www-form-urlencoded, application/octet-stream, or */*.",
      ),
    ]
  }
  let form = body_object(body, "application/x-www-form-urlencoded", ctx)
  let multipart = body_object(body, "multipart/form-data", ctx)
  list.flatten([
    content_type_errors,
    list.flat_map(dict.values(body.content), validate_media_type_schema(
      path,
      _,
      ctx,
    )),
    validate_multipart_fields(path, multipart, ctx),
    require_object_body(path, form, "application/x-www-form-urlencoded"),
    require_sole_content_type(
      path,
      body,
      "application/x-www-form-urlencoded",
      ctx,
    ),
    validate_form_urlencoded_fields(path, form, ctx),
    require_sole_content_type(path, body, "multipart/form-data", ctx),
    validate_server_multipart_fields(path, multipart, ctx),
    validate_server_request_body_content_types(path, body, ctx),
  ])
}

fn validate_media_type_schema(
  path: String,
  media_type: openapi.MediaType,
  ctx: Context,
) -> List(Diagnostic) {
  case media_type.schema {
    Some(schema_ref) -> validate_schema_ref_recursive(path, schema_ref, ctx)
    None -> []
  }
}

/// The schema of the body's `content_type`, if it has one.
fn body_object(
  body: openapi.RequestBody(Resolved),
  content_type: String,
  ctx: Context,
) -> Option(SchemaObject) {
  case dict.get(body.content, content_type) {
    Ok(media_type) -> resolve_optional(media_type.schema, ctx)
    Error(Nil) -> None
  }
}

fn object_entries(
  schema_obj: Option(SchemaObject),
) -> List(#(String, SchemaRef)) {
  case schema_obj {
    Some(ObjectSchema(properties:, ..)) -> dict.to_list(properties)
    _ -> []
  }
}

/// Non-object schemas produce empty form bodies in the generated code.
fn require_object_body(
  path: String,
  schema_obj: Option(SchemaObject),
  content_type: String,
) -> List(Diagnostic) {
  case schema_obj {
    Some(ObjectSchema(..)) | None -> []
    Some(_) -> [
      validation_error(
        path,
        content_type <> " request bodies must use an object schema.",
        "Wrap fields in an object schema with properties for each form field.",
      ),
    ]
  }
}

/// The router reads a form or multipart body only when it is the only
/// content type of the operation.
fn require_sole_content_type(
  path: String,
  body: openapi.RequestBody(Resolved),
  content_type: String,
  ctx: Context,
) -> List(Diagnostic) {
  use <- when_server(ctx)
  case dict.has_key(body.content, content_type), dict.size(body.content) > 1 {
    True, True -> [
      server_error(
        path,
        content_type
          <> " request bodies are only supported as the sole request content type for server code generation.",
        "Remove other content type definitions from this operation's request body.",
      ),
    ]
    _, _ -> []
  }
}

fn validate_multipart_fields(
  path: String,
  schema_obj: Option(SchemaObject),
  ctx: Context,
) -> List(Diagnostic) {
  let field_errors = {
    use #(name, field) <- list.filter_map(object_entries(schema_obj))
    case multipart_field_is_stringifiable(field, ctx) {
      True -> Error(Nil)
      False ->
        Ok(validation_error(
          path <> ".multipart." <> name,
          "multipart/form-data fields must be string, integer, number, boolean, binary, or string enums.",
          "Use a primitive scalar type, binary, or string enum for multipart fields.",
        ))
    }
  }
  list.append(
    field_errors,
    require_object_body(path, schema_obj, "multipart/form-data"),
  )
}

/// The client accepts every shape `form_urlencoded_field_codegen_safe`
/// green-lights — primitives, primitive arrays at any depth, nested objects
/// at any depth, arrays of objects. The server decoder is more constrained:
/// it requires shallow primitive-leaf shapes.
fn validate_form_urlencoded_fields(
  path: String,
  schema_obj: Option(SchemaObject),
  ctx: Context,
) -> List(Diagnostic) {
  use #(name, field) <- list.filter_map(object_entries(schema_obj))
  let path = path <> ".form." <> name
  case
    form_urlencoded_field_codegen_safe(field, ctx),
    form_urlencoded_server_field_supported(field, ctx, 0)
  {
    True, True -> Error(Nil)
    True, False ->
      Ok(server_error(
        path,
        "application/x-www-form-urlencoded server request bodies only support primitive scalars, primitive arrays at the top level, and nested objects with primitive leaves (max 5 levels). Nested arrays-within-objects, oneOf, anyOf, and allOf properties are not yet supported on the server side.",
        "Switch to mode: client for now, or simplify to primitive scalars, primitive arrays at the top level, or shallow nested objects with primitive leaves.",
      ))
    False, _ ->
      Ok(validation_error(
        path,
        "application/x-www-form-urlencoded request body field has a shape the codegen does not yet know how to serialise.",
        "Switch this field to a concrete primitive, object, array, or composite schema, or set encoding."
          <> name
          <> ".contentType: application/json to opt the field into the JSON escape hatch.",
      ))
  }
}

/// Predicate matching the server-side decode contract today:
/// primitive scalars, primitive arrays at any depth (the server
/// reads them as repeated keys via `dict.get(form_body, key)
/// |> Ok(vs)`), and nested objects up to 5 levels with primitive or
/// primitive-array leaves. Object arrays (`features[0][prop]=v`) and
/// nested arrays-of-arrays still need the indexed-key decoder
/// upgrade.
fn form_urlencoded_server_field_supported(
  schema_ref: SchemaRef,
  ctx: Context,
  depth: Int,
) -> Bool {
  case context.resolve_schema_ref(schema_ref, ctx) {
    Ok(ArraySchema(items:, ..)) ->
      schema_utils.resolves_to_primitive(items, ctx)
    Ok(ObjectSchema(properties:, ..)) if depth < 5 ->
      list.all(dict.values(properties), form_urlencoded_server_field_supported(
        _,
        ctx,
        depth + 1,
      ))
    _ -> schema_utils.resolves_to_primitive(schema_ref, ctx)
  }
}

/// Form-urlencoded shape predicate. Accepts every shape the codegen
/// can render via the bracket-index wire format
/// (`field[a][b][0][c]=v`, Stripe / qs `indices` compatible):
/// primitive scalars, arrays and nested objects at any depth (the hoist pass
/// has already promoted object items to a `Reference`, so the codegen sees a
/// nameable `ObjectSchema` here).
///
/// Composite shapes (`oneOf` / `anyOf` / `allOf`) at the field or item level
/// also pass: they take the JSON-escape-hatch branch in the client
/// emitter (`field=<percent-encoded JSON string>`), the same shape
/// `encoding.<field>.contentType: application/json` would request
/// explicitly. Without this branch real-world specs (Stripe, GitHub)
/// would validate-reject for ~hundreds of fields with no spec change
/// the user can make. What is left to reject is a `$ref` that does not
/// resolve.
fn form_urlencoded_field_codegen_safe(
  schema_ref: SchemaRef,
  ctx: Context,
) -> Bool {
  case context.resolve_schema_ref(schema_ref, ctx) {
    Ok(ArraySchema(items:, ..)) ->
      form_urlencoded_field_codegen_safe(items, ctx)
    Ok(ObjectSchema(properties:, ..)) ->
      list.all(dict.values(properties), form_urlencoded_field_codegen_safe(
        _,
        ctx,
      ))
    Ok(_) -> True
    // nolint: thrown_away_error -- the caller reports the field
    Error(_) -> False
  }
}

/// Server router has explicit typed support for application/json,
/// application/x-www-form-urlencoded, and multipart/form-data, and passes
/// text/plain, application/octet-stream and */* through as they are. Other
/// supported content types would fall back to a raw String and must be
/// rejected here.
fn validate_server_request_body_content_types(
  path: String,
  body: openapi.RequestBody(Resolved),
  ctx: Context,
) -> List(Diagnostic) {
  use <- when_server(ctx)
  let routed = [
    "application/json", "application/x-www-form-urlencoded",
    "multipart/form-data", "application/octet-stream", "text/plain", "*/*",
  ]
  dict.keys(body.content)
  |> list.filter(fn(name) {
    !list.contains(routed, name)
    && content_type.is_supported_request(content_type.from_string(name))
  })
  |> list.map(fn(name) {
    server_error(
      path,
      "Content type '"
        <> name
        <> "' is not supported for server code generation. Server router only supports application/json request bodies with typed decoding.",
      "Use application/json for typed server request bodies, or multipart/form-data, application/x-www-form-urlencoded, application/octet-stream, text/plain, or */* for non-JSON payloads.",
    )
  })
}

fn validate_server_multipart_fields(
  path: String,
  schema_obj: Option(SchemaObject),
  ctx: Context,
) -> List(Diagnostic) {
  use <- when_server(ctx)
  use #(name, field) <- list.filter_map(object_entries(schema_obj))
  let is_supported = case schema_utils.array_items(field, ctx) {
    Some(items) -> schema_utils.resolves_to_primitive(items, ctx)
    None -> schema_utils.resolves_to_primitive(field, ctx)
  }
  case is_supported {
    True -> Error(Nil)
    False ->
      Ok(server_error(
        path <> ".multipart." <> name,
        "multipart/form-data server request bodies only support primitive scalar fields.",
        "Use primitive scalar types or arrays of primitive scalars (string, integer, number, boolean) for multipart form fields.",
      ))
  }
}

/// Arrays are emitted as repeated parts (`name=v1`, `name=v2`, ...) per the
/// OAS 3 multipart serialization rules, and objects as a single part with
/// `Content-Type: application/json` carrying the JSON-encoded value.
/// Both shapes appear in real specs (Stripe's `POST /v1/files`
/// accepts `expand: array of strings` and `file_link_data: object`).
fn multipart_field_is_stringifiable(
  schema_ref: SchemaRef,
  ctx: Context,
) -> Bool {
  let value =
    option.unwrap(schema_utils.array_items(schema_ref, ctx), schema_ref)
  case context.resolve_schema_ref(value, ctx) {
    Ok(ObjectSchema(..)) -> True
    _ -> schema_utils.resolves_to_primitive(value, ctx)
  }
}

/// Validate response schemas and content types.
fn validate_responses(
  op_id: String,
  responses: Dict(
    openapi.HttpStatusCode,
    openapi.RefOr(openapi.Response(Resolved)),
  ),
  ctx: Context,
) -> List(Diagnostic) {
  use #(status_code, response) <- list.flat_map(dict.to_list(responses))
  let response = spec.unwrap_ref(response)
  let path = op_id <> ".responses." <> http.status_code_to_string(status_code)
  let content_errors = {
    use #(name, media_type) <- list.flat_map(dict.to_list(response.content))
    let content_type_errors = case
      content_type.is_supported_response(content_type.from_string(name))
    {
      True -> []
      False -> [
        validation_error(
          path,
          "Response content type '"
            <> name
            <> "' is not supported. Supported response content types: application/json (and +json suffix types), text/plain, application/x-ndjson, application/octet-stream, application/xml (and +xml suffix types), text/xml, */*.",
          "Use application/json (or a +json suffix type), text/plain, application/x-ndjson, application/octet-stream, application/xml (or a +xml suffix type), text/xml, or */*.",
        ),
      ]
    }
    list.append(
      content_type_errors,
      validate_media_type_schema(path, media_type, ctx),
    )
  }
  list.append(validate_response_headers(path, response), content_errors)
}

// Codegen's response-header extractor (`classify_header_schema`
// in `client_response.gleam`) only knows how to emit code for inline
// String / Int / Float / Bool. Composite shapes ($ref, object, array,
// allOf, oneOf, anyOf) would panic in codegen on a syntactically valid
// spec. Catch those shapes here at validate time and surface a
// Diagnostic instead — the codegen path defensively panics with an "unreachable" message that
// should never actually fire if validation ran.
fn validate_response_headers(
  response_path: String,
  response: openapi.Response(Resolved),
) -> List(Diagnostic) {
  use #(name, header) <- list.filter_map(dict.to_list(response.headers))
  case option.then(header.schema, unsupported_header_schema_kind) {
    None -> Error(Nil)
    Some(kind) ->
      Ok(validation_error(
        response_path <> ".headers." <> name,
        "Response header '"
          <> name
          <> "' has an unsupported schema for the client extractor: "
          <> kind
          <> ". oaspec can only emit typed extraction for inline String, Integer, Number, and Boolean schemas today.",
        "Replace the header schema with an inline { type: string }, { type: integer }, { type: number }, or { type: boolean }, or remove the header from the spec if it is not part of the typed contract.",
      ))
  }
}

fn unsupported_header_schema_kind(schema_ref: SchemaRef) -> Option(String) {
  case schema_ref {
    Inline(StringSchema(..))
    | Inline(IntegerSchema(..))
    | Inline(NumberSchema(..))
    | Inline(BooleanSchema(..)) -> None
    Reference(name:, ..) -> Some("$ref to component schema '" <> name <> "'")
    Inline(ObjectSchema(..)) -> Some("inline object schema")
    Inline(ArraySchema(..)) -> Some("inline array schema")
    Inline(AllOfSchema(..)) -> Some("allOf composition")
    Inline(OneOfSchema(..)) -> Some("oneOf composition")
    Inline(AnyOfSchema(..)) -> Some("anyOf composition")
  }
}

/// Detect schema names that differ only in case and would collide when
/// mapped to the same Gleam type name via `schema_to_type_name`.
fn validate_unique_schema_names(ctx: Context) -> List(Diagnostic) {
  let names = case context.spec(ctx).components {
    Some(components) -> dict.keys(components.schemas)
    None -> []
  }
  list.map(names, fn(name) { #(naming.schema_to_type_name(name), name) })
  // The names have always been listed last to first.
  |> list.reverse
  |> group_values
  |> dict.to_list
  |> list.filter_map(fn(entry) {
    case entry {
      #(type_name, [_, _, ..] as names) ->
        Ok(diagnostic.invalid_value(
          path: "components.schemas",
          detail: "Schema names "
            <> string.join(
            list.map(names, fn(name) { "\"" <> name <> "\"" }),
            ", ",
          )
            <> " all map to Gleam type `"
            <> type_name
            <> "` — rename one to avoid the collision",
          loc: openapi.NoSourceLoc,
        ))
      _ -> Error(Nil)
    }
  })
}

/// Validate component schemas recursively.
fn validate_component_schemas(ctx: Context) -> List(Diagnostic) {
  let schemas = case context.spec(ctx).components {
    Some(components) -> dict.to_list(components.schemas)
    None -> []
  }
  use #(name, schema_ref) <- list.flat_map(schemas)
  validate_schema_ref_recursive("components.schemas." <> name, schema_ref, ctx)
}

/// Check the oneOf and anyOf members of every allOf. Their variants are read
/// from the JSON object the allOf describes.
fn validate_allof_unions(ctx: Context) -> List(Diagnostic) {
  use #(name, schema_ref) <- list.flat_map(context.component_schemas(ctx))
  let path = "components.schemas." <> name <> ".allOf"
  case allof_union.merged(schema_ref, ctx) {
    Error(Nil) -> []
    Ok(merged) ->
      list.map(allof_union.problems(merged, ctx), fn(problem) {
        case problem {
          allof_union.NotAnObject(union:, variant:) ->
            validation_error(
              path,
              "'"
                <> union
                <> "' is a oneOf or anyOf in an allOf that describes an object, but its variant '"
                <> variant
                <> "' is not an object. No value can satisfy both.",
              "Make every variant an object, or move the union to a property of its own.",
            )
          allof_union.NotChecked(union:) ->
            diagnostic.validation_warning_both(
              path:,
              detail: "'"
                <> union
                <> "' is a oneOf or anyOf whose variants declare no properties. The generated code does not check it.",
              hint: Some(
                "Check the value in your own code if the restriction matters.",
              ),
            )
          allof_union.ClosedVariant(variant:, properties:) ->
            diagnostic.validation_warning_both(
              path:,
              detail: "Variant '"
                <> variant
                <> "' has additionalProperties: false but does not declare "
                <> string.join(
                list.map(properties, fn(name) { "'" <> name <> "'" }),
                ", ",
              )
                <> " of the same allOf, so an object with them never matches it.",
              hint: Some(
                "Declare these properties in the variant, or remove additionalProperties: false.",
              ),
            )
        }
      })
  }
}

/// Does this `$ref` value look like an absolute URL (http/https)? These
/// are the shape that OpenAPI 3.1 `$id`-backed same-document refs take,
/// and we surface them as a dedicated diagnostic separate from generic
/// external `$ref` errors.
fn is_url_style_ref(ref: String) -> Bool {
  string.starts_with(ref, "http://") || string.starts_with(ref, "https://")
}

/// Recursively validate a SchemaRef at any depth.
/// References are checked for resolvability against the spec's components.
fn validate_schema_ref_recursive(
  path: String,
  schema_ref: SchemaRef,
  ctx: Context,
) -> List(Diagnostic) {
  case schema_ref {
    Inline(schema_obj) -> validate_schema_recursive(path, schema_obj, ctx)
    Reference(ref:, ..) ->
      // Detect external refs (not starting with #/) before resolution
      case string.starts_with(ref, "#/"), is_url_style_ref(ref) {
        False, True -> [
          validation_error(
            path,
            "URL-style $ref '"
              <> ref
              <> "' is not supported. oaspec does not resolve OpenAPI 3.1 / JSON Schema `$id`-backed identifiers — those refs are an explicit boundary.",
            "Rewrite the schema to a local $ref (`#/components/schemas/...`) and drop the `$id` URL, or inline the schema at the use site.",
          ),
        ]
        False, False -> [
          validation_error(
            path,
            "External $ref '"
              <> ref
              <> "' is not supported. Only local references (#/components/...) are supported.",
            "Inline the external schema or copy it into #/components/schemas/ and use a local $ref.",
          ),
        ]
        True, _ ->
          case context.resolve_schema_ref(schema_ref, ctx) {
            Ok(_) -> []
            // nolint: thrown_away_error -- resolver error is replaced with a user-facing diagnostic that conveys the same failure
            Error(_) -> [
              validation_error(
                path,
                "Unresolved schema reference: '"
                  <> ref
                  <> "'. The referenced schema does not exist in components.",
                "Verify the schema is defined in components.schemas and the $ref path is spelled correctly.",
              ),
            ]
          }
      }
  }
}

/// Recursively validate a SchemaObject, descending into all sub-schemas.
fn validate_schema_recursive(
  path: String,
  schema_obj: SchemaObject,
  ctx: Context,
) -> List(Diagnostic) {
  let validate_member = fn(name, schema_ref) {
    validate_schema_ref_recursive(path <> "." <> name, schema_ref, ctx)
  }
  case schema_obj {
    ObjectSchema(properties:, additional_properties:, ..) ->
      list.append(
        case additional_properties {
          Typed(schema_ref) ->
            validate_member("additionalProperties", schema_ref)
          Forbidden | Untyped | Unspecified -> []
        },
        list.flat_map(dict.to_list(properties), fn(property) {
          validate_member(property.0, property.1)
        }),
      )
    ArraySchema(items:, ..) -> validate_member("items", items)
    OneOfSchema(schemas:, ..) ->
      list.flat_map(schemas, validate_member("oneOf", _))
    AnyOfSchema(schemas:, ..) ->
      list.flat_map(schemas, validate_member("anyOf", _))
    AllOfSchema(schemas:, ..) ->
      list.flat_map(schemas, validate_member("allOf", _))
    // Guards check the pattern only of a string that is not an enum.
    StringSchema(pattern: Some(pattern), enum_values: [], ..) ->
      validate_pattern(path <> ".pattern", pattern)
    StringSchema(..)
    | IntegerSchema(..)
    | NumberSchema(..)
    | BooleanSchema(..) -> []
  }
}

/// The generated guard compiles `pattern` with gleam/regexp. OpenAPI
/// patterns are ECMA-262, which the BEAM regex engine does not fully
/// accept (it rejects `\u` escapes), so a pattern that does not compile
/// here is a warning: the guard reports `invalidPattern` at run time.
fn validate_pattern(path: String, pattern: String) -> List(Diagnostic) {
  case regexp.from_string(pattern) {
    Ok(_) -> []
    Error(regexp.CompileError(error:, ..)) -> [
      diagnostic.validation_warning_both(
        path: path,
        detail: "pattern '"
          <> pattern
          <> "' does not compile with gleam/regexp: "
          <> error
          <> ". The generated validator rejects every value with invalidPattern on this target.",
        hint: Some(
          "Fix the regular expression, or rewrite ECMA-only syntax such as \\u escapes in a form gleam/regexp accepts.",
        ),
      ),
    ]
  }
}

/// Validate that all security scheme references in global and operation-level
/// security requirements point to schemes defined in components.securitySchemes.
fn validate_security_schemes(
  ctx: Context,
  operations: List(context.AnalyzedOperation),
) -> List(Diagnostic) {
  let scheme_names = case context.spec(ctx).components {
    Some(components) -> dict.keys(components.security_schemes)
    None -> []
  }
  let validate_requirements = fn(
    path_prefix: String,
    requirements: List(openapi.SecurityRequirement),
  ) {
    list.flat_map(requirements, fn(requirement) { requirement.schemes })
    |> list.filter(fn(scheme) {
      !list.contains(scheme_names, scheme.scheme_name)
    })
    |> list.map(fn(scheme) {
      validation_error(
        path_prefix <> "security." <> scheme.scheme_name,
        "Security requirement references scheme '"
          <> scheme.scheme_name
          <> "' which is not defined in components.securitySchemes.",
        "Add the security scheme definition to components.securitySchemes or fix the scheme name.",
      )
    })
  }
  list.append(
    validate_requirements("", context.spec(ctx).security),
    list.flat_map(operations, fn(entry) {
      validate_requirements(
        entry.operation_id <> ".",
        option.unwrap(entry.operation.security, []),
      )
    }),
  )
}
