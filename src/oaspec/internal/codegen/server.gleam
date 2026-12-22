import gleam/bool
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import oaspec/config
import oaspec/internal/codegen/context.{
  type Context, type GeneratedFile, GeneratedFile,
}
import oaspec/internal/codegen/guards
import oaspec/internal/codegen/import_analysis
import oaspec/internal/codegen/operation_ir
import oaspec/internal/codegen/router_ir
import oaspec/internal/codegen/runtime_snippets
import oaspec/internal/codegen/schema_dispatch
import oaspec/internal/codegen/server_request_decode as decode_helpers
import oaspec/internal/openapi/dedup
import oaspec/internal/openapi/spec
import oaspec/internal/util/content_type
import oaspec/internal/util/http
import oaspec/internal/util/naming
import oaspec/internal/util/string_extra as se
import oaspec/openapi.{type Resolved, Inline, Reference, Value}

/// Generate server stub files.
///
/// The handler surface is split in two:
///
/// - `handlers.gleam` carries user-editable panic stubs and is emitted
///   only on first generation (`SkipIfExists`). Re-running
///   `oaspec generate` leaves it alone, so user implementations
///   survive regeneration.
/// - `handlers_generated.gleam` is a sealed delegator that `router.gleam`
///   imports. Each operation forwards to `handlers.<op_name>(req)`. It
///   is always overwritten so the wiring stays in lock-step with the
///   spec.
///
/// With `handlers: per_operation` the user-owned side is split further:
/// `handlers.gleam` carries only `State`, and each operation gets its
/// own `handlers/<operation>.gleam` stub (also `SkipIfExists`), so an
/// operation added to the spec gets a stub on the next run.
pub fn generate(ctx: Context) -> List(GeneratedFile) {
  let operations = context.operations(ctx)
  let owned_file = fn(path, content) {
    GeneratedFile(
      path:,
      content:,
      target: context.ServerTarget,
      write_mode: context.Overwrite,
    )
  }
  let user_file = fn(path, content) {
    GeneratedFile(
      path:,
      content:,
      target: context.ServerTarget,
      write_mode: context.SkipIfExists,
    )
  }
  let handler_files = case context.config(ctx).handler_layout {
    config.SingleFile -> [
      user_file("handlers.gleam", generate_handlers(ctx, operations)),
      owned_file(
        "handlers_generated.gleam",
        generate_handlers_generated(ctx, operations),
      ),
    ]
    config.PerOperation ->
      list.flatten([
        [user_file("handlers.gleam", generate_state_only_handlers())],
        list.map(operations, fn(operation) {
          user_file(
            "handlers/"
              <> naming.operation_to_function_name(operation.operation_id)
              <> ".gleam",
            generate_operation_handler(ctx, operation),
          )
        }),
        [
          owned_file(
            "handlers_generated.gleam",
            generate_per_operation_handlers_generated(ctx, operations),
          ),
        ],
      ])
  }
  list.append(handler_files, [
    owned_file("router.gleam", generate_router(ctx, operations)),
  ])
}

/// Generate the user-owned `handlers.gleam`. Emitted only on first
/// generation; the writer's `SkipIfExists` mode prevents subsequent
/// runs from clobbering the user's implementation. The `// DO NOT EDIT`
/// banner is intentionally absent — the user owns this file.
fn generate_handlers(
  ctx: Context,
  operations: List(context.AnalyzedOperation),
) -> String {
  let package = context.config(ctx).package
  let header =
    se.new()
    |> se.line(
      "//// Implement these handler functions. This file is emitted once",
    )
    |> se.line(
      "//// by `oaspec generate` and skipped on subsequent runs, so your",
    )
    |> se.line("//// edits survive regeneration. Router wiring lives in")
    |> se.line("//// `handlers_generated.gleam`, which delegates here.")
    |> se.blank_line()
    |> se.imports([package <> "/request_types", package <> "/response_types"])
    |> state_type()

  // Callbacks are parsed and resolved but NOT emitted as handler stubs.
  // A stub without request type, response type or execution path would
  // mislead more than help, so callbacks are documented as
  // parsed-but-not-codegen.
  list.fold(operations, header, generate_handler) |> se.to_string
}

/// Emit the user-owned `State` type shared by every handler.
fn state_type(sb: se.StringBuilder) -> se.StringBuilder {
  sb
  |> se.doc_comment("Application state passed to every handler.")
  |> se.doc_comment(
    "Add fields here for DB connections, config, loggers, etc. Construct a value of this type in your `main` and pass it to `router.route` as the first argument.",
  )
  |> se.line("pub type State {")
  |> se.indent(1, "State")
  |> se.line("}")
  |> se.blank_line()
}

