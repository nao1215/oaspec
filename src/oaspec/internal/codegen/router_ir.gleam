import gleam/dict
import gleam/list
import gleam/option.{Some}
import gleam/result
import oaspec/internal/codegen/context.{type Context}
import oaspec/internal/codegen/guards
import oaspec/internal/codegen/import_analysis
import oaspec/internal/codegen/ir_build
import oaspec/internal/codegen/operation_ir
import oaspec/internal/codegen/schema_utils
import oaspec/internal/codegen/server_request_decode as decode_helpers
import oaspec/internal/openapi/spec
import oaspec/internal/util/content_type
import oaspec/internal/util/naming
import oaspec/openapi.{type Resolved, Inline, Reference, Value}

/// Structured requirements for router generation.
pub type RouterRequirements {
  RouterRequirements(
    has_deep_object: Bool,
    has_deep_object_with_ap: Bool,
    needs_deep_object_present: Bool,
    has_deep_object_untyped_ap: Bool,
    has_form_urlencoded_body: Bool,
    has_multipart_body: Bool,
    has_binary_request_body: Bool,
    needs_bit_array_import: Bool,
    has_nested_form_urlencoded_body: Bool,
    needs_int: Bool,
    needs_float: Bool,
    needs_string: Bool,
    needs_cookie_lookup: Bool,
    needs_list_import: Bool,
    needs_option: Bool,
    needs_json: Bool,
    needs_decode: Bool,
    needs_encode: Bool,
    uses_query: Bool,
    uses_headers: Bool,
    uses_body: Bool,
    has_params_ops: Bool,
    has_enum_ref_params: Bool,
    needs_guards: Bool,
  )
}

