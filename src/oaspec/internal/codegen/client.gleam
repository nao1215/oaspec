import gleam/bool
import gleam/dict
import gleam/http as gleam_http
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import oaspec/internal/codegen/client_ir
import oaspec/internal/codegen/client_request
import oaspec/internal/codegen/client_response
import oaspec/internal/codegen/client_security
import oaspec/internal/codegen/context.{
  type Context, type GeneratedFile, GeneratedFile,
}
import oaspec/internal/codegen/ir_build
import oaspec/internal/codegen/operation_ir
import oaspec/internal/codegen/runtime_snippets
import oaspec/internal/codegen/schema_dispatch
import oaspec/internal/codegen/schema_utils
import oaspec/internal/openapi/spec
import oaspec/internal/util/http
import oaspec/internal/util/naming
import oaspec/internal/util/string_extra as se
import oaspec/openapi.{type Resolved, Value}

/// Generate client SDK files.
pub fn generate(ctx: Context) -> List(GeneratedFile) {
  [
    GeneratedFile(
      path: "client.gleam",
      content: generate_client(ctx),
      target: context.ClientTarget,
      write_mode: context.Overwrite,
    ),
  ]
}

/// Generate the client module with functions for each operation.
fn generate_client(ctx: Context) -> String {
  let operations = context.operations(ctx)
  let requirements = client_ir.analyze(ctx)
  let raw_when = fn(sb, condition, snippet) {
    case condition {
      True -> se.raw(sb, snippet)
      False -> sb
    }
  }
  let sb =
    se.file_header(context.version)
    |> se.imports(client_ir.imports(requirements, ctx))
    |> se.doc_comment("HTTP client errors.")
    |> se.line("pub type ClientError {")
    |> se.indent(1, "TransportError(error: transport.TransportError)")
    |> se.indent(1, "DecodeFailure(detail: String)")
    |> se.indent(1, "InvalidResponse(detail: String)")
    |> se.indent(1, "UnexpectedStatus(")
    |> se.indent(2, "status: Int,")
    |> se.indent(2, "headers: List(#(String, String)),")
    |> se.indent(2, "body: transport.Body,")
    |> se.indent(1, ")")
  let sb = case requirements.needs_guards {
    True ->
      sb
      |> se.indent(1, "ValidationError(errors: List(guards.ValidationFailure))")
    False -> sb
  }
  let sb =
    sb
    |> se.line("}")
    |> se.blank_line()
    |> generate_default_base_url(ctx)
    |> raw_when(requirements.needs_text_helper, runtime_snippets.text_body)
    |> raw_when(requirements.needs_bytes_helper, runtime_snippets.bytes_body)
    |> raw_when(operations != [], runtime_snippets.await_response)
  list.fold(operations, sb, fn(sb, operation) {
    generate_client_function(sb, operation, ctx)
  })
  |> se.to_string
  |> drop_unused_encode_import(ctx)
}

