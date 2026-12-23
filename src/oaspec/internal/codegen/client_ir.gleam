import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import oaspec/internal/codegen/context.{type Context}
import oaspec/internal/codegen/guards
import oaspec/internal/codegen/import_analysis
import oaspec/internal/codegen/operation_ir
import oaspec/internal/codegen/schema_utils
import oaspec/internal/openapi/spec
import oaspec/internal/util/content_type
import oaspec/openapi.{type Resolved, Inline, Value}

/// Structured import / helper requirements for client generation.
pub type ClientRequirements {
  ClientRequirements(
    needs_float: Bool,
    has_multi_content_response: Bool,
    needs_list: Bool,
    needs_dyn_decode: Bool,
    needs_json: Bool,
    needs_string: Bool,
    needs_typed_schemas: Bool,
    needs_option_type: Bool,
    needs_some_ctor: Bool,
    needs_none_ctor: Bool,
    needs_int: Bool,
    needs_bytes_helper: Bool,
    needs_text_helper: Bool,
    needs_uri: Bool,
    needs_guards: Bool,
  )
}

/// Compute semantic requirements for the generated client module.
pub fn analyze(ctx: Context) -> ClientRequirements {
  let analyzed = context.operations(ctx)
  let operations = list.map(analyzed, fn(entry) { entry.operation })
  let params =
    list.flat_map(operations, fn(operation) {
      list.filter_map(operation.parameters, resolved_value)
    })
  let has_param_in = fn(location) {
    list.any(params, fn(param) { param.in_ == location })
  }
  let bodies =
    list.filter_map(operations, fn(operation) {
      option.to_result(operation.request_body, Nil)
      |> result.try(resolved_value)
    })
  let bodies_of = fn(name) {
    list.filter_map(bodies, fn(body) { dict.get(body.content, name) })
  }
  let forms = bodies_of("application/x-www-form-urlencoded")
  let multiparts = bodies_of("multipart/form-data")
  let responses =
    list.flat_map(operations, fn(operation) {
      dict.values(operation.responses) |> list.filter_map(resolved_value)
    })
  let headers =
    list.flat_map(responses, fn(response) { dict.values(response.headers) })
  // A response with several media types is decoded as raw text whatever the
  // media types are, so it never calls `bytes_body` or `dyn_decode`.
  let single_contents =
    list.filter_map(responses, fn(response) {
      case dict.to_list(response.content) {
        [#(name, openapi.MediaType(schema: Some(schema_ref), ..))] ->
          Ok(#(content_type.from_string(name), schema_ref))
        _ -> Error(Nil)
      }
    })

  // The fields of multipart bodies that are not sent as a single string: an
  // array is folded into per-element parts, and an object becomes a
  // JSON-bodied part.
  let complex_multipart_fields =
    list.flat_map(multiparts, fn(media_type) {
      let #(properties, required) =
        schema_utils.resolved_object_properties(media_type.schema, ctx)
      list.filter_map(properties, fn(property) {
        case context.resolve_schema_ref(property.1, ctx) {
          Ok(openapi.ArraySchema(..) as field)
          | Ok(openapi.ObjectSchema(..) as field) ->
            Ok(#(field, list.contains(required, property.0)))
          _ -> Error(Nil)
        }
      })
    })
  let deep_object_params =
    list.filter(params, operation_ir.is_deep_object_param(_, ctx))
  let has_multi_content_response =
    list.any(responses, fn(response) { dict.size(response.content) > 1 })

  // Values stringified with `int.to_string` / `float.to_string`, and response
  // headers extracted with `int.parse` / `float.parse`.
  let needs_number = fn(is_number: fn(openapi.SchemaObject) -> Bool) {
    list.any(params, param_value_schema_is(_, ctx, is_number))
    || list.any(deep_object_params, fn(param) {
      case spec.parameter_schema(param) {
        Some(schema_ref) -> object_properties_match(schema_ref, ctx, is_number)
        None -> False
      }
    })
    || list.any(headers, fn(header) {
      case header.schema {
        Some(Inline(schema_obj)) -> is_number(schema_obj)
        Some(openapi.Reference(..)) | None -> False
      }
    })
    // The form-body emitter walks objects and arrays recursively.
    || list.any(forms, fn(media_type) {
      case media_type.schema {
        Some(schema_ref) -> schema_utils.contains(schema_ref, ctx, is_number)
        None -> False
      }
    })
  }

  let needs_dyn_decode =
    list.any(single_contents, fn(entry) {
      case entry.0 {
        // These are read with `text_body` or `bytes_body`, so they must not
        // pull the dynamic-decode import in even when their inline schema is
        // a primitive.
        content_type.TextPlain
        | content_type.ApplicationOctetStream
        | content_type.Wildcard -> False
        content_type.ApplicationJson
        | content_type.MultipartFormData
        | content_type.FormUrlEncoded
        | content_type.ApplicationXml
        | content_type.TextXml
        | content_type.UnsupportedContentType(_) ->
          case entry.1 {
            // Array responses keyed by `$ref` items also go
            // through `dyn_decode.list(...)`.
            Inline(openapi.ArraySchema(..)) -> True
            schema_ref -> is_inline_primitive(schema_ref)
          }
      }
    })

  // `needs_option_type` represents the bare `Option(...)` type
  // appearing in client function SIGNATURES. Optional response
  // headers do not surface in signatures (only as `Some`/`None`
  // constructors inside function bodies), so they are not added
  // here.
  let needs_option_type =
    list.any(params, fn(param) { !param.required })
    || list.any(bodies, fn(body) { !body.required })
  // Optional values are read in a `Some(v) -> ... None -> ...` arm.
  let unwraps_options =
    needs_option_type
    || list.any(headers, fn(header) { !header.required })
    || list.any(complex_multipart_fields, fn(field) { !field.1 })
    || deep_object_params != []
  // `base_url` is `Some` when the operation or the document declares a
  // server.
  let has_server = fn(operation: openapi.Operation(Resolved)) {
    operation.servers != [] || context.spec(ctx).servers != []
  }

  ClientRequirements(
    needs_float: needs_number(fn(schema_obj) {
      case schema_obj {
        openapi.NumberSchema(..) -> True
        _ -> False
      }
    }),
    has_multi_content_response:,
    needs_list: forms != []
      || multiparts != []
      || has_multi_content_response
      || headers != []
      || has_param_in(openapi.InQuery)
      || has_param_in(openapi.InCookie)
      || has_param_in(openapi.InHeader)
      || list.any(params, fn(param) {
      option.is_some(array_param_items(param, ctx))
    }),
    needs_dyn_decode:,
    needs_json: needs_dyn_decode
      || list.any(complex_multipart_fields, fn(field) {
      case field.0 {
        openapi.ObjectSchema(..) -> True
        _ -> False
      }
    })
      || list.any(params, param_uses_json_escape(_, ctx))
      || list.any(bodies, body_uses_json(_, ctx)),
    needs_string: has_multi_content_response
      || forms != []
      || multiparts != []
      || has_param_in(openapi.InPath)
      || has_param_in(openapi.InCookie),
    needs_typed_schemas: import_analysis.operations_need_typed_schemas(analyzed),
    needs_option_type:,
    needs_some_ctor: unwraps_options || list.any(operations, has_server),
    needs_none_ctor: unwraps_options
      || list.any(operations, fn(operation) { !has_server(operation) }),
    needs_int: needs_number(fn(schema_obj) {
      case schema_obj {
        openapi.IntegerSchema(..) -> True
        _ -> False
      }
    }),
    // Same conditions as in `client_response.gleam`: a schema-less binary
    // response has no body to read, so emitting the helper for it would leave
    // it defined but unreferenced.
    needs_bytes_helper: list.any(single_contents, fn(entry) {
      entry.0 == content_type.ApplicationOctetStream
      || entry.0 == content_type.Wildcard
    }),
    needs_text_helper: list.any(responses, fn(response) {
      list.any(dict.values(response.content), fn(media_type) {
        option.is_some(media_type.schema)
      })
    }),
    needs_uri: forms != []
      || has_param_in(openapi.InPath)
      || has_param_in(openapi.InCookie),
    needs_guards: list.any(bodies, fn(body) {
      result.is_ok(body_validator(body, ctx))
    }),
  )
}

fn resolved_value(ref_or: openapi.RefOr(a)) -> Result(a, Nil) {
  case ref_or {
    Value(value) -> Ok(value)
    openapi.Ref(_) -> Error(Nil)
  }
}

/// The component schema whose validator the client runs on the body before
/// sending it, when `validate` is on and there is one.
pub fn body_validator(
  body: openapi.RequestBody(Resolved),
  ctx: Context,
) -> Result(String, Nil) {
  case context.config(ctx).validate, dict.values(body.content) {
    True, [openapi.MediaType(schema: Some(openapi.Reference(name:, ..)), ..)] ->
      case guards.schema_has_validator(name, ctx) {
        True -> Ok(name)
        False -> Error(Nil)
      }
    _, _ -> Error(Nil)
  }
}

fn is_inline_primitive(schema_ref: openapi.SchemaRef) -> Bool {
  case schema_ref {
    Inline(openapi.StringSchema(..))
    | Inline(openapi.IntegerSchema(..))
    | Inline(openapi.NumberSchema(..))
    | Inline(openapi.BooleanSchema(..)) -> True
    _ -> False
  }
}

fn array_param_items(
  param: openapi.Parameter(Resolved),
  ctx: Context,
) -> Option(openapi.SchemaRef) {
  spec.parameter_schema(param)
  |> option.then(schema_utils.array_items(_, ctx))
}

/// Whether the client serialises the body, or a field of it, with
/// `json.to_string`. A component schema goes through its own encoder.
fn body_uses_json(body: openapi.RequestBody(Resolved), ctx: Context) -> Bool {
  use #(name, media_type) <- list.any(dict.to_list(body.content))
  let is_primitive =
    option.map(media_type.schema, is_inline_primitive)
    |> option.unwrap(False)
  case content_type.from_string(name) {
    // An `application/octet-stream` body is wrapped via
    // `transport.BytesBody`, so a `type: string, format: binary`
    // request body must not pull in `gleam/json`.
    content_type.ApplicationOctetStream | content_type.Wildcard -> False
    content_type.FormUrlEncoded ->
      is_primitive || form_body_uses_json_escape(media_type, ctx)
    content_type.ApplicationJson
    | content_type.TextPlain
    | content_type.MultipartFormData
    | content_type.ApplicationXml
    | content_type.TextXml
    | content_type.UnsupportedContentType(_) -> is_primitive
  }
}

/// Mirror of the client emitter's "JSON escape hatch fires" decision
/// for a `application/x-www-form-urlencoded` media type. Returns True
/// when at least one property either has an explicit
/// `encoding[<field>].contentType: application/json` annotation or
/// transitively contains a composite (`oneOf` / `anyOf` / `allOf`)
/// shape — both branches emit `json.to_string(...)` and so require
/// `gleam/json` in the client's import set.
fn form_body_uses_json_escape(
  media_type: openapi.MediaType,
  ctx: Context,
) -> Bool {
  let #(properties, _required) =
    schema_utils.resolved_object_properties(media_type.schema, ctx)
  list.any(dict.values(media_type.encoding), fn(encoding) {
    case encoding.content_type {
      Some(name) ->
        content_type.from_string(name) == content_type.ApplicationJson
      None -> False
    }
  })
  || list.any(properties, fn(property) {
    schema_utils.contains_composite(property.1, ctx)
  })
}

/// Mirror of the client emitter's "JSON escape hatch fires" decision
/// for a query / header / cookie / deepObject parameter. Returns True
/// when the emitter will produce `json.to_string(...)` and so requires
/// `gleam/json` in the import set.
fn param_uses_json_escape(
  param: openapi.Parameter(Resolved),
  ctx: Context,
) -> Bool {
  let has_complex_items = case param.in_, array_param_items(param, ctx) {
    openapi.InQuery, Some(items) ->
      !schema_utils.resolves_to_primitive(items, ctx)
    _, _ -> False
  }
  let #(properties, _required) =
    schema_utils.resolved_object_properties(spec.parameter_schema(param), ctx)
  has_complex_items
  || operation_ir.is_deep_object_param(param, ctx)
  && list.any(properties, fn(property) {
    schema_utils.contains_composite(property.1, ctx)
  })
}

/// Whether the parameter's value, or each item of an array parameter,
/// resolves through any `$ref` to a schema that matches `predicate`. The
/// client stringifies such values with `int.to_string` /
/// `float.to_string`.
fn param_value_schema_is(
  param: openapi.Parameter(Resolved),
  ctx: Context,
  predicate: fn(openapi.SchemaObject) -> Bool,
) -> Bool {
  let value_schema =
    array_param_items(param, ctx)
    |> option.or(spec.parameter_schema(param))
  case option.map(value_schema, context.resolve_schema_ref(_, ctx)) {
    Some(Ok(schema_obj)) -> predicate(schema_obj)
    _ -> False
  }
}

/// Whether a property of the object schema, or of an object nested in it,
/// matches `predicate`. Mirrors the walk of `emit_deep_object_property` in
/// `oaspec/internal/codegen/client.gleam`.
fn object_properties_match(
  schema_ref: openapi.SchemaRef,
  ctx: Context,
  predicate: fn(openapi.SchemaObject) -> Bool,
) -> Bool {
  let #(properties, _required) =
    schema_utils.resolved_object_properties(Some(schema_ref), ctx)
  list.any(properties, fn(property) {
    case context.resolve_schema_ref(property.1, ctx) {
      Ok(schema_obj) -> predicate(schema_obj)
      // nolint: thrown_away_error -- the resolver reports the ref error separately
      Error(_) -> False
    }
    || object_properties_match(property.1, ctx, predicate)
  })
}

/// The constructors and type the client imports from `gleam/option`.
fn option_import(requirements: ClientRequirements) -> String {
  let names =
    import_analysis.needed_modules([
      #(requirements.needs_option_type, "type Option"),
      #(requirements.needs_option_type || requirements.needs_none_ctor, "None"),
      #(requirements.needs_option_type || requirements.needs_some_ctor, "Some"),
    ])
  "gleam/option.{" <> string.join(names, ", ") <> "}"
}

/// Render the final import list from structured requirements.
pub fn imports(requirements: ClientRequirements, ctx: Context) -> List(String) {
  let package = context.config(ctx).package
  import_analysis.needed_modules([
    #(requirements.needs_guards, package <> "/guards"),
    #(requirements.needs_uri, "gleam/uri"),
    #(requirements.needs_list, "gleam/list"),
    #(requirements.needs_float, "gleam/float"),
    #(requirements.needs_json, "gleam/json"),
    #(requirements.needs_dyn_decode, "gleam/dynamic/decode as dyn_decode"),
    #(requirements.needs_string, "gleam/string"),
    #(True, package <> "/request_types"),
    #(requirements.needs_typed_schemas, package <> "/types"),
    #(requirements.needs_typed_schemas, package <> "/encode"),
    #(
      requirements.needs_option_type
        || requirements.needs_some_ctor
        || requirements.needs_none_ctor,
      option_import(requirements),
    ),
    #(requirements.needs_int, "gleam/int"),
    // Request literals name their method as `http.Get` etc., so gleam/http is
    // only imported when the client has an operation to build.
    #(context.operations(ctx) != [], "gleam/http"),
    #(True, "gleam/result"),
    #(True, "oaspec/transport"),
    #(True, package <> "/decode"),
    #(True, package <> "/response_types"),
  ])
}