/// Generate the user-owned `handlers.gleam` for `handlers: per_operation`.
/// It holds only `State`; the stubs live in `handlers/<operation>.gleam`.
fn generate_state_only_handlers() -> String {
  se.new()
  |> se.line("//// Application state shared by the handlers in `handlers/`.")
  |> se.line("//// This file is emitted once by `oaspec generate` and skipped")
  |> se.line("//// on subsequent runs, so your edits survive regeneration.")
  |> se.blank_line()
  |> state_type()
  |> se.to_string()
}

/// Generate the user-owned `handlers/<operation>.gleam` stub for
/// `handlers: per_operation`. Emitted only when the file does not exist.
fn generate_operation_handler(
  ctx: Context,
  operation: context.AnalyzedOperation,
) -> String {
  let package = context.config(ctx).package
  se.new()
  |> se.line("//// Implement this handler. This file is emitted once by")
  |> se.line("//// `oaspec generate` and skipped on subsequent runs, so your")
  |> se.line("//// edits survive regeneration.")
  |> se.blank_line()
  |> se.imports(
    import_analysis.needed_modules([
      #(True, package <> "/handlers.{type State}"),
      #(has_handler_params(operation.operation), package <> "/request_types"),
      #(True, package <> "/response_types"),
    ]),
  )
  |> generate_handler(operation)
  |> se.to_string()
}

/// Generate `handlers_generated.gleam` for `handlers: per_operation`.
/// Each operation forwards to `handlers/<operation>.gleam`, imported
/// under a `_handler` alias so an operation named like another
/// generated module (`request_types`, `handlers`) does not collide.
fn generate_per_operation_handlers_generated(
  ctx: Context,
  operations: List(context.AnalyzedOperation),
) -> String {
  let package = context.config(ctx).package
  let handler_module = fn(operation: context.AnalyzedOperation) {
    naming.operation_to_function_name(operation.operation_id)
  }
  let handler_imports =
    list.map(operations, fn(operation) {
      let name = handler_module(operation)
      package <> "/handlers/" <> name <> " as " <> name <> "_handler"
    })
  let header =
    se.file_header(context.version)
    |> se.imports(
      list.flatten([
        [package <> "/handlers"],
        handler_imports,
        [package <> "/request_types", package <> "/response_types"],
      ]),
    )
  list.fold(operations, header, fn(sb, operation) {
    generate_handler_delegator(
      sb,
      operation,
      handler_module(operation) <> "_handler",
    )
  })
  |> se.to_string
}

/// True when the handler for `operation` takes a request argument.
fn has_handler_params(operation: openapi.Operation(Resolved)) -> Bool {
  operation.parameters != [] || option.is_some(operation.request_body)
}

/// Generate `handlers_generated.gleam`, a sealed delegator that the
/// router imports. Each operation forwards to `handlers.<op_name>(req)`.
/// This file carries the `// DO NOT EDIT` banner and is
/// always overwritten so router/handler wiring stays in sync with the
/// spec without touching the user's `handlers.gleam`.
fn generate_handlers_generated(
  ctx: Context,
  operations: List(context.AnalyzedOperation),
) -> String {
  let package = context.config(ctx).package
  let header =
    se.file_header(context.version)
    |> se.imports([
      package <> "/handlers",
      package <> "/request_types",
      package <> "/response_types",
    ])
  list.fold(operations, header, fn(sb, operation) {
    generate_handler_delegator(sb, operation, "handlers")
  })
  |> se.to_string
}

/// Generate a single delegator function in `handlers_generated.gleam`
/// that forwards to `<target_module>.<op_name>`.
fn generate_handler_delegator(
  sb: se.StringBuilder,
  operation: context.AnalyzedOperation,
  target_module: String,
) -> se.StringBuilder {
  let arguments = case has_handler_params(operation.operation) {
    True -> "(state, req)"
    False -> "(state)"
  }
  sb
  |> open_handler(operation, "handlers.State")
  |> se.indent(
    1,
    target_module
      <> "."
      <> naming.operation_to_function_name(operation.operation_id)
      <> arguments,
  )
  |> se.line("}")
  |> se.blank_line()
}

/// Open the function that handles `operation`.
fn open_handler(
  sb: se.StringBuilder,
  operation: context.AnalyzedOperation,
  state_type: String,
) -> se.StringBuilder {
  let type_name = naming.schema_to_type_name(operation.operation_id)
  let request_parameter = case has_handler_params(operation.operation) {
    True -> ", req: request_types." <> type_name <> "Request"
    False -> ""
  }
  sb
  |> se.line(
    "pub fn "
    <> naming.operation_to_function_name(operation.operation_id)
    <> "(state: "
    <> state_type
    <> request_parameter
    <> ") -> response_types."
    <> type_name
    <> "Response {",
  )
}