/// The `types` and `encode` modules are imported together whenever an
/// operation uses a component schema, but a client whose operations only
/// read typed responses never calls into `encode`, and Gleam warns
/// about the unused import. Every call the client makes into it is an
/// `encode.encode_*` function.
fn drop_unused_encode_import(content: String, ctx: Context) -> String {
  let import_line = "import " <> context.config(ctx).package <> "/encode\n"
  case string.split_once(content, import_line) {
    Ok(#(before, after)) ->
      case string.contains(after, "encode.encode_") {
        True -> content
        False -> before <> after
      }
    Error(Nil) -> content
  }
}

/// The server's URL with every variable replaced by its default.
fn default_server_url(server: openapi.Server) -> String {
  schema_utils.sorted_entries(server.variables)
  |> list.fold(server.url, fn(url, entry) {
    let #(name, variable) = entry
    string.replace(url, "{" <> name <> "}", variable.default)
  })
}

/// Generate the default_base_url function (only when servers are declared).
fn generate_default_base_url(
  sb: se.StringBuilder,
  ctx: Context,
) -> se.StringBuilder {
  case context.spec(ctx).servers {
    [] -> sb
    [first_server, ..] -> {
      let sb =
        se.doc_comment(sb, "Default base URL declared by the OpenAPI spec.")
      let sb = case schema_utils.sorted_entries(first_server.variables) {
        [] -> sb
        variables -> {
          let defaults =
            list.map(variables, fn(entry) {
              let #(name, variable) = entry
              name <> " = \"" <> variable.default <> "\""
            })
          se.doc_comment(sb, "Defaults: " <> string.join(defaults, ", "))
        }
      }
      sb
      |> se.line("pub fn default_base_url() -> String {")
      |> se.indent(1, "\"" <> default_server_url(first_server) <> "\"")
      |> se.line("}")
      |> se.blank_line()
    }
  }
}

/// Emit one query entry per property of a deepObject
/// parameter. Primitive properties become `name[prop]=value`; nested
/// object properties recurse one level into `name[outer][inner]=value`
/// for each inner field.
fn emit_deep_object_query_param(
  sb: se.StringBuilder,
  param: client_request.NamedParam,
  op_id: String,
  ctx: Context,
) -> se.StringBuilder {
  let client_request.NamedParam(param:, name:) = param
  let #(properties, required) =
    schema_utils.resolved_object_properties(spec.parameter_schema(param), ctx)
  // The hoist pass exposes deepObject param schemas under
  // `<snake_case(op_id)>_param_<param_name>`, matching the
  // `encode.encode_<...>_to_string` helpers `encoders.gleam` mints.
  let parent_path =
    naming.to_snake_case(op_id) <> "_param_" <> naming.to_snake_case(param.name)
  use sb, record <- within_optional(sb, name, param.required, "v")
  use sb, #(prop_name, prop_ref) <- list.fold(properties, sb)
  emit_deep_object_property(
    sb,
    param.name <> "[" <> prop_name <> "]",
    record <> "." <> naming.to_snake_case(prop_name),
    prop_ref,
    list.contains(required, prop_name),
    prop_name,
    parent_path,
    ctx,
  )
}

/// Emit statements that add to `query`, given the expression of a record
/// that is `Option`al unless `required`. The statements see an optional
/// record as `variable`, and are skipped when it is `None`.
fn within_optional(
  sb: se.StringBuilder,
  value: String,
  required: Bool,
  variable: String,
  emit: fn(se.StringBuilder, String) -> se.StringBuilder,
) -> se.StringBuilder {
  use <- bool.lazy_guard(required, fn() { emit(sb, value) })
  sb
  |> se.indent(1, "let query = case " <> value <> " {")
  |> se.indent(2, "Some(" <> variable <> ") -> {")
  |> emit(variable)
  |> se.indent(2, "  query")
  |> se.indent(2, "}")
  |> se.indent(2, "None -> query")
  |> se.indent(1, "}")
}

fn emit_deep_object_property(
  sb: se.StringBuilder,
  key: String,
  field_access: String,
  prop_ref: openapi.SchemaRef,
  is_required: Bool,
  prop_name: String,
  parent_path: String,
  ctx: Context,
) -> se.StringBuilder {
  case context.resolve_schema_ref(prop_ref, ctx) {
    Ok(openapi.ObjectSchema(properties:, ..)) -> {
      // The hoist pass exposes each nested deepObject sub-object under
      // `<parent_path>_<outer_prop>`, so inline-enum encoders for inner
      // fields resolve relative to that path.
      let inner_path = parent_path <> "_" <> naming.to_snake_case(prop_name)
      use sb, record <- within_optional(
        sb,
        field_access,
        is_required,
        "v_outer",
      )
      use sb, #(inner_name, inner_ref) <- list.fold(
        schema_utils.sorted_entries(properties),
        sb,
      )
      // FIXME: every inner field is read as optional, but `ir_build` leaves
      // the ones in the object's `required` list unwrapped, so the generated
      // client does not compile when there is one.
      emit_deep_object_query_entry(
        sb,
        key <> "[" <> inner_name <> "]",
        record <> "." <> naming.to_snake_case(inner_name),
        deep_object_value_expr(inner_ref, inner_name, inner_path, ctx),
        False,
      )
    }
    // Composite (`oneOf` / `anyOf` / `allOf`) properties don't fit
    // the bracketed-string wire format; emit them via the JSON
    // escape hatch (`parent[<prop>]=<JSON string>`), the same shape
    // used for form-urlencoded bodies.
    Ok(openapi.OneOfSchema(..))
    | Ok(openapi.AnyOfSchema(..))
    | Ok(openapi.AllOfSchema(..)) ->
      emit_deep_object_query_entry(
        sb,
        key,
        field_access,
        "json.to_string("
          <> schema_dispatch.imported_json_encoder_expr(prop_ref, "v_inner")
          <> ")",
        is_required,
      )
    _ ->
      emit_deep_object_query_entry(
        sb,
        key,
        field_access,
        deep_object_value_expr(prop_ref, prop_name, parent_path, ctx),
        is_required,
      )
  }
}