/// Compute semantic requirements for the generated router module.
pub fn analyze(ctx: Context) -> RouterRequirements {
  let operations =
    list.map(context.operations(ctx), fn(entry) { entry.operation })
  let params =
    list.flat_map(operations, fn(operation) {
      list.filter_map(operation.parameters, resolved_value)
    })
  let any_param = fn(check) { list.any(params, check) }
  let has_param_in = fn(location) {
    list.any(params, fn(param) { param.in_ == location })
  }
  let bodies =
    list.filter_map(operations, fn(operation) {
      option.to_result(operation.request_body, Nil)
      |> result.try(resolved_value)
    })
  let responses =
    list.flat_map(operations, fn(operation) {
      dict.values(operation.responses) |> list.filter_map(resolved_value)
    })
  let header_specs =
    list.flat_map(responses, fn(response) {
      sorted_header_specs(response.headers)
    })

  let deep_objects =
    list.filter(params, operation_ir.is_deep_object_param(_, ctx))
  let deep_object_values =
    list.map(deep_objects, fn(param) {
      #(param, decode_helpers.deep_object_additional_properties(param, ctx))
    })
  let deep_object_fields =
    list.flat_map(params, decode_helpers.deep_object_param_fields(_, ctx))
  let form_fields =
    list.flat_map(bodies, decode_helpers.form_fields_with_nested(_, ctx))
  let multipart_fields =
    list.flat_map(bodies, decode_helpers.multipart_fields(_, ctx))

  let has_deep_object_with_ap =
    list.any(deep_object_values, fn(entry) {
      case entry.1 {
        openapi.Typed(_) | openapi.Untyped -> True
        openapi.Forbidden | openapi.Unspecified -> False
      }
    })
  let has_form_urlencoded_body =
    list.any(bodies, decode_helpers.request_body_uses_form_urlencoded)
  let has_multipart_body =
    list.any(bodies, decode_helpers.request_body_uses_multipart)
  // When any operation declares
  // `application/octet-stream` on its request body, the route
  // function takes `body: BitArray` instead of `body: String` so
  // arbitrary binary payloads round-trip without being forced
  // through `bit_array.to_string`. Specs without any binary
  // request body keep the `body: String` signature.
  let has_binary_request_body =
    list.any(operations, decode_helpers.operation_uses_octet_stream_body)
  let needs_cookie_lookup = has_param_in(openapi.InCookie)

  // `int.parse` / `float.parse` of a parameter or a body field, or the
  // `to_string` of a response header.
  let needs_number = fn(schema_needs_it, kind_needs_it, header_type) {
    let needs_parse = fn(schema_ref) {
      kind_needs_it(decode_helpers.schema_ref_body_field_kind(schema_ref, ctx))
    }
    any_param(fn(param) {
      let schema_ref = spec.parameter_schema(param)
      schema_needs_it(schema_ref, ctx)
      || param.in_ == openapi.InPath
      && needs_parse(schema_ref)
    })
    || list.any(deep_object_fields, fn(field) {
      schema_needs_it(Some(field.schema_ref), ctx)
    })
    || list.any(list.append(form_fields, multipart_fields), fn(field) {
      needs_parse(Some(field.schema_ref))
    })
    || list.any(header_specs, fn(header) { header.field_type == header_type })
  }
  let field_needs_string = fn(field: decode_helpers.ObjectField) {
    decode_helpers.query_schema_needs_string(Some(field.schema_ref))
  }

  let json_response_schemas =
    list.filter_map(responses, fn(response) {
      case dict.to_list(response.content) {
        [#(name, openapi.MediaType(schema: Some(schema_ref), ..))] ->
          case content_type.is_json_compatible(name) {
            True -> Ok(schema_ref)
            False -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    })

  RouterRequirements(
    has_deep_object: deep_objects != [],
    has_deep_object_with_ap:,
    needs_deep_object_present: list.any(deep_object_values, fn(entry) {
      let #(param, additional_properties) = entry
      !param.required && additional_properties != openapi.Untyped
    }),
    has_deep_object_untyped_ap: list.any(deep_object_values, fn(entry) {
      entry.1 == openapi.Untyped
    }),
    has_form_urlencoded_body:,
    has_multipart_body:,
    has_binary_request_body:,
    // The route arms shadow `body` with the String conversion
    // only for non-binary arms that actually have a request body.
    // The `bit_array` / `result` imports are needed iff at least
    // one such arm exists alongside a binary one.
    needs_bit_array_import: has_binary_request_body
      && list.any(operations, fn(operation) {
      option.is_some(operation.request_body)
      && !decode_helpers.operation_uses_octet_stream_body(operation)
    }),
    has_nested_form_urlencoded_body: list.any(
      bodies,
      decode_helpers.form_body_has_nested_object(_, ctx),
    ),
    needs_int: needs_number(
      decode_helpers.query_schema_needs_int,
      decode_helpers.body_field_kind_needs_int,
      "Int",
    ),
    needs_float: needs_number(
      decode_helpers.query_schema_needs_float,
      decode_helpers.body_field_kind_needs_float,
      "Float",
    ),
    needs_string: has_form_urlencoded_body
      || has_multipart_body
      || has_deep_object_with_ap
      || list.any(deep_object_fields, field_needs_string)
      || any_param(fn(param) {
      case param.in_ {
        openapi.InCookie -> True
        openapi.InQuery | openapi.InHeader ->
          decode_helpers.query_schema_needs_string(spec.parameter_schema(param))
        openapi.InPath -> decode_helpers.path_param_needs_string(param, ctx)
      }
    }),
    needs_cookie_lookup:,
    needs_list_import: needs_cookie_lookup
      || deep_objects != []
      || has_form_urlencoded_body
      || has_multipart_body
      || header_specs != []
      || any_param(fn(param) {
      case param.in_, spec.parameter_schema(param) {
        openapi.InQuery, Some(Inline(openapi.ArraySchema(..)))
        | openapi.InHeader, Some(Inline(openapi.ArraySchema(..)))
        -> True
        openapi.InPath, _ -> decode_helpers.path_param_is_list(param, ctx)
        openapi.InQuery, _ | openapi.InHeader, _ | openapi.InCookie, _ -> False
      }
    }),
    needs_option: any_param(fn(param) { !param.required })
      || list.any(bodies, fn(body) { !body.required })
      || list.any(
      list.flatten([deep_object_fields, form_fields, multipart_fields]),
      fn(field) { !field.required },
    )
      || list.any(header_specs, fn(header) { !header.required }),
    needs_json: json_response_schemas != [],
    needs_decode: list.any(bodies, fn(body) {
      list.any(dict.keys(body.content), content_type.is_json_compatible)
    }),
    // The router calls `encode.*` only for a `$ref` response schema or an
    // array of `$ref` items; primitive schemas use `json.*` directly.
    needs_encode: list.any(json_response_schemas, fn(schema_ref) {
      case schema_ref {
        Reference(..) | Inline(openapi.ArraySchema(items: Reference(..), ..)) ->
          True
        Inline(_) -> False
      }
    }),
    uses_query: has_param_in(openapi.InQuery),
    uses_headers: has_multipart_body
      || has_param_in(openapi.InHeader)
      || needs_cookie_lookup,
    uses_body: list.any(operations, fn(operation) {
      option.is_some(operation.request_body)
    }),
    has_params_ops: list.any(operations, fn(operation) {
      operation.parameters != [] || option.is_some(operation.request_body)
    }),
    has_enum_ref_params: any_param(decode_helpers.parameter_uses_enum_type(
      _,
      ctx,
    )),
    needs_guards: context.config(ctx).validate
      && list.any(bodies, body_needs_guard_validation(_, ctx)),
  )
}

fn resolved_value(ref_or: openapi.RefOr(a)) -> Result(a, Nil) {
  case ref_or {
    Value(value) -> Ok(value)
    openapi.Ref(_) -> Error(Nil)
  }
}

/// Render the final import list from structured requirements.
pub fn imports(requirements: RouterRequirements, ctx: Context) -> List(String) {
  let package = context.config(ctx).package
  import_analysis.needed_modules([
    #(True, "gleam/dict.{type Dict}"),
    #(requirements.needs_list_import, "gleam/list"),
    #(
      requirements.needs_cookie_lookup || requirements.has_form_urlencoded_body,
      "gleam/uri",
    ),
    #(requirements.needs_int, "gleam/int"),
    #(requirements.needs_float, "gleam/float"),
    #(requirements.needs_option, "gleam/option.{None, Some}"),
    #(requirements.needs_json || requirements.needs_guards, "gleam/json"),
    #(requirements.needs_string, "gleam/string"),
    #(requirements.has_deep_object_untyped_ap, "gleam/dynamic"),
    // When the route signature is `body: BitArray`
    // and at least one non-binary arm exists, every non-binary
    // arm shadows `body` with
    // `bit_array.to_string(body) |> result.unwrap("")`.
    // Pure-binary specs skip the imports to avoid unused warnings.
    #(requirements.needs_bit_array_import, "gleam/bit_array"),
    #(requirements.needs_bit_array_import, "gleam/result"),
    #(True, package <> "/handlers"),
    #(True, package <> "/handlers_generated"),
    #(
      requirements.has_deep_object
        || requirements.has_form_urlencoded_body
        || requirements.has_multipart_body
        || requirements.has_enum_ref_params,
      package <> "/types",
    ),
    #(requirements.needs_decode, package <> "/decode"),
    #(requirements.needs_encode, package <> "/encode"),
    #(requirements.has_params_ops, package <> "/request_types"),
    #(True, package <> "/response_types"),
    #(requirements.needs_guards, package <> "/guards"),
  ])
}

fn body_needs_guard_validation(
  body: openapi.RequestBody(Resolved),
  ctx: Context,
) -> Bool {
  case dict.values(body.content) {
    [openapi.MediaType(schema: Some(schema_ref), ..)] ->
      case schema_ref {
        Inline(openapi.ObjectSchema(..)) | Inline(openapi.AllOfSchema(..)) ->
          True
        Reference(name:, ..) -> guards.schema_has_validator(name, ctx)
        Inline(_) -> False
      }
    _ -> False
  }
}

/// One response header as the router emits it: the wire name, the record
/// field, the field's Gleam type, and whether the header is required.
pub type HeaderSpec {
  HeaderSpec(
    header_name: String,
    field_name: String,
    field_type: String,
    required: Bool,
  )
}

/// The response headers sorted by name.
pub fn sorted_header_specs(
  headers: dict.Dict(String, openapi.Header),
) -> List(HeaderSpec) {
  use #(header_name, header) <- list.map(schema_utils.sorted_entries(headers))
  HeaderSpec(
    header_name:,
    field_name: naming.to_snake_case(header_name),
    field_type: ir_build.header_schema_to_type(header.schema),
    required: header.required,
  )
}