/// Generate a single handler stub.
fn generate_handler(
  sb: se.StringBuilder,
  operation: context.AnalyzedOperation,
) -> se.StringBuilder {
  let sb =
    [operation.operation.summary, operation.operation.description]
    |> option.values
    |> list.fold(sb, se.doc_comment)
    |> open_handler(operation, "State")
    |> se.indent(1, "let _ = state")
  let sb = case has_handler_params(operation.operation) {
    True -> sb |> se.indent(1, "let _ = req")
    False -> sb
  }
  sb
  |> se.indent(
    1,
    "panic as \"unimplemented: "
      <> naming.operation_to_function_name(operation.operation_id)
      <> "\"",
  )
  |> se.line("}")
  |> se.blank_line()
}

/// Generate a router module that dispatches requests.
fn generate_router(
  ctx: Context,
  operations: List(context.AnalyzedOperation),
) -> String {
  let requirements = router_ir.analyze(ctx)
  let raw_when = fn(sb, condition, snippet) {
    case condition {
      True -> se.raw(sb, snippet)
      False -> sb
    }
  }
  // When any operation declares `application/octet-stream` on its request
  // body, the router signature takes raw bytes instead of String so
  // arbitrary binary payloads round-trip without going through
  // `bit_array.to_string`.
  let body_type = case requirements.has_binary_request_body {
    True -> "BitArray"
    False -> "String"
  }

  let sb =
    se.file_header(context.version)
    |> se.imports(router_ir.imports(requirements, ctx))
    |> response_types()
    // deep_object_present: only when optional deep object params without
    // untyped additional_properties exist
    |> raw_when(
      requirements.needs_deep_object_present,
      runtime_snippets.deep_object_present,
    )
    // deep_object_present_any and deep_object_additional_properties:
    // only when deep object params with additional_properties exist
    |> raw_when(
      requirements.has_deep_object_with_ap,
      runtime_snippets.deep_object_present_any,
    )
    // coerce_dict: type-safe identity for converting Dict value types at
    // compile time. Only needed when deepObject params with Untyped
    // additional_properties exist
    |> raw_when(
      requirements.has_deep_object_untyped_ap,
      runtime_snippets.coerce_dict,
    )
    |> raw_when(
      requirements.has_form_urlencoded_body,
      runtime_snippets.form_url_decode_and_parse_form_body,
    )
    |> raw_when(
      requirements.has_multipart_body,
      runtime_snippets.multipart_helpers,
    )
    |> raw_when(
      requirements.has_nested_form_urlencoded_body,
      runtime_snippets.form_object_present,
    )
    // The route function threads `app_state: handlers.State`
    // through to handler delegators. The argument is named `app_state` (not
    // `state`) because OpenAPI specs occasionally have a parameter named
    // `state` (e.g. OAuth2 flows), which would otherwise shadow the route
    // argument inside the case body.
    |> se.doc_comment("Route an incoming request to the appropriate handler.")
    |> se.line(
      "pub fn route(app_state: handlers.State, method: String, path: List(String), "
      <> route_arg_name("query", requirements.uses_query)
      <> ": Dict(String, List(String)), "
      <> route_arg_name("headers", requirements.uses_headers)
      <> ": Dict(String, String), "
      <> route_arg_name("body", requirements.uses_body)
      <> ": "
      <> body_type
      <> ") -> ServerResponse {",
    )
    |> se.indent(1, "case method, path {")

  let sb =
    list.fold(operations, sb, fn(sb, operation) {
      generate_route(sb, operation, requirements.has_binary_request_body, ctx)
    })
    |> se.indent(2, "_, _ -> " <> problem_response_expr(404, "not found"))
    |> se.indent(1, "}")
    |> se.line("}")
    |> se.blank_line()

  case requirements.needs_cookie_lookup {
    True ->
      sb
      |> se.doc_comment("Extract a cookie value from the Cookie header.")
      |> se.raw(runtime_snippets.cookie_lookup)
    False -> sb
  }
  |> se.to_string
}

/// Generate the ResponseBody and ServerResponse types.
///
/// `ResponseBody` keeps text and binary payloads distinct end-to-end so a
/// spec that declares `application/octet-stream` or `image/*` responses
/// round-trips real bytes instead of being smuggled through `String`.
/// Framework adapters pattern-match on the variant to call
/// their text- or bytes-shaped response constructor.
fn response_types(sb: se.StringBuilder) -> se.StringBuilder {
  sb
  |> se.doc_comment(
    "Response body payload — text, raw bytes, or no body. The router
emits `BytesBody` for `application/octet-stream` (and other binary
content types) so adapters never have to round-trip bytes through a
String.",
  )
  |> se.line("pub type ResponseBody {")
  |> se.indent(1, "TextBody(String)")
  |> se.indent(1, "BytesBody(BitArray)")
  |> se.indent(1, "EmptyBody")
  |> se.line("}")
  |> se.blank_line()
  |> se.doc_comment("A server response with status code, body, and headers.")
  |> se.line("pub type ServerResponse {")
  |> se.indent(
    1,
    "ServerResponse(status: Int, body: ResponseBody, headers: List(#(String, String)))",
  )
  |> se.line("}")
  |> se.blank_line()
}