/// The String expression for a deepObject property whose value is bound to
/// `v_inner`.
fn deep_object_value_expr(
  prop_ref: openapi.SchemaRef,
  prop_name: String,
  parent_path: String,
  ctx: Context,
) -> String {
  let complex_items = case context.resolve_schema_ref(prop_ref, ctx) {
    Ok(openapi.ArraySchema(items:, ..)) ->
      case schema_utils.resolves_to_primitive(items, ctx) {
        True -> None
        False -> Some(items)
      }
    _ -> None
  }
  case complex_items, prop_ref {
    // There's no string representation for `List(<RecordType>)` (Stripe
    // exposes `filter.applicability_scope.prices: [...]`), so it takes the
    // JSON escape hatch.
    Some(items), _ ->
      "json.to_string(json.array(v_inner, "
      <> schema_dispatch.imported_json_encoder_fn(items)
      <> "))"
    // Inline-enum properties (Stripe's `scope.type`, `flow_data.type`,
    // …) need the matching `encode.encode_<...>_to_string` helper, not
    // the raw value — `schema_ref_to_string_expr` only resolves named
    // `$ref` enums.
    None, openapi.Inline(openapi.StringSchema(enum_values: [_, ..], ..)) ->
      "encode.encode_"
      <> naming.to_snake_case(ir_build.inline_enum_type_name_for(
        parent_path,
        prop_name,
        ctx,
      ))
      <> "_to_string(v_inner)"
    None, _ ->
      schema_dispatch.schema_ref_to_string_expr(prop_ref, "v_inner", ctx)
  }
}

/// Emit the statement that adds a parameter to the front of the list named
/// `target`, stringified and passed through `entry`.
fn emit_param(
  sb: se.StringBuilder,
  target: String,
  param: client_request.NamedParam,
  ctx: Context,
  entry: fn(String) -> String,
) -> se.StringBuilder {
  let client_request.NamedParam(param:, name:) = param
  use value <- client_request.emit_prepend(
    sb,
    1,
    target,
    name,
    param.required,
    "v",
  )
  entry(client_request.param_to_string_expr(param, value, ctx))
}

fn emit_query_param(
  sb: se.StringBuilder,
  param: client_request.NamedParam,
  op_id: String,
  ctx: Context,
) -> se.StringBuilder {
  // DeepObject params expand each property into a
  // bracketed-key query entry (`filter[name]=value` …) instead
  // of trying to stringify the typed record into a single tuple.
  use <- bool.lazy_guard(
    operation_ir.is_deep_object_param(param.param, ctx),
    fn() { emit_deep_object_query_param(sb, param, op_id, ctx) },
  )
  use <- option.lazy_unwrap(client_request.generate_array_query_param(
    sb,
    param,
    ctx,
  ))
  use value <- emit_param(sb, "query", param, ctx)
  "#(\"" <> param.param.name <> "\", " <> value <> ")"
}

