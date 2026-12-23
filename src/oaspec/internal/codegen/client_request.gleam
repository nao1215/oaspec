//// Source text of the parameters and bodies in the generated client.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import oaspec/internal/codegen/context.{type Context}
import oaspec/internal/codegen/ir_build
import oaspec/internal/codegen/operation_ir
import oaspec/internal/codegen/schema_dispatch
import oaspec/internal/codegen/schema_utils
import oaspec/internal/openapi/dedup
import oaspec/internal/openapi/spec
import oaspec/internal/util/content_type
import oaspec/internal/util/naming
import oaspec/internal/util/string_extra as se
import oaspec/openapi.{type Resolved, Inline, Reference, Value}

/// A parameter and the name of its argument in the generated functions,
/// which is also its field of the request record.
pub type NamedParam {
  NamedParam(param: openapi.Parameter(Resolved), name: String)
}

/// The parameters of an operation in the order the generated functions take
/// them: path, query, header, cookie. Two parameters in different locations
/// can collide on the same snake_case name, so the names are deduplicated
/// in the spec's order, as they are for the request type and the server.
pub fn named_params(
  operation: openapi.Operation(Resolved),
) -> List(NamedParam) {
  let params =
    list.filter_map(operation.parameters, fn(ref_or) {
      case ref_or {
        Value(param) -> Ok(param)
        openapi.Ref(_) -> Error(Nil)
      }
    })
  let names =
    list.zip(params, dedup.dedup_param_field_names(params))
    |> list.map(fn(entry) {
      let #(param, name) = entry
      #(#(param.name, param.in_), name)
    })
    |> dict.from_list
  use location <- list.flat_map([
    openapi.InPath, openapi.InQuery, openapi.InHeader, openapi.InCookie,
  ])
  use param <- list.filter_map(params)
  case param.in_ == location, dict.get(names, #(param.name, param.in_)) {
    True, Ok(name) -> Ok(NamedParam(param:, name:))
    _, _ -> Error(Nil)
  }
}

/// The request body, unless it is an unresolved `$ref`.
pub fn request_body(
  operation: openapi.Operation(Resolved),
) -> Option(openapi.RequestBody(Resolved)) {
  case operation.request_body {
    Some(Value(body)) -> Some(body)
    Some(openapi.Ref(_)) | None -> None
  }
}

/// Whether the caller chooses between several content types. The generated
/// function then takes a `content_type` argument and an already serialised
/// body.
pub fn has_several_content_types(body: openapi.RequestBody(Resolved)) -> Bool {
  dict.size(body.content) > 1
}

/// Build the call-site argument list for the `_with_request` wrapper that
/// unpacks a `request_types.*Request` record into the flat client function
/// it delegates to. Returns `None` if the operation uses a multi-content
/// body (where the flat API also takes a `content_type` argument that the
/// request type does not carry), and when it has no parameters and no body,
/// since then there is no `<Op>Request` type for the wrapper to accept.
pub fn build_request_object_call_args(
  params: List(NamedParam),
  operation: openapi.Operation(Resolved),
) -> Option(String) {
  let body = request_body(operation)
  let fields = list.map(params, fn(param) { param.name })
  let fields = case body {
    Some(_) -> list.append(fields, ["body"])
    None -> fields
  }
  case
    params == [] && operation.request_body == None,
    option.map(body, has_several_content_types)
  {
    True, _ | _, Some(True) -> None
    False, Some(False) | False, None ->
      list.map(fields, fn(field) { ", request." <> field })
      |> string.concat
      |> Some
  }
}

/// Build parameter list for function signature.
pub fn build_param_list(
  params: List(NamedParam),
  operation: openapi.Operation(Resolved),
  op_id: String,
  ctx: Context,
) -> String {
  let optional_unless = fn(required, gleam_type) {
    case required {
      True -> gleam_type
      False -> "Option(" <> gleam_type <> ")"
    }
  }
  let labelled = fn(name, gleam_type) {
    ", " <> name <> " " <> name <> ": " <> gleam_type
  }
  let params =
    list.map(params, fn(entry) {
      let NamedParam(param:, name:) = entry
      labelled(
        name,
        optional_unless(
          param.required,
          schema_dispatch.resolve_param_type(spec.parameter_schema(param), ctx),
        ),
      )
    })
  let body = case request_body(operation) {
    Some(body) -> {
      let body_param =
        labelled(
          "body",
          optional_unless(body.required, get_body_type(body, op_id)),
        )
      case has_several_content_types(body) {
        True -> [labelled("content_type", "String"), body_param]
        False -> [body_param]
      }
    }
    None -> []
  }
  string.concat(list.append(params, body))
}