/// Generate one arm of the route function.
fn generate_route(
  sb: se.StringBuilder,
  operation: context.AnalyzedOperation,
  body_is_bytes: Bool,
  ctx: Context,
) -> se.StringBuilder {
  let context.AnalyzedOperation(op_id, operation, path, method) = operation
  let sb =
    se.indent(
      sb,
      2,
      "\""
        <> spec.method_to_string(method)
        <> "\", "
        <> path_to_pattern(path)
        <> " -> {",
    )
  // When the route signature is `body: BitArray`, every non-binary arm
  // shadows `body` with the String conversion, so the per-content-type
  // decoding code can keep treating `body` as a String. Binary arms use
  // `body` directly.
  let converts_body =
    body_is_bytes
    && option.is_some(operation.request_body)
    && !decode_helpers.operation_uses_octet_stream_body(operation)
  let sb = case converts_body {
    True ->
      se.indent(
        sb,
        3,
        "let body = bit_array.to_string(body) |> result.unwrap(\"\")",
      )
    False -> sb
  }
  case has_handler_params(operation) {
    True -> generate_safe_request_and_dispatch(sb, op_id, operation, ctx)
    False -> call_handler(sb, op_id, operation, "(app_state)")
  }
  |> se.indent(2, "}")
}

/// Call the handler and convert its response.
fn call_handler(
  sb: se.StringBuilder,
  op_id: String,
  operation: openapi.Operation(Resolved),
  arguments: String,
) -> se.StringBuilder {
  sb
  |> se.indent(
    3,
    "let response = handlers_generated."
      <> naming.operation_to_function_name(op_id)
      <> arguments,
  )
  |> generate_response_conversion(
    naming.schema_to_type_name(op_id) <> "Response",
    operation,
  )
}

fn route_arg_name(name: String, used: Bool) -> String {
  use <- bool.guard(used, name)
  "_" <> name
}

/// A case expression the request is built inside: the lines before it, the
/// expression, the pattern of the arm that goes on, and the arm that
/// answers with an error. An empty `subject` leaves out the opening lines
/// (see `json_body_guards`).
type Guard {
  Guard(
    prelude: List(String),
    subject: String,
    success: String,
    failure: String,
    response: String,
  )
}

/// A guard whose failure answers 400 with `detail`.
fn bad_request_guard(
  subject: String,
  success: String,
  detail: String,
) -> Guard {
  Guard(
    prelude: [],
    subject:,
    success:,
    failure: "_",
    response: problem_response_expr(400, detail),
  )
}

/// Wrap what `body` emits in the guards, the first one outermost.
fn within_guards(
  sb: se.StringBuilder,
  guards: List(Guard),
  body: fn(se.StringBuilder) -> se.StringBuilder,
) -> se.StringBuilder {
  let sb =
    list.fold(guards, sb, fn(sb, guard) {
      use <- bool.guard(guard.subject == "", sb)
      list.fold(guard.prelude, sb, fn(sb, line) { se.indent(sb, 3, line) })
      |> se.indent(3, "case " <> guard.subject <> " {")
      |> se.indent(4, guard.success <> " -> {")
    })
  list.reverse(guards)
  |> list.fold(body(sb), fn(sb, guard) {
    sb
    |> se.indent(4, "}")
    |> se.indent(4, guard.failure <> " -> " <> guard.response)
    |> se.indent(3, "}")
  })
}

/// Generate safe request construction wrapped in error handling.
/// Path parameter parsing, required query/header/cookie params, and body
/// decoding are all validated before calling the handler. Parse failures
/// return ServerResponse(status: 400) instead of crashing.
fn generate_safe_request_and_dispatch(
  sb: se.StringBuilder,
  op_id: String,
  operation: openapi.Operation(Resolved),
  ctx: Context,
) -> se.StringBuilder {
  let params =
    list.filter_map(operation.parameters, fn(ref_or) {
      case ref_or {
        Value(param) -> Ok(param)
        openapi.Ref(_) -> Error(Nil)
      }
    })
  let body = case operation.request_body {
    Some(Value(body)) -> Some(body)
    Some(openapi.Ref(_)) | None -> None
  }
  let param_values = list.map(params, read_param(_, op_id, ctx))
  let guards_of = fn(location) {
    list.zip(params, param_values)
    |> list.filter_map(fn(entry: #(openapi.Parameter(Resolved), ParamValue)) {
      case { entry.0 }.in_ == location {
        True -> Ok({ entry.1 }.guards)
        False -> Error(Nil)
      }
    })
    |> in_stages
  }
  let body_value = option.map(body, read_body(_, op_id, ctx))
  let guards =
    list.flatten([
      guards_of(openapi.InPath),
      guards_of(openapi.InQuery),
      guards_of(openapi.InHeader),
      guards_of(openapi.InCookie),
      // Optional params are checked after every required one.
      list.filter_map(param_values, fn(value) {
        option.to_result(value.optional_guard, Nil)
      }),
      option.map(body_value, fn(value) { value.guards }) |> option.unwrap([]),
    ])

  let fields =
    list.map2(
      dedup.dedup_param_field_names(params),
      param_values,
      fn(field_name, value) { field_name <> ": " <> value.expr <> "," },
    )
  let #(setup, body_field) = case body_value {
    Some(value) -> #(value.setup, ["body: " <> value.expr <> ","])
    None -> #([], [])
  }
  use sb <- within_guards(sb, guards)
  let sb =
    list.fold(setup, sb, fn(sb, line) { se.indent(sb, 3, line) })
    |> se.indent(
      3,
      "let request = request_types."
        <> naming.schema_to_type_name(op_id)
        <> "Request(",
    )
  list.fold(list.append(fields, body_field), sb, fn(sb, field) {
    se.indent(sb, 4, field)
  })
  |> se.indent(3, ")")
  |> call_handler(op_id, operation, "(app_state, request)")
}