fn http_method_expr(method: gleam_http.Method) -> String {
  case method {
    gleam_http.Get -> "http.Get"
    gleam_http.Post -> "http.Post"
    gleam_http.Put -> "http.Put"
    gleam_http.Delete -> "http.Delete"
    gleam_http.Patch -> "http.Patch"
    gleam_http.Head -> "http.Head"
    gleam_http.Options -> "http.Options"
    gleam_http.Trace -> "http.Trace"
    gleam_http.Connect -> "http.Connect"
    gleam_http.Other(name) -> "http.Other(\"" <> name <> "\")"
  }
}

/// Generate the client functions for a single operation: sync and async call
/// helpers, request builder, response decoder, and request-record wrappers.
fn generate_client_function(
  sb: se.StringBuilder,
  operation: context.AnalyzedOperation,
  ctx: Context,
) -> se.StringBuilder {
  let context.AnalyzedOperation(operation_id: op_id, operation: details, ..) =
    operation
  let fn_name = naming.operation_to_function_name(op_id)
  let build_fn = "build_" <> fn_name <> "_request"
  let decode_fn = "decode_" <> fn_name <> "_response"
  // The names below are oaspec's, not the spec author's, so they are the ones
  // that yield when an operation already claims them (GitHub declares both
  // `pulls/merge` and `pulls/merge-async`).
  let taken_names = context.operation_function_names(ctx)
  let async_fn = naming.derived_function_name(fn_name, "_async", taken_names)
  let result_type =
    "Result(response_types."
    <> naming.schema_to_type_name(op_id)
    <> "Response, ClientError)"
  let params = client_request.named_params(details)
  let params_signature =
    client_request.build_param_list(params, details, op_id, ctx)
  let build_call = build_fn <> build_call_args(params, details)

  // The send-first composition function. Validation is handled inside
  // build_<op>_request; here we just wire build → send → decode.
  let sb =
    option.values([
      details.summary,
      details.description,
      content_types_doc(details),
    ])
    |> list.fold(sb, se.doc_comment)
    |> se.line(
      "pub fn "
      <> fn_name
      <> "(send send: transport.Send"
      <> params_signature
      <> ") -> "
      <> result_type
      <> " {",
    )
    |> se.indent(1, "use req <- result.try(" <> build_call <> ")")
    |> se.indent(1, "use resp <- result.try(")
    |> se.indent(2, "send(req)")
    |> se.indent(2, "|> result.map_error(TransportError),")
    |> se.indent(1, ")")
    |> se.indent(1, decode_fn <> "(resp)")
    |> se.line("}")
    |> se.blank_line()
    |> se.doc_comment(
      "Async transport variant of "
      <> fn_name
      <> ". Resolves to the typed response or a client error."
      <> async_rename_note(fn_name, async_fn),
    )
    |> se.line(
      "pub fn "
      <> async_fn
      <> "(async_send async_send: transport.AsyncSend"
      <> params_signature
      <> ") -> transport.Async("
      <> result_type
      <> ") {",
    )
    |> se.indent(1, "case " <> build_call <> " {")
    |> se.indent(
      2,
      "Ok(req) -> await_response(async_send(req), " <> decode_fn <> ")",
    )
    |> se.indent(2, "Error(error) -> transport.resolve(Error(error))")
    |> se.indent(1, "}")
    |> se.line("}")
    |> se.blank_line()
    |> se.doc_comment(
      "Build the transport request for "
      <> fn_name
      <> " without sending it. Useful for testing and for adding custom transport middleware.",
    )
    |> se.line(
      "pub fn "
      <> build_fn
      <> "("
      <> trim_leading_comma(params_signature)
      <> ") -> Result(transport.Request, ClientError) {",
    )
    |> generate_build_body(operation, params, ctx)
    |> se.line("}")
    |> se.blank_line()
    |> se.doc_comment(
      "Decode a transport response into the typed response variant for "
      <> fn_name
      <> ".",
    )
    |> se.line(
      "pub fn "
      <> decode_fn
      <> "(resp: transport.Response) -> "
      <> result_type
      <> " {",
    )
    |> generate_response_cases(op_id, details)
    |> se.line("}")
    |> se.blank_line()

  case client_request.build_request_object_call_args(params, details) {
    Some(call_args) -> {
      let request_parameter =
        ", request request: request_types."
        <> naming.schema_to_type_name(op_id)
        <> "Request"
      sb
      |> se.doc_comment(
        "Request-object wrapper. Delegates to "
        <> fn_name
        <> " with fields unpacked from the request record.",
      )
      |> se.line(
        "pub fn "
        <> naming.derived_function_name(fn_name, "_with_request", taken_names)
        <> "(send send: transport.Send"
        <> request_parameter
        <> ") -> "
        <> result_type
        <> " {",
      )
      |> se.indent(1, fn_name <> "(send" <> call_args <> ")")
      |> se.line("}")
      |> se.blank_line()
      |> se.doc_comment(
        "Async request-object wrapper. Delegates to "
        <> async_fn
        <> " with fields unpacked from the request record.",
      )
      |> se.line(
        "pub fn "
        <> naming.derived_function_name(
          fn_name,
          "_with_request_async",
          taken_names,
        )
        <> "(async_send async_send: transport.AsyncSend"
        <> request_parameter
        <> ") -> transport.Async("
        <> result_type
        <> ") {",
      )
      |> se.indent(1, async_fn <> "(async_send" <> call_args <> ")")
      |> se.line("}")
      |> se.blank_line()
    }
    None -> sb
  }
}