/// Convert a parameter value to its String representation for URL/header use.
pub fn param_to_string_expr(
  param: openapi.Parameter(Resolved),
  value: String,
  ctx: Context,
) -> String {
  case spec.parameter_schema(param) {
    None -> value
    Some(schema_ref) ->
      case schema_utils.array_items(schema_ref, ctx) {
        Some(items) ->
          "string.join(list.map("
          <> value
          <> ", "
          <> schema_dispatch.to_string_fn(items, ctx)
          <> "), \",\")"
        None ->
          schema_dispatch.schema_ref_to_string_expr(schema_ref, value, ctx)
      }
  }
}

/// Emit the statement that adds an entry to the front of the list named
/// `target`. An optional value adds it only when it is `Some`, bound to
/// `variable`. `entry` builds the entry from the expression of the value.
pub fn emit_prepend(
  sb: se.StringBuilder,
  level: Int,
  target: String,
  value: String,
  required: Bool,
  variable: String,
  entry: fn(String) -> String,
) -> se.StringBuilder {
  let list_with = fn(value) { "[" <> entry(value) <> ", .." <> target <> "]" }
  case required {
    True -> se.indent(sb, level, "let " <> target <> " = " <> list_with(value))
    False ->
      sb
      |> se.indent(level, "let " <> target <> " = case " <> value <> " {")
      |> se.indent(
        level + 1,
        "Some(" <> variable <> ") -> " <> list_with(variable),
      )
      |> se.indent(level + 1, "None -> " <> target)
      |> se.indent(level, "}")
  }
}

/// Emit the statement that adds one entry per item of a list to the front
/// of the list named `target`.
fn emit_prepend_items(
  sb: se.StringBuilder,
  target: String,
  value: String,
  required: Bool,
  entry: String,
) -> se.StringBuilder {
  let fold = fn(items) {
    "list.fold(" <> items <> ", " <> target <> ", fn(acc, item) {"
  }
  let add_entry = "[" <> entry <> ", ..acc]"
  case required {
    True ->
      sb
      |> se.indent(1, "let " <> target <> " = " <> fold(value))
      |> se.indent(2, add_entry)
      |> se.indent(1, "})")
    False ->
      sb
      |> se.indent(1, "let " <> target <> " = case " <> value <> " {")
      |> se.indent(2, "Some(items) -> " <> fold("items"))
      |> se.indent(3, add_entry)
      |> se.indent(2, "})")
      |> se.indent(2, "None -> " <> target)
      |> se.indent(1, "}")
  }
}