/// How the router reads one parameter: the guards that bind it, by stage,
/// and the expression for its field of the request record.
type ParamValue {
  ParamValue(
    guards: List(#(GuardStage, Guard)),
    optional_guard: option.Option(Guard),
    expr: String,
  )
}

/// Within one parameter location every lookup comes first, then the parse
/// of every looked-up value, then the deep objects.
type GuardStage {
  Lookup
  Parse
  DeepObject
}

fn in_stages(guards: List(List(#(GuardStage, Guard)))) -> List(Guard) {
  let guards = list.flatten(guards)
  use stage <- list.flat_map([Lookup, Parse, DeepObject])
  list.filter_map(guards, fn(guard) {
    case guard.0 == stage {
      True -> Ok(guard.1)
      False -> Error(Nil)
    }
  })
}

fn read_param(
  param: openapi.Parameter(Resolved),
  op_id: String,
  ctx: Context,
) -> ParamValue {
  let name = naming.to_snake_case(param.name)
  let is_deep_object = operation_ir.is_deep_object_param(param, ctx)
  case param.in_ {
    openapi.InPath -> {
      let parse_expr = decode_helpers.param_parse_expr(name, param, ctx)
      case decode_helpers.param_needs_result_unwrap(param, ctx) {
        True -> {
          let guard =
            Guard(
              ..bad_request_guard(
                parse_expr,
                "Ok(" <> name <> "_parsed)",
                "invalid path parameter",
              ),
              failure: "Error(_)",
            )
          ParamValue([#(Parse, guard)], None, name <> "_parsed")
        }
        False -> ParamValue([], None, parse_expr)
      }
    }
    openapi.InQuery if is_deep_object -> read_deep_object(param, op_id, ctx)
    openapi.InQuery -> {
      let pattern = case decode_helpers.reads_all_occurrences(param) {
        True -> "Ok([_, ..] as " <> name <> "_raw)"
        False -> "Ok([" <> name <> "_raw, ..])"
      }
      read_value(
        param,
        "dict.get(query, \"" <> param.name <> "\")",
        pattern,
        "invalid query parameter",
        ctx,
      )
    }
    openapi.InHeader ->
      read_value(
        param,
        "dict.get(headers, \"" <> string.lowercase(param.name) <> "\")",
        "Ok(" <> name <> "_raw)",
        "invalid header or cookie",
        ctx,
      )
    openapi.InCookie ->
      read_value(
        param,
        "cookie_lookup(headers, \"" <> param.name <> "\")",
        "Ok(" <> name <> "_raw)",
        "invalid header or cookie",
        ctx,
      )
  }
}

/// Read a query, header or cookie parameter that is not a deep object. The
/// lookup of a required one is its own case, whose `_` arm covers both
/// `Error(_)` and an empty query list, so a missing value answers 400; a
/// value that has to parse gets a second case.
fn read_value(
  param: openapi.Parameter(Resolved),
  lookup: String,
  pattern: String,
  invalid: String,
  ctx: Context,
) -> ParamValue {
  let raw = naming.to_snake_case(param.name) <> "_raw"
  case
    param.required,
    decode_helpers.optional_checked_param_result_expr(param, ctx)
  {
    True, _ -> {
      let lookup_guard =
        bad_request_guard(lookup, pattern, "missing or invalid parameter")
      case decode_helpers.required_param(raw, param, ctx) {
        decode_helpers.Checked(expr:, binding:) ->
          ParamValue(
            [
              #(Lookup, lookup_guard),
              #(
                Parse,
                bad_request_guard(expr, "Ok(" <> binding <> ")", invalid),
              ),
            ],
            None,
            binding,
          )
        decode_helpers.Plain(expr:) ->
          ParamValue([#(Lookup, lookup_guard)], None, expr)
      }
    }
    // A present item that does not parse answers 400, so the value is read
    // into a Result first.
    False, Some(result_expr) -> {
      let binding = optional_checked_var(param)
      ParamValue(
        [],
        Some(bad_request_guard(result_expr, "Ok(" <> binding <> ")", invalid)),
        binding,
      )
    }
    False, None ->
      ParamValue([], None, decode_helpers.optional_param_expr(param, ctx))
  }
}

/// Read a deep-object query parameter. One with a required property is
/// built into a Result first. `<param>__deep` cannot collide with a
/// parameter variable (see `optional_checked_var`).
fn read_deep_object(
  param: openapi.Parameter(Resolved),
  op_id: String,
  ctx: Context,
) -> ParamValue {
  let has_required =
    decode_helpers.deep_object_has_required_properties(param, ctx)
  case has_required, param.required {
    True, _ -> {
      let binding = naming.to_snake_case(param.name) <> "__deep"
      let result = binding <> "_result"
      let guard =
        Guard(
          ..bad_request_guard(
            result,
            "Ok(" <> binding <> ")",
            "missing or invalid parameter",
          ),
          prelude: [
            "let "
            <> result
            <> " = "
            <> decode_helpers.deep_object_result_expr(param, op_id, ctx),
          ],
        )
      ParamValue([#(DeepObject, guard)], None, binding)
    }
    False, True ->
      ParamValue([], None, decode_helpers.deep_object_expr(param, op_id, ctx))
    False, False ->
      ParamValue(
        [],
        None,
        decode_helpers.deep_object_optional_expr(param, op_id, ctx),
      )
  }
}

/// How the router reads the request body: the guards around it, the
/// statements before the request is built, and the expression for its
/// `body` field.
type BodyValue {
  BodyValue(guards: List(Guard), setup: List(String), expr: String)
}

fn read_body(
  body: openapi.RequestBody(Resolved),
  op_id: String,
  ctx: Context,
) -> BodyValue {
  let is_required_json =
    body.required
    && list.any(dict.keys(body.content), content_type.is_json_compatible)
  use <- bool.lazy_guard(is_required_json, fn() {
    BodyValue(json_body_guards(body, op_id, ctx), [], "decoded_body")
  })
  let setup = case
    decode_helpers.request_body_uses_form_urlencoded(body),
    decode_helpers.request_body_uses_multipart(body)
  {
    True, _ -> ["let form_body = parse_form_body(body)"]
    False, True -> ["let multipart_body = parse_multipart_body(body, headers)"]
    False, False -> []
  }
  // A form or multipart body with a required field is built into a Result
  // first, so a missing or invalid field answers 400. The router's own
  // variables contain `__`, which `naming.to_snake_case` never produces, so
  // they cannot collide with a parameter variable.
  case decode_helpers.checked_body_result_expr(body, op_id, ctx) {
    Some(result_expr) -> {
      let guard =
        Guard(
          ..bad_request_guard(
            "body__result",
            "Ok(checked__body)",
            "invalid request body",
          ),
          prelude: list.append(setup, ["let body__result = " <> result_expr]),
        )
      BodyValue([guard], [], "checked__body")
    }
    None ->
      BodyValue(
        [],
        setup,
        decode_helpers.generate_body_decode_expr(body, op_id, ctx),
      )
  }
}

/// The guards that decode a required JSON body into `decoded_body` and,
/// with `validate` on, run its schema's validator.
///
/// Guard validation only fires for `$ref` schemas because guards.gleam
/// generates validators keyed by component name. Inline request body
/// schemas with constraints are decoded but NOT guard-validated.
fn json_body_guards(
  body: openapi.RequestBody(Resolved),
  op_id: String,
  ctx: Context,
) -> List(Guard) {
  // FIXME: a required body that offers JSON next to other content types is
  // not decoded, so its route arm is closed without having been opened and
  // the generated router does not compile.
  let #(schema_ref, subject) = case dict.values(body.content) {
    [media_type] -> #(
      media_type.schema,
      decode_helpers.json_body_decode_expr(media_type.schema, op_id),
    )
    _ -> #(None, "")
  }
  let decode_guard =
    Guard(
      ..bad_request_guard(subject, "Ok(decoded_body)", "invalid request body"),
      failure: "Error(_)",
    )
  let validator = case schema_ref {
    Some(Reference(name:, ..)) ->
      case
        context.config(ctx).validate && guards.schema_has_validator(name, ctx)
      {
        True -> [
          Guard(
            prelude: [],
            subject: "guards.validate_"
              <> naming.to_snake_case(name)
              <> "(decoded_body)",
            success: "Ok(decoded_body)",
            failure: "Error(errors)",
            response: "ServerResponse(status: 422, body: TextBody(json.to_string(json.array(errors, guards.validation_failure_to_json))), headers: [#(\"content-type\", \"application/json\")])",
          ),
        ]
        False -> []
      }
    Some(Inline(_)) | None -> []
  }
  [decode_guard, ..validator]
}

/// The variable a checked optional param is bound to once it parsed,
/// such as `colors__query_checked`. The router's own variables contain
/// `__`, which `naming.to_snake_case` never produces, so it cannot collide
/// with a parameter variable, and the location keeps a query and a cookie
/// parameter of the same name apart.
fn optional_checked_var(param: openapi.Parameter(Resolved)) -> String {
  let location = case param.in_ {
    openapi.InQuery -> "query"
    openapi.InHeader -> "header"
    openapi.InCookie -> "cookie"
    openapi.InPath -> "path"
  }
  naming.to_snake_case(param.name) <> "__" <> location <> "_checked"
}

/// Build the Gleam source expression for a `ServerResponse` carrying an
/// RFC 7807-shaped `application/problem+json` body. Used by every
/// router-side error-emit site so clients receive a structured JSON
/// response instead of plain `Bad Request` / `Not Found` text — a
/// schema-conformant default for specs that declare 4xx responses with
/// `application/problem+json` content.
///
/// The body is emitted as a literal JSON string at codegen time —
/// stable, allocation-free, and safe to embed because `detail` is a
/// short codegen-controlled phrase (no user input is interpolated).
/// Specs that need a different Problem encoding can still override at
/// the framework adapter layer.
fn problem_response_expr(status: Int, detail: String) -> String {
  let body =
    "\"{\\\"type\\\":\\\"about:blank\\\",\\\"title\\\":\\\""
    <> detail
    <> "\\\"}\""
  "ServerResponse(status: "
  <> int.to_string(status)
  <> ", body: TextBody("
  <> body
  <> "), headers: [#(\"content-type\", \"application/problem+json\")])"
}

/// Generate code to convert a handler response to ServerResponse.
fn generate_response_conversion(
  sb: se.StringBuilder,
  response_type_name: String,
  operation: openapi.Operation(Resolved),
) -> se.StringBuilder {
  case http.sort_response_entries(dict.to_list(operation.responses)) {
    [] ->
      sb
      |> se.indent(
        3,
        "ServerResponse(status: 200, body: EmptyBody, headers: [])",
      )
    responses ->
      list.fold(responses, se.indent(sb, 3, "case response {"), fn(sb, entry) {
        case entry.1 {
          Value(response) ->
            emit_response_arm(sb, response_type_name, entry.0, response)
          openapi.Ref(_) -> sb
        }
      })
      |> se.indent(3, "}")
  }
}

/// Emit one arm of the response dispatch `case` block.
///
/// The variant binds `status` for the OpenAPI `default` response (the only
/// one whose variant carries a runtime status code, see `VariantDefault` in
/// the IR), `data` when it has a body, and `hdrs` when it declares headers.
fn emit_response_arm(
  sb: se.StringBuilder,
  response_type_name: String,
  status_code: openapi.HttpStatusCode,
  response: openapi.Response(Resolved),
) -> se.StringBuilder {
  let header_specs = router_ir.sorted_header_specs(response.headers)
  let is_default = status_code == openapi.DefaultStatus
  let #(body_expr, content_type) = response_body(response.content)
  let bindings =
    import_analysis.needed_modules([
      #(is_default, "status"),
      #(option.is_some(content_type), "data"),
      #(header_specs != [], "hdrs"),
    ])
  let pattern_args = case bindings {
    [] -> ""
    [_, ..] -> "(" <> string.join(bindings, ", ") <> ")"
  }
  let status_expr = case is_default {
    True -> "status"
    False -> http.status_code_to_int_literal(status_code)
  }
  sb
  |> se.indent(
    4,
    "response_types."
      <> response_type_name
      <> http.status_code_suffix(status_code)
      <> pattern_args
      <> " -> ServerResponse(status: "
      <> status_expr
      <> ", body: "
      <> body_expr
      <> ", headers: "
      <> headers_slot_expr(content_type, header_specs)
      <> ")",
  )
}

/// The `ResponseBody` expression of a response and its content type.
fn response_body(
  content: dict.Dict(String, openapi.MediaType),
) -> #(String, option.Option(String)) {
  case dict.to_list(content) {
    [] | [#(_, openapi.MediaType(schema: None, ..))] -> #("EmptyBody", None)
    [#(name, openapi.MediaType(schema: Some(schema_ref), ..))] -> {
      let body_expr = case content_type.from_string(name) {
        content_type.TextPlain
        | content_type.ApplicationXml
        | content_type.TextXml -> "TextBody(data)"
        // Binary responses thread bytes end-to-end via
        // `BytesBody(BitArray)`; `*/*` responses are handed
        // to the user as raw BitArray too. The matching
        // response_types variant carries `BitArray`.
        content_type.ApplicationOctetStream | content_type.Wildcard ->
          "BytesBody(data)"
        content_type.ApplicationJson
        | content_type.MultipartFormData
        | content_type.FormUrlEncoded
        | content_type.UnsupportedContentType(_) ->
          "TextBody(json.to_string("
          <> get_encode_function(schema_ref)
          <> "(data)))"
      }
      #(body_expr, Some(name))
    }
    // Multiple content types: variant wraps String.
    // Use the first content type as default content-type header.
    [#(name, _), _, ..] -> #("TextBody(data)", Some(name))
  }
}

/// Build the `headers:` argument for a `ServerResponse(...)` call.
///
/// - No content-type, no declared headers → `[]`
/// - Content-type only → `[#("content-type", "<type>")]`
/// - Declared headers (with or without content-type) → `list.flatten([...])`
///   so optional headers can contribute `[]` and required ones a
///   one-tuple list without repeated allocation. The fold keeps the
///   spec-declared order (alphabetised by `sorted_header_specs`) so
///   regenerated routers stay deterministic.
fn headers_slot_expr(
  content_type: option.Option(String),
  header_specs: List(router_ir.HeaderSpec),
) -> String {
  let content_type_chunk = case content_type {
    Some(name) -> ["[#(\"content-type\", \"" <> name <> "\")]"]
    None -> []
  }
  case content_type_chunk, header_specs {
    [], [] -> "[]"
    [chunk, ..], [] -> chunk
    _, [_, ..] -> {
      let chunks =
        list.append(
          content_type_chunk,
          list.map(header_specs, header_chunk_expr),
        )
      "list.flatten([" <> string.join(chunks, ", ") <> "])"
    }
  }
}

/// Render one declared response header into a chunk that contributes
/// to the `headers:` `list.flatten` call.
///
/// Required: `[#("Pagination-Cursor", hdrs.pagination_cursor)]`
/// Optional: `case hdrs.pagination_cursor { Some(v) -> [#(...)] None -> [] }`
/// Int and Float values are stringified via `int.to_string` /
/// `float.to_string` (the necessary imports are added by the
/// import-analysis pass), and a Bool as `true` or `false`.
fn header_chunk_expr(spec: router_ir.HeaderSpec) -> String {
  let render_value = fn(value_expr: String) -> String {
    "[#(\""
    <> spec.header_name
    <> "\", "
    <> stringify_header_value(spec.field_type, value_expr)
    <> ")]"
  }
  case spec.required {
    True -> render_value("hdrs." <> spec.field_name)
    False ->
      "case hdrs."
      <> spec.field_name
      <> " { Some(v) -> "
      <> render_value("v")
      <> " None -> [] }"
  }
}

/// Convert a typed header value into a `String` for the wire. Header
/// fields are limited to primitives (Int / Float / Bool / String) and
/// `types.<X>` aliases (which the codegen treats as String-compatible
/// — non-string aliases would fail to compile and signal the user
/// that header value coercion is unsupported for that schema).
fn stringify_header_value(field_type: String, value_expr: String) -> String {
  case field_type {
    "Int" -> "int.to_string(" <> value_expr <> ")"
    "Float" -> "float.to_string(" <> value_expr <> ")"
    "Bool" -> schema_dispatch.bool_to_wire(value_expr)
    _ -> value_expr
  }
}

/// The function that encodes a response body of the given schema.
///
/// Inline non-primitive schemas (and items) have no reusable encoder; a
/// String encoder keeps the call well-formed.
fn get_encode_function(schema_ref: openapi.SchemaRef) -> String {
  case schema_ref {
    Inline(openapi.ArraySchema(items: Inline(openapi.ArraySchema(..)), ..)) ->
      "fn(items) { json.array(items, json.string) }"
    Inline(openapi.ArraySchema(items:, ..)) ->
      "fn(items) { json.array(items, " <> get_encode_function(items) <> ") }"
    Reference(name:, ..) ->
      "encode.encode_" <> naming.to_snake_case(name) <> "_json"
    Inline(openapi.IntegerSchema(..)) -> "json.int"
    Inline(openapi.NumberSchema(..)) -> "json.float"
    Inline(openapi.BooleanSchema(..)) -> "json.bool"
    Inline(openapi.StringSchema(..))
    | Inline(openapi.ObjectSchema(..))
    | Inline(openapi.AllOfSchema(..))
    | Inline(openapi.OneOfSchema(..))
    | Inline(openapi.AnyOfSchema(..)) -> "json.string"
  }
}

/// Convert an OpenAPI path to a Gleam pattern match expression.
fn path_to_pattern(path: String) -> String {
  let patterns =
    string.split(path, "/")
    |> list.filter(fn(segment) { segment != "" })
    |> list.map(fn(segment) {
      case segment {
        "{" <> _ -> naming.to_snake_case(extract_param_name(segment))
        _ -> "\"" <> segment <> "\""
      }
    })
  "[" <> string.join(patterns, ", ") <> "]"
}

/// Extract parameter name from {name}.
fn extract_param_name(segment: String) -> String {
  segment
  |> string.replace("{", "")
  |> string.replace("}", "")
}