fn content_types_doc(
  operation: openapi.Operation(Resolved),
) -> option.Option(String) {
  use body <- option.then(client_request.request_body(operation))
  use <- bool.guard(!client_request.has_several_content_types(body), None)
  let names =
    schema_utils.sorted_entries(body.content)
    |> list.map(fn(entry) { entry.0 })
  Some("Supported content types: " <> string.join(names, ", "))
}

/// The `case resp.status` that decodes every declared response.
fn generate_response_cases(
  sb: se.StringBuilder,
  op_id: String,
  operation: openapi.Operation(Resolved),
) -> se.StringBuilder {
  let responses = http.sort_response_entries(dict.to_list(operation.responses))
  let sb =
    list.fold(responses, se.indent(sb, 1, "case resp.status {"), fn(sb, entry) {
      let #(status_code, ref_or) = entry
      case ref_or {
        Value(response) ->
          client_response.generate_response(sb, op_id, status_code, response)
        openapi.Ref(_) -> sb
      }
    })
  case dict.has_key(operation.responses, openapi.DefaultStatus) {
    True -> sb
    False ->
      sb
      |> se.indent(2, "_ ->")
      |> se.indent(3, "Error(UnexpectedStatus(")
      |> se.indent(4, "status: resp.status,")
      |> se.indent(4, "headers: resp.headers,")
      |> se.indent(4, "body: resp.body,")
      |> se.indent(3, "))")
  }
  |> se.indent(1, "}")
}

/// Say so in the generated doc comment when the async variant could not take
/// the `<op>_async` name a reader would look for, so the rename is visible
/// where it is used rather than only in oaspec's release notes.
fn async_rename_note(fn_name: String, async_fn: String) -> String {
  use <- bool.guard(async_fn == fn_name <> "_async", "")
  " Named `"
  <> async_fn
  <> "` rather than `"
  <> fn_name
  <> "_async` because another operation in this spec already generates `"
  <> fn_name
  <> "_async`."
}