/// Get the Gleam type for a request body parameter.
///
/// An `application/octet-stream` request body is raw
/// bytes — the README's mode-specific table promises `BitArray`,
/// the client wraps it in `transport.BytesBody` (which expects
/// `BitArray`), and forcing it through `String` means arbitrary
/// binary payloads cannot round-trip. The `String` fallback for
/// every other content type stays unchanged.
pub fn get_body_type(
  rb: openapi.RequestBody(Resolved),
  op_id: String,
) -> String {
  let content_entries = schema_utils.sorted_entries(rb.content)
  case content_entries {
    // Multiple content types: use pre-serialized String
    [_, _, ..] -> "String"
    [#(media_type_name, media_type)] ->
      case content_type.from_string(media_type_name) {
        content_type.ApplicationOctetStream | content_type.Wildcard ->
          "BitArray"
        _ ->
          case media_type.schema {
            Some(Reference(name:, ..)) ->
              "types." <> naming.schema_to_type_name(name)
            Some(Inline(openapi.StringSchema(..))) -> "String"
            Some(Inline(openapi.IntegerSchema(..))) -> "Int"
            Some(Inline(openapi.NumberSchema(..))) -> "Float"
            Some(Inline(openapi.BooleanSchema(..))) -> "Bool"
            Some(Inline(_)) ->
              "types." <> naming.schema_to_type_name(op_id) <> "RequestBody"
            _ -> "String"
          }
      }
    [] -> "String"
  }
}

/// Get the encode expression for a request body.
pub fn get_body_encode_expr(
  rb: openapi.RequestBody(Resolved),
  op_id: String,
) -> String {
  let content_entries = schema_utils.sorted_entries(rb.content)
  case content_entries {
    [#(_, media_type), ..] ->
      case media_type.schema {
        Some(Reference(name:, ..)) -> {
          "encode.encode_" <> naming.to_snake_case(name) <> "(body)"
        }
        Some(Inline(openapi.StringSchema(..))) ->
          "json.to_string(json.string(body))"
        Some(Inline(openapi.IntegerSchema(..))) ->
          "json.to_string(json.int(body))"
        Some(Inline(openapi.NumberSchema(..))) ->
          "json.to_string(json.float(body))"
        Some(Inline(openapi.BooleanSchema(..))) ->
          "json.to_string(json.bool(body))"
        Some(Inline(_)) -> {
          let fn_name =
            "encode_" <> naming.to_snake_case(op_id) <> "_request_body"
          "encode." <> fn_name <> "(body)"
        }
        _ -> "body"
      }
    [] -> "body"
  }
}

/// The first media type of a body, the only one unless
/// `has_several_content_types`.
fn first_media_type(
  body: openapi.RequestBody(Resolved),
) -> Option(openapi.MediaType) {
  case schema_utils.sorted_entries(body.content) {
    [#(_, media_type), ..] -> Some(media_type)
    [] -> None
  }
}

/// Generate multipart/form-data body encoding in the client function.
pub fn generate_multipart_body(
  sb: se.StringBuilder,
  rb: openapi.RequestBody(Resolved),
  op_id: String,
  ctx: Context,
) -> se.StringBuilder {
  // Same path the form-urlencoded emitter uses: inline-enum fields
  // resolve to `encode.encode_<op_id>_request_<field>_to_string`.
  let parent_name = naming.to_snake_case(op_id) <> "_request"
  let #(properties, required) =
    first_media_type(rb)
    |> option.then(fn(media_type) { media_type.schema })
    |> schema_utils.resolved_object_properties(ctx)
  let sb =
    sb
    |> se.indent(1, "let boundary = \"----oaspec-boundary\"")
    |> se.indent(1, "let parts = []")
  list.fold(properties, sb, fn(sb, property) {
    let #(name, schema_ref) = property
    emit_multipart_field(
      sb,
      name,
      schema_ref,
      list.contains(required, name),
      parent_name,
      ctx,
    )
  })
  |> se.indent(
    1,
    // The parts were prepended; reverse them so they go out in the
    // order of the schema's properties.
    "let body_str = string.join(list.reverse(parts), \"\") <> \"--\" <> boundary <> \"--\\r\\n\"",
  )
  |> se.indent(
    1,
    "let body_content_type = \"multipart/form-data; boundary=\" <> boundary",
  )
}

/// Emit the part, or the parts of an array, of one multipart field.
fn emit_multipart_field(
  sb: se.StringBuilder,
  name: String,
  schema_ref: openapi.SchemaRef,
  required: Bool,
  parent_name: String,
  ctx: Context,
) -> se.StringBuilder {
  let value = "body." <> naming.to_snake_case(name)
  // `headers` follows the `name="..."` of the Content-Disposition header.
  let part = fn(headers, content) {
    "\"--\" <> boundary <> \"\\r\\nContent-Disposition: form-data; name=\\\""
    <> name
    <> "\\\""
    <> headers
    <> "\\r\\n\\r\\n\" <> "
    <> content
    <> " <> \"\\r\\n\""
  }
  case context.resolve_schema_ref(schema_ref, ctx) {
    // The binary path passes the value through unchanged.
    Ok(openapi.StringSchema(format: Some("binary"), ..)) ->
      emit_prepend(sb, 1, "parts", value, required, "v", part(
        "; filename=\\\""
          <> name
          <> "\\\"\\r\\nContent-Type: application/octet-stream",
        _,
      ))
    // One part per element. Each shares the field name (`name="expand"`
    // repeated) so the receiver assembles the array from the repeated parts.
    Ok(openapi.ArraySchema(items:, ..)) -> {
      let item = schema_dispatch.schema_ref_to_string_expr(items, "item", ctx)
      let fold = fn(items) {
        "list.fold("
        <> items
        <> ", parts, fn(acc, item) { ["
        <> part("", item)
        <> ", ..acc] })"
      }
      case required {
        True -> sb |> se.indent(1, "let parts = " <> fold(value))
        False ->
          sb
          |> se.indent(1, "let parts = case " <> value <> " {")
          |> se.indent(2, "Some(v) -> " <> fold("v"))
          |> se.indent(2, "None -> parts")
          |> se.indent(1, "}")
      }
    }
    // Per OAS 3 the default serialization of an object is a single part
    // with `Content-Type: application/json` carrying the JSON-encoded value.
    Ok(openapi.ObjectSchema(..)) ->
      emit_prepend(sb, 1, "parts", value, required, "v", fn(value) {
        part(
          "\\r\\nContent-Type: application/json",
          multipart_object_encode_expr(schema_ref, value),
        )
      })
    _ -> {
      let to_string = form_field_to_string(schema_ref, name, parent_name, ctx)
      emit_prepend(sb, 1, "parts", value, required, "v", fn(value) {
        part("", to_string(value))
      })
    }
  }
}

fn multipart_object_encode_expr(
  field_schema: openapi.SchemaRef,
  value: String,
) -> String {
  case field_schema {
    Reference(..) ->
      "json.to_string("
      <> schema_dispatch.imported_json_encoder_expr(field_schema, value)
      <> ")"
    // Inline object schemas survive only when hoist intentionally
    // left them inline; fall back to a `string.inspect` so the
    // generated code at least compiles.
    Inline(_) -> "string.inspect(" <> value <> ")"
  }
}

/// The conversion of a scalar form or multipart field to a String
/// expression.
///
/// The operation / field context is needed to resolve an inline enum to the
/// matching `encode.encode_<inline_enum>_to_string` helper. Without this, an
/// inline enum field on a form-urlencoded body would be passed straight to
/// `uri.percent_encode` and the Gleam compiler would complain
/// (`Expected: String, Found: types.<EnumType>`).
fn form_field_to_string(
  field_schema: openapi.SchemaRef,
  field_name: String,
  parent_name: String,
  ctx: Context,
) -> fn(String) -> String {
  case field_schema {
    Inline(openapi.StringSchema(enum_values: [_, ..], ..)) -> {
      let enum_type_name =
        ir_build.inline_enum_type_name_for(parent_name, field_name, ctx)
      call(
        "encode.encode_" <> naming.to_snake_case(enum_type_name) <> "_to_string",
        _,
      )
    }
    _ -> call(schema_dispatch.to_string_fn(field_schema, ctx), _)
  }
}

/// `function(argument)`, or the argument itself for the identity function.
fn call(function: String, argument: String) -> String {
  case function {
    "fn(x) { x }" -> argument
    _ -> function <> "(" <> argument <> ")"
  }
}

/// The key of a form field, up to where its `=` goes.
type FormKey {
  /// Known when the client is generated, such as `meta[author]`.
  LiteralKey(key: String)
  /// A String expression, because the key has an array index in it.
  KeyExpression(expression: String)
}

fn key_expression(key: FormKey) -> String {
  case key {
    LiteralKey(key:) -> "\"" <> key <> "\""
    KeyExpression(expression:) -> expression
  }
}

fn child_key(key: FormKey, name: String) -> FormKey {
  case key {
    LiteralKey(key:) -> LiteralKey(key <> "[" <> name <> "]")
    KeyExpression(expression:) ->
      KeyExpression(expression <> " <> \"[" <> name <> "]\"")
  }
}

/// `"<key>=" <> uri.percent_encode(<value>)`
fn form_part(key: FormKey, value: String) -> String {
  case key {
    LiteralKey(key:) -> "\"" <> key <> "=\""
    KeyExpression(expression:) -> expression <> " <> \"=\""
  }
  <> " <> uri.percent_encode("
  <> value
  <> ")"
}

/// Where the form parts of a value go: the variable that holds the list of
/// parts, and the indentation of the statements that add to it.
type FormTarget {
  FormTarget(parts: String, level: Int)
}

/// Emit the parts of every property of the object `value`, with the keys
/// `<key>[<property>]`. `parent_path` is the path the names of the
/// inline-enum encoders are built from, matching the names `encoders.gleam`
/// mints (e.g. `post_accounts_request_company`).
fn emit_form_object(
  sb: se.StringBuilder,
  target: FormTarget,
  key: FormKey,
  value: String,
  schema_ref: openapi.SchemaRef,
  parent_path: String,
  ctx: Context,
) -> se.StringBuilder {
  let #(properties, required) =
    schema_utils.resolved_object_properties(Some(schema_ref), ctx)
  list.fold(properties, sb, fn(sb, property) {
    let #(name, property) = property
    let key = child_key(key, name)
    case schema_utils.constant_property_value(property, name, required) {
      Some(constant) -> emit_form_constant(sb, target, key, constant)
      None ->
        emit_form_field(
          sb,
          target,
          key,
          value <> "." <> naming.to_snake_case(name),
          property,
          list.contains(required, name),
          name,
          parent_path,
          ctx,
        )
    }
  })
}

/// A required inline single-value string-enum is dropped from the record
/// but still has to land on the wire, so emit a literal `<key>=<value>` form
/// part instead of accessing a field that does not exist.
fn emit_form_constant(
  sb: se.StringBuilder,
  target: FormTarget,
  key: FormKey,
  constant: String,
) -> se.StringBuilder {
  emit_prepend(sb, target.level, target.parts, "", True, "", fn(_) {
    form_part(key, "\"" <> constant <> "\"")
  })
}

fn emit_form_field(
  sb: se.StringBuilder,
  target: FormTarget,
  key: FormKey,
  value: String,
  schema_ref: openapi.SchemaRef,
  required: Bool,
  name: String,
  parent_path: String,
  ctx: Context,
) -> se.StringBuilder {
  let nested_path = parent_path <> "_" <> naming.to_snake_case(name)
  case context.resolve_schema_ref(schema_ref, ctx) {
    Ok(openapi.ObjectSchema(..)) -> {
      let #(variable, parts) = case key {
        LiteralKey(_) -> #("v_" <> int.to_string(target.level), "inner")
        KeyExpression(_) -> #("obj", "acc2")
      }
      emit_form_object_field(
        sb,
        target,
        key,
        value,
        schema_ref,
        required,
        variable,
        parts,
        nested_path,
        ctx,
      )
    }
    Ok(openapi.ArraySchema(items:, ..)) ->
      emit_form_array(
        sb,
        target,
        key_expression(key),
        value,
        items,
        required,
        nested_path,
        ctx,
      )
    _ -> {
      let to_string = form_field_to_string(schema_ref, name, parent_path, ctx)
      emit_prepend(
        sb,
        target.level,
        target.parts,
        value,
        required,
        "v",
        fn(value) { form_part(key, to_string(value)) },
      )
    }
  }
}

/// Emit the parts of an object. An optional one is unwrapped first: its
/// value is bound to `variable`, and its parts are collected in `parts`.
fn emit_form_object_field(
  sb: se.StringBuilder,
  target: FormTarget,
  key: FormKey,
  value: String,
  schema_ref: openapi.SchemaRef,
  required: Bool,
  variable: String,
  parts: String,
  path: String,
  ctx: Context,
) -> se.StringBuilder {
  let FormTarget(parts: outer_parts, level:) = target
  case required {
    True -> emit_form_object(sb, target, key, value, schema_ref, path, ctx)
    False ->
      sb
      |> se.indent(level, "let " <> outer_parts <> " = case " <> value <> " {")
      |> se.indent(level + 1, "Some(" <> variable <> ") -> {")
      |> se.indent(level + 2, "let " <> parts <> " = " <> outer_parts)
      |> emit_form_object(
        FormTarget(parts:, level: level + 2),
        key,
        variable,
        schema_ref,
        path,
        ctx,
      )
      |> se.indent(level + 2, parts)
      |> se.indent(level + 1, "}")
      |> se.indent(level + 1, "None -> " <> outer_parts)
      |> se.indent(level, "}")
  }
}

/// Emit serialisation for an array sub-field whose runtime type is
/// `List(<inner>)`. The wire format depends on what `<inner>` is:
///
///   - **primitive items**: OAS `form` style with `explode: true`,
///     i.e. the same key is repeated per element
///     (`<key>=v1&<key>=v2`). This is what the OAS spec defines
///     as the default and what oaspec's existing server decoder
///     already parses, so generated clients and servers round-trip
///     cleanly.
///   - **object items**: numerical bracket index per element
///     (`<key>[0][<prop>]=v`). OAS leaves this case undefined; we
///     pick the form Stripe / qs (`indices` mode) / jQuery / Rails
///     all decode interoperably — the only encoding agreed on across
///     mainstream form-body parsers.
///   - **nested array items**: bracket-index recursion
///     (`<key>[0][0]=v`).
fn emit_form_array(
  sb: se.StringBuilder,
  target: FormTarget,
  key: String,
  value: String,
  items: openapi.SchemaRef,
  required: Bool,
  path: String,
  ctx: Context,
) -> se.StringBuilder {
  let FormTarget(parts:, level:) = target
  case required {
    True -> emit_form_items(sb, target, key, value, items, path, ctx)
    False ->
      sb
      |> se.indent(level, "let " <> parts <> " = case " <> value <> " {")
      |> se.indent(level + 1, "Some(items) -> {")
      |> emit_form_items(
        FormTarget(parts:, level: level + 2),
        key,
        "items",
        items,
        path,
        ctx,
      )
      |> se.indent(level + 1, "}")
      |> se.indent(level + 1, "None -> " <> parts)
      |> se.indent(level, "}")
  }
}

fn emit_form_items(
  sb: se.StringBuilder,
  target: FormTarget,
  key: String,
  value: String,
  items: openapi.SchemaRef,
  path: String,
  ctx: Context,
) -> se.StringBuilder {
  let FormTarget(parts:, level:) = target
  let item_target = FormTarget(parts: "acc", level: level + 1)
  let item_key = key <> " <> \"[\" <> int.to_string(idx) <> \"]\""
  let indexed_fold = fn(sb, emit_item: fn(se.StringBuilder) -> se.StringBuilder) {
    sb
    |> se.indent(
      level,
      "let "
        <> parts
        <> " = list.index_fold("
        <> value
        <> ", "
        <> parts
        <> ", fn(acc, item, idx) {",
    )
    |> emit_item
    |> se.indent(level + 1, "acc")
    |> se.indent(level, "})")
  }
  case context.resolve_schema_ref(items, ctx) {
    Ok(openapi.ObjectSchema(..)) ->
      // The hoist pass names array-of-object item schemas with an
      // `_item` suffix (`<parent>_item`), so inline-enum encoders
      // for those items resolve through the same suffix here.
      indexed_fold(sb, emit_form_object(
        _,
        item_target,
        KeyExpression(item_key),
        "item",
        items,
        path <> "_item",
        ctx,
      ))
    Ok(openapi.ArraySchema(items: inner_items, ..)) ->
      indexed_fold(sb, emit_form_items(
        _,
        item_target,
        item_key,
        "item",
        inner_items,
        path,
        ctx,
      ))
    _ ->
      sb
      |> se.indent(
        level,
        "let "
          <> parts
          <> " = list.fold("
          <> value
          <> ", "
          <> parts
          <> ", fn(acc, item) {",
      )
      |> se.indent(
        level + 1,
        "["
          <> form_part(
          KeyExpression(key),
          call(schema_dispatch.to_string_fn(items, ctx), "item"),
        )
          <> ", ..acc]",
      )
      |> se.indent(level, "})")
  }
}

/// JSON encoder expression for a field that takes the JSON escape hatch.
/// Recurses into inline arrays so a `tags: [string]` field can be lifted to
/// a single `json.array(...)` call.
fn form_field_json_encoder_expr(
  ref: openapi.SchemaRef,
  value: String,
) -> String {
  case ref {
    Inline(openapi.ArraySchema(items:, ..)) ->
      "json.array(" <> value <> ", " <> form_field_json_encoder_fn(items) <> ")"
    _ -> schema_dispatch.imported_json_encoder_expr(ref, value)
  }
}

fn form_field_json_encoder_fn(ref: openapi.SchemaRef) -> String {
  case ref {
    Inline(openapi.ArraySchema(items:, ..)) ->
      "fn(xs) { json.array(xs, " <> form_field_json_encoder_fn(items) <> ") }"
    _ -> schema_dispatch.imported_json_encoder_fn(ref)
  }
}

/// Returns true when `encoding[<field>].contentType` resolves to
/// `application/json` (or `application/json` with parameters such as
/// `application/json; charset=utf-8`). Per OAS 3.x this triggers the
/// per-property JSON serialisation escape hatch.
fn form_encoding_is_json(
  encoding: Dict(String, openapi.Encoding),
  field_name: String,
) -> Bool {
  case dict.get(encoding, field_name) {
    Ok(openapi.Encoding(content_type: Some(ct), ..)) ->
      case content_type.from_string(ct) {
        content_type.ApplicationJson -> True
        _ -> False
      }
    _ -> False
  }
}

/// Generate application/x-www-form-urlencoded body encoding in the client function.
pub fn generate_form_urlencoded_body(
  sb: se.StringBuilder,
  rb: openapi.RequestBody(Resolved),
  op_id: String,
  ctx: Context,
) -> se.StringBuilder {
  let media_type = first_media_type(rb)
  let encoding =
    option.map(media_type, fn(media_type) { media_type.encoding })
    |> option.unwrap(dict.new())
  let #(properties, required) =
    option.then(media_type, fn(media_type) { media_type.schema })
    |> schema_utils.resolved_object_properties(ctx)
  list.fold(
    properties,
    se.indent(sb, 1, "let form_parts = []"),
    fn(sb, property) {
      let #(name, schema_ref) = property
      emit_form_body_field(sb, name, schema_ref, required, encoding, op_id, ctx)
    },
  )
  |> se.indent(1, "let body_str = string.join(form_parts, \"&\")")
  |> se.indent(
    1,
    "let body_content_type = \"application/x-www-form-urlencoded\"",
  )
}

fn emit_form_body_field(
  sb: se.StringBuilder,
  name: String,
  schema_ref: openapi.SchemaRef,
  required: List(String),
  encoding: Dict(String, openapi.Encoding),
  op_id: String,
  ctx: Context,
) -> se.StringBuilder {
  // The hoist pass exposes inline enums under
  // `<snake_case(op_id)>_request_<field>`, matching the
  // `encode.encode_<...>_to_string` helpers `encoders.gleam` emits.
  let parent_path = naming.to_snake_case(op_id) <> "_request"
  let target = FormTarget(parts: "form_parts", level: 1)
  let key = LiteralKey(name)
  let gleam_field = naming.to_snake_case(name)
  let value = "body." <> gleam_field
  let is_required = list.contains(required, name)
  let constant =
    schema_utils.constant_property_value(schema_ref, name, required)
  let is_json =
    form_encoding_is_json(encoding, name)
    || schema_utils.contains_composite(schema_ref, ctx)
  case constant, is_json, context.resolve_schema_ref(schema_ref, ctx) {
    Some(constant), _, _ -> emit_form_constant(sb, target, key, constant)
    // The JSON escape hatch serialises the whole value as one JSON string.
    None, True, _ ->
      emit_prepend(sb, 1, "form_parts", value, is_required, "v", fn(value) {
        form_part(
          key,
          "json.to_string("
            <> form_field_json_encoder_expr(schema_ref, value)
            <> ")",
        )
      })
    None, False, Ok(openapi.ObjectSchema(..)) ->
      emit_form_object_field(
        sb,
        target,
        key,
        value,
        schema_ref,
        is_required,
        "obj",
        "fp",
        parent_path <> "_" <> gleam_field,
        ctx,
      )
    None, False, Ok(openapi.ArraySchema(items:, ..)) ->
      case context.resolve_schema_ref(items, ctx) {
        // Array of objects (Stripe `marketing_features` shape) — wire
        // format is `<field>[<i>][<prop>]=<v>`.
        Ok(openapi.ObjectSchema(..)) ->
          emit_form_array(
            sb,
            target,
            key_expression(key),
            value,
            items,
            is_required,
            parent_path <> "_" <> gleam_field,
            ctx,
          )
        // Any other array repeats the key for each element (tags=a&tags=b),
        // the OAS form,explode default.
        _ ->
          emit_prepend_items(
            sb,
            "form_parts",
            value,
            is_required,
            form_part(key, form_array_item_to_string(schema_ref, ctx)),
          )
      }
    None, False, _ ->
      emit_form_field(
        sb,
        target,
        key,
        value,
        schema_ref,
        is_required,
        name,
        parent_path,
        ctx,
      )
  }
}

/// Convert an array field's items to a string expression for form-urlencoded encoding.
/// Returns an expression that converts `item` to a String.
fn form_array_item_to_string(
  field_schema: openapi.SchemaRef,
  ctx: Context,
) -> String {
  case field_schema {
    Inline(openapi.ArraySchema(items:, ..)) ->
      schema_dispatch.schema_ref_to_string_expr(items, "item", ctx)
    _ -> "item"
  }
}

/// Emit the query entry or entries of an array parameter, or `None` when it
/// is a comma-separated value like any other parameter.
pub fn generate_array_query_param(
  sb: se.StringBuilder,
  param: NamedParam,
  ctx: Context,
) -> Option(se.StringBuilder) {
  let NamedParam(param:, name: value) = param
  let items =
    spec.parameter_schema(param)
    |> option.then(schema_utils.array_items(_, ctx))
  case items, operation_ir.effective_explode(param), param.style {
    None, _, _ -> None
    Some(items), True, _ ->
      case schema_utils.resolves_to_primitive(items, ctx) {
        // tags=a&tags=b
        True ->
          Some(emit_prepend_items(
            sb,
            "query",
            value,
            param.required,
            "#(\""
              <> param.name
              <> "\", "
              <> schema_dispatch.to_string_fn(items, ctx)
              <> "(item))",
          ))
        // Items without a string form are sent as one JSON array
        // (`<param>=<JSON array string>`), like a composite form field.
        False ->
          Some(
            emit_prepend(
              sb,
              1,
              "query",
              value,
              param.required,
              "items",
              fn(value) {
                "#(\""
                <> param.name
                <> "\", json.to_string(json.array("
                <> value
                <> ", "
                <> schema_dispatch.imported_json_encoder_fn(items)
                <> ")))"
              },
            ),
          )
      }
    Some(items), False, Some(openapi.PipeDelimitedStyle)
    | Some(items), False, Some(openapi.SpaceDelimitedStyle)
    -> Some(emit_delimited_query_param(sb, param, value, items, ctx))
    Some(_), False, _ -> None
  }
}

/// Generate non-exploded delimited array query parameter:
/// tags=a|b|c (pipeDelimited) or tags=a%20b%20c (spaceDelimited).
/// Empty arrays produce no query entry, matching the exploded path.
fn emit_delimited_query_param(
  sb: se.StringBuilder,
  param: openapi.Parameter(Resolved),
  value: String,
  items: openapi.SchemaRef,
  ctx: Context,
) -> se.StringBuilder {
  let #(empty, present) = case param.required {
    True -> #("[]", "items")
    False -> #("Some([])", "Some(items)")
  }
  let sb =
    sb
    |> se.indent(1, "let query = case " <> value <> " {")
    |> se.indent(2, empty <> " -> query")
    |> se.indent(2, present <> " -> {")
    |> se.indent(
      3,
      "let joined = string.join(list.map(items, "
        <> schema_dispatch.to_string_fn(items, ctx)
        <> "), \""
        <> operation_ir.delimiter_for_style(param.style)
        <> "\")",
    )
    |> se.indent(3, "[#(\"" <> param.name <> "\", joined), ..query]")
    |> se.indent(2, "}")
  case param.required {
    True -> sb
    False -> sb |> se.indent(2, "None -> query")
  }
  |> se.indent(1, "}")
}