/// Build the call-args list passed from `<op>` to `build_<op>_request`.
fn build_call_args(
  params: List(client_request.NamedParam),
  operation: openapi.Operation(Resolved),
) -> String {
  let names = list.map(params, fn(param) { param.name })
  let body_names = case client_request.request_body(operation) {
    Some(body) ->
      case client_request.has_several_content_types(body) {
        True -> ["content_type", "body"]
        False -> ["body"]
      }
    None -> []
  }
  let arguments =
    list.append(names, body_names)
    |> list.map(fn(name) { name <> ": " <> name })
  "(" <> string.join(arguments, ", ") <> ")"
}

/// Trim a leading ", " from a parameter list snippet so it can stand on
/// its own as the argument list of `build_<op>_request`.
fn trim_leading_comma(parameters: String) -> String {
  case parameters {
    ", " <> rest -> rest
    _ -> parameters
  }
}

/// Body of `build_<op>_request`. Validates request body, builds path /
/// query / headers / body / security, and assembles the
/// `transport.Request` literal.
fn generate_build_body(
  sb: se.StringBuilder,
  operation: context.AnalyzedOperation,
  params: List(client_request.NamedParam),
  ctx: Context,
) -> se.StringBuilder {
  let context.AnalyzedOperation(operation_id:, operation:, path:, method:) =
    operation
  let params_in = fn(location) {
    list.filter(params, fn(param) { param.param.in_ == location })
  }
  let header_params = params_in(openapi.InHeader)
  let cookie_params = params_in(openapi.InCookie)
  let body = client_request.request_body(operation)

  use sb <- within_body_validation(sb, body, ctx)
  let sb =
    list.fold(
      params_in(openapi.InPath),
      se.indent(sb, 1, "let path = \"" <> path <> "\""),
      fn(sb, param) {
        let client_request.NamedParam(param:, name:) = param
        se.indent(
          sb,
          1,
          "let path = string.replace(path, \"{"
            <> param.name
            <> "}\", uri.percent_encode("
            <> client_request.param_to_string_expr(param, name, ctx)
            <> "))",
        )
      },
    )

  // Query as List(#(String, String)) — raw values, adapter encodes.
  let sb = se.indent(sb, 1, "let query = []")
  let sb = case params_in(openapi.InQuery) {
    [] -> sb
    query_params ->
      list.fold(query_params, sb, fn(sb, param) {
        emit_query_param(sb, param, operation_id, ctx)
      })
      |> se.indent(1, "let query = list.reverse(query)")
  }

  let sb =
    list.fold(
      header_params,
      se.indent(sb, 1, "let headers = []"),
      fn(sb, param) {
        use value <- emit_param(sb, "headers", param, ctx)
        "#(\"" <> string.lowercase(param.param.name) <> "\", " <> value <> ")"
      },
    )
    |> emit_cookie_header(cookie_params, ctx)
  // Reverse only when something was prepended; an empty list is a
  // no-op for `list.reverse` but still requires the import.
  let sb = case header_params, cookie_params {
    [], [] -> sb
    _, _ -> sb |> se.indent(1, "let headers = list.reverse(headers)")
  }

  let sb = case body {
    Some(body) ->
      sb
      |> generate_body_emission(body, operation_id, ctx)
      |> emit_content_type_header(body)
    None -> sb |> se.indent(1, "let body = transport.EmptyBody")
  }

  let base_url = case operation.servers, context.spec(ctx).servers {
    [server, ..], _ -> "Some(\"" <> default_server_url(server) <> "\")"
    [], [_, ..] -> "Some(default_base_url())"
    [], [] -> "None"
  }
  let security =
    option.unwrap(operation.security, context.spec(ctx).security)
    |> client_security.render_security_metadata(ctx, _)
  sb
  |> se.indent(1, "Ok(transport.Request(")
  |> se.indent(2, "method: " <> http_method_expr(method) <> ",")
  |> se.indent(2, "base_url: " <> base_url <> ",")
  |> se.indent(2, "path: path,")
  |> se.indent(2, "query: query,")
  |> se.indent(2, "headers: headers,")
  |> se.indent(2, "body: body,")
  |> se.indent(2, "security: " <> security <> ",")
  |> se.indent(1, "))")
}

/// With `validate` on and a body whose schema has a validator, emit the
/// rest of the function inside the arm for a valid body.
fn within_body_validation(
  sb: se.StringBuilder,
  body: option.Option(openapi.RequestBody(Resolved)),
  ctx: Context,
  emit: fn(se.StringBuilder) -> se.StringBuilder,
) -> se.StringBuilder {
  let validator = case body {
    Some(body) -> client_ir.body_validator(body, ctx)
    None -> Error(Nil)
  }
  case validator, body {
    Ok(name), Some(body) -> {
      let validate = "guards.validate_" <> naming.to_snake_case(name)
      case body.required {
        True ->
          sb
          |> se.indent(1, "case " <> validate <> "(body) {")
          |> se.indent(2, "Error(errors) -> Error(ValidationError(errors:))")
          |> se.indent(2, "Ok(_) -> {")
        False ->
          sb
          |> se.indent(1, "let validation_errors = case body {")
          |> se.indent(2, "Some(b) -> case " <> validate <> "(b) {")
          |> se.indent(3, "Error(errors) -> errors")
          |> se.indent(3, "Ok(_) -> []")
          |> se.indent(2, "}")
          |> se.indent(2, "None -> []")
          |> se.indent(1, "}")
          |> se.indent(1, "case validation_errors {")
          |> se.indent(
            2,
            "[_, ..] -> Error(ValidationError(errors: validation_errors))",
          )
          |> se.indent(2, "[] -> {")
      }
      |> emit
      |> se.indent(1, "}")
      |> se.indent(1, "}")
    }
    _, _ -> emit(sb)
  }
}

/// Cookies are bundled into a single "cookie" header.
fn emit_cookie_header(
  sb: se.StringBuilder,
  cookie_params: List(client_request.NamedParam),
  ctx: Context,
) -> se.StringBuilder {
  use <- bool.guard(cookie_params == [], sb)
  list.fold(
    cookie_params,
    se.indent(sb, 1, "let cookie_parts = []"),
    fn(sb, param) {
      use value <- emit_param(sb, "cookie_parts", param, ctx)
      "\"" <> param.param.name <> "=\" <> uri.percent_encode(" <> value <> ")"
    },
  )
  |> se.indent(1, "let headers = case cookie_parts {")
  |> se.indent(2, "[] -> headers")
  |> se.indent(
    2,
    "_ -> [#(\"cookie\", string.join(cookie_parts, \"; \")), ..headers]",
  )
  |> se.indent(1, "}")
}

fn emit_content_type_header(
  sb: se.StringBuilder,
  body: openapi.RequestBody(Resolved),
) -> se.StringBuilder {
  let content_type = case dict.keys(body.content) {
    [] -> None
    // multipart/form-urlencoded: helper left `body_content_type`
    // in scope (boundary-augmented for multipart).
    ["multipart/form-data"] | ["application/x-www-form-urlencoded"] ->
      Some("body_content_type")
    [name] -> Some("\"" <> name <> "\"")
    // Multi-content: user-provided value via `content_type:` arg.
    [_, _, ..] -> Some("content_type")
  }
  case content_type {
    None -> sb
    Some(content_type) -> {
      let headers = "[#(\"content-type\", " <> content_type <> "), ..headers]"
      case body.required {
        True -> sb |> se.indent(1, "let headers = " <> headers)
        False ->
          sb
          |> se.indent(1, "let headers = case body {")
          |> se.indent(2, "transport.EmptyBody -> headers")
          |> se.indent(2, "_ -> " <> headers)
          |> se.indent(1, "}")
      }
    }
  }
}

/// Emit the body construction. Sets `body: transport.Body` in the
/// generated scope. Multi-content uses the user-provided `body: String`
/// directly; single-content encodes per its schema.
fn generate_body_emission(
  sb: se.StringBuilder,
  rb: openapi.RequestBody(Resolved),
  op_id: String,
  ctx: Context,
) -> se.StringBuilder {
  let emit_body = fn(variable, transport_body) {
    case rb.required {
      True -> sb |> se.indent(1, "let body = " <> transport_body("body"))
      False ->
        sb
        |> se.indent(1, "let body = case body {")
        |> se.indent(
          2,
          "Some(" <> variable <> ") -> " <> transport_body(variable),
        )
        |> se.indent(2, "None -> transport.EmptyBody")
        |> se.indent(1, "}")
    }
  }
  let text_body = fn(value) { "transport.TextBody(" <> value <> ")" }
  case dict.keys(rb.content) {
    [] -> sb |> se.indent(1, "let body = transport.EmptyBody")
    // Plain-text bodies must travel as the raw string the caller supplies;
    // the schema-aware encoder would JSON-quote it.
    [_, _, ..] | ["text/plain"] -> emit_body("b", text_body)
    // `*/*` is treated as a synonym for
    // application/octet-stream — body is `BitArray`, wrapped in
    // `BytesBody` instead of being run through the JSON encoder.
    ["application/octet-stream"] | ["*/*"] ->
      emit_body("b", fn(value) { "transport.BytesBody(" <> value <> ")" })
    ["multipart/form-data"] ->
      emit_encoded_body(sb, rb.required, fn(sb) {
        client_request.generate_multipart_body(sb, rb, op_id, ctx)
      })
    ["application/x-www-form-urlencoded"] ->
      emit_encoded_body(sb, rb.required, fn(sb) {
        client_request.generate_form_urlencoded_body(sb, rb, op_id, ctx)
      })
    [_] ->
      emit_body("body", fn(_) {
        text_body(client_request.get_body_encode_expr(rb, op_id))
      })
  }
}

/// Emit a body built by `encode`, whose statements read `body.<field>` and
/// leave `body_str` and `body_content_type` in scope.
///
/// An optional body is bound as `Option(<RequestType>)`, so it is unwrapped
/// first. `None` gives `transport.EmptyBody` (not `transport.TextBody("")`),
/// because the header logic suppresses `content-type` only for `EmptyBody`.
fn emit_encoded_body(
  sb: se.StringBuilder,
  required: Bool,
  encode: fn(se.StringBuilder) -> se.StringBuilder,
) -> se.StringBuilder {
  case required {
    True ->
      encode(sb) |> se.indent(1, "let body = transport.TextBody(body_str)")
    False ->
      sb
      |> se.indent(1, "let #(body_str, body_content_type) = case body {")
      |> se.indent(2, "Some(body) -> {")
      |> encode
      |> se.indent(3, "#(body_str, body_content_type)")
      |> se.indent(2, "}")
      |> se.indent(2, "None -> #(\"\", \"\")")
      |> se.indent(1, "}")
      |> se.indent(1, "let body = case body {")
      |> se.indent(2, "Some(_) -> transport.TextBody(body_str)")
      |> se.indent(2, "None -> transport.EmptyBody")
      |> se.indent(1, "}")
  }
}

/// Prepend `#(key, value_expr)` to `query`, with `value_expr` reading the
/// property through `v_inner`. An optional property adds the entry only
/// when it is `Some`.
fn emit_deep_object_query_entry(
  sb: se.StringBuilder,
  key: String,
  field_access: String,
  value_expr: String,
  is_required: Bool,
) -> se.StringBuilder {
  let entry = "[#(\"" <> key <> "\", " <> value_expr <> "), ..query]"
  case is_required {
    True ->
      sb
      |> se.indent(1, "let query = {")
      |> se.indent(2, "let v_inner = " <> field_access)
      |> se.indent(2, entry)
      |> se.indent(1, "}")
    False ->
      sb
      |> se.indent(1, "let query = case " <> field_access <> " {")
      |> se.indent(2, "Some(v_inner) -> " <> entry)
      |> se.indent(2, "None -> query")
      |> se.indent(1, "}")
  }
}
