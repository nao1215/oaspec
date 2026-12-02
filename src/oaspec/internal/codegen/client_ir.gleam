import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import oaspec/internal/codegen/context.{type Context}
import oaspec/internal/codegen/guards
import oaspec/internal/codegen/import_analysis
import oaspec/internal/codegen/operation_ir
import oaspec/internal/codegen/schema_utils
import oaspec/internal/openapi/spec
import oaspec/internal/util/content_type as ct_util
import oaspec/openapi.{Inline, Value}

/// Structured import / helper requirements for client generation.
pub type ClientRequirements {
  ClientRequirements(
    needs_float: Bool,
    has_multi_content_response: Bool,
    has_form_urlencoded: Bool,
    has_multipart: Bool,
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
  let operations = context.operations(ctx)
  let all_params =
    list.flat_map(operations, fn(op) {
      let context.AnalyzedOperation(_, operation, _, _) = op
      list.filter_map(operation.parameters, fn(ref_p) {
        case ref_p {
          Value(p) -> Ok(p)
          _ -> Error(Nil)
        }
      })
    })

  let needs_float_param =
    list.any(all_params, fn(p) {
      param_value_schema_is(p, ctx, fn(s) {
        case s {
          openapi.NumberSchema(..) -> True
          _ -> False
        }
      })
    })
    || deep_object_param_has_property(operations, ctx, fn(s) {
      case s {
        openapi.NumberSchema(..) -> True
        _ -> False
      }
    })
  let has_multi_content_response =
    list.any(operations, fn(op) {
      let context.AnalyzedOperation(_, operation, _, _) = op
      list.any(dict.to_list(operation.responses), fn(entry) {
        let #(_, ref_or) = entry
        case ref_or {
          Value(response) -> list.length(dict.to_list(response.content)) > 1
          _ -> False
        }
      })
    })

  let has_form_urlencoded =
    list.any(operations, fn(op) {
      let context.AnalyzedOperation(_, operation, _, _) = op
      case operation.request_body {
        Some(Value(rb)) ->
          list.any(dict.to_list(rb.content), fn(ce) {
            let #(key, _) = ce
            key == "application/x-www-form-urlencoded"
          })
        _ -> False
      }
    })

  let has_multipart =
    list.any(operations, fn(op) {
      let context.AnalyzedOperation(_, operation, _, _) = op
      case operation.request_body {
        Some(Value(rb)) ->
          list.any(dict.to_list(rb.content), fn(ce) {
            let #(key, _) = ce
            key == "multipart/form-data"
          })
        _ -> False
      }
    })

  // A multipart body with `array` properties uses
  // `list.fold(...)` to expand into per-element parts, and `object`
  // properties use `json.to_string(encode.encode_<schema>_json(...))`
  // to emit a JSON-bodied part. Surface those needs to the import
  // builder.
  let has_multipart_array_field =
    multipart_has_field(operations, ctx, fn(s) {
      case s {
        openapi.ArraySchema(..) -> True
        _ -> False
      }
    })
  let has_multipart_object_field =
    multipart_has_field(operations, ctx, fn(s) {
      case s {
        openapi.ObjectSchema(..) -> True
        _ -> False
      }
    })
  // Every optional multipart field is written through a
  // `Some(v) -> ... None -> parts` arm.
  let has_multipart_optional_field =
    multipart_has_optional_field(operations, ctx)
  // Integer and number parts, and the items of array parts, are written
  // with `int.to_string` / `float.to_string`.
  let has_multipart_int =
    multipart_has_field_or_item(operations, ctx, fn(s) {
      case s {
        openapi.IntegerSchema(..) -> True
        _ -> False
      }
    })
  let has_multipart_float =
    multipart_has_field_or_item(operations, ctx, fn(s) {
      case s {
        openapi.NumberSchema(..) -> True
        _ -> False
      }
    })
  // An object part that hoist left inline is written with
  // `string.inspect`.
  let has_multipart_inline_object_field =
    multipart_has_inline_object_field(operations, ctx)

  // DeepObject parameters expand each property into a
  // bracketed-bracketed query entry; optional outer or inner
  // properties wrap the emission in `Some(_) -> ... None -> query`
  // arms so the import set must carry the option constructors.
  let has_deep_object_param =
    list.any(operations, fn(op) {
      let context.AnalyzedOperation(_, operation, _, _) = op
      list.any(operation.parameters, fn(rp) {
        case rp {
          Value(p) -> operation_ir.is_deep_object_param(p, ctx)
          _ -> False
        }
      })
    })

  // When any response declares `headers:`, the client
  // assembles a typed headers record by calling `list.key_find` on
  // `resp.headers`. That makes `gleam/list` mandatory and (for any
  // optional header field) brings `Some`/`None` into the body of the
  // function. Track both signals here so the import builder picks up
  // the right shapes.
  let has_response_headers =
    list.any(operations, fn(op) {
      let context.AnalyzedOperation(_, operation, _, _) = op
      list.any(dict.to_list(operation.responses), fn(entry) {
        let #(_, ref_or) = entry
        case ref_or {
          Value(response) -> dict.size(response.headers) > 0
          _ -> False
        }
      })
    })
  let has_optional_response_headers =
    list.any(operations, fn(op) {
      let context.AnalyzedOperation(_, operation, _, _) = op
      list.any(dict.to_list(operation.responses), fn(entry) {
        let #(_, ref_or) = entry
        case ref_or {
          Value(response) ->
            list.any(dict.to_list(response.headers), fn(h_entry) {
              let #(_, header) = h_entry
              !header.required
            })
          _ -> False
        }
      })
    })

  let needs_list =
    has_form_urlencoded
    || has_multi_content_response
    || has_response_headers
    // The multipart body joins its parts with `list.reverse`, and
    // array fields fold the input via list.fold.
    || has_multipart
    || has_multipart_array_field
    || list.any(all_params, fn(p) { p.in_ == openapi.InQuery })
    || list.any(all_params, fn(p) { p.in_ == openapi.InCookie })
    || list.any(all_params, fn(p) { p.in_ == openapi.InHeader })
    || list.any(all_params, fn(p) {
      spec.parameter_schema(p)
      |> option.then(schema_utils.array_items(_, ctx))
      |> option.is_some
    })

  let needs_dyn_decode =
    list.any(operations, fn(op) {
      let context.AnalyzedOperation(_, operation, _, _) = op
      list.any(dict.to_list(operation.responses), fn(entry) {
        let #(_, ref_or) = entry
        case ref_or {
          Value(response) ->
            list.any(single_content_entry(response), fn(ce) {
              let #(media_type_name, mt) = ce
              // */* and application/octet-stream responses
              // decode through `bytes_body`, not `dyn_decode`, so they
              // must not pull the dynamic-decode import in even when
              // their inline schema is a primitive.
              case ct_util.from_string(media_type_name) {
                ct_util.TextPlain -> False
                ct_util.ApplicationOctetStream | ct_util.Wildcard -> False
                _ ->
                  case mt.schema {
                    // Array responses keyed by `$ref` items also go
                    // through `dyn_decode.list(...)`, so the import
                    // must fire for them too.
                    Some(Inline(openapi.ArraySchema(items: _, ..))) -> True
                    Some(Inline(openapi.StringSchema(..))) -> True
                    Some(Inline(openapi.IntegerSchema(..))) -> True
                    Some(Inline(openapi.NumberSchema(..))) -> True
                    Some(Inline(openapi.BooleanSchema(..))) -> True
                    _ -> False
                  }
              }
            })
          _ -> False
        }
      })
    })

  let has_form_urlencoded_json_escape =
    list.any(operations, fn(op) {
      let context.AnalyzedOperation(_, operation, _, _) = op
      case operation.request_body {
        Some(Value(rb)) ->
          list.any(dict.to_list(rb.content), fn(ce) {
            let #(ct_name, mt) = ce
            case ct_util.from_string(ct_name) {
              ct_util.FormUrlEncoded -> form_body_uses_json_escape(mt, ctx)
              _ -> False
            }
          })
        _ -> False
      }
    })

  // Query / header / cookie array params with non-primitive items
  // and deepObject params with composite sub-properties both emit
  // `json.to_string(...)`.
  let has_param_json_escape =
    list.any(all_params, fn(p) { param_uses_json_escape(p, ctx) })

  let needs_json =
    needs_dyn_decode
    // Object multipart fields are JSON-encoded into one part,
    // pulling in json.to_string + the per-schema encoder.
    || has_multipart_object_field
    || has_form_urlencoded_json_escape
    || has_param_json_escape
    || list.any(operations, fn(op) {
      let context.AnalyzedOperation(_, operation, _, _) = op
      case operation.request_body {
        Some(Value(rb)) ->
          list.any(dict.to_list(rb.content), fn(ce) {
            let #(ct_name, mt) = ce
            // An `application/octet-stream` body is
            // wrapped via `transport.BytesBody`, not
            // `json.to_string`, so a `type: string, format: binary`
            // request body must not pull in `gleam/json`.
            case ct_util.from_string(ct_name) {
              ct_util.ApplicationOctetStream | ct_util.Wildcard -> False
              _ ->
                case mt.schema {
                  Some(Inline(openapi.StringSchema(..))) -> True
                  Some(Inline(openapi.IntegerSchema(..))) -> True
                  Some(Inline(openapi.NumberSchema(..))) -> True
                  Some(Inline(openapi.BooleanSchema(..))) -> True
                  _ -> False
                }
            }
          })
        _ -> False
      }
    })

  let needs_string =
    has_multi_content_response
    || has_form_urlencoded
    || has_multipart_inline_object_field
    || list.any(all_params, fn(p) {
      p.in_ == openapi.InPath || p.in_ == openapi.InCookie
    })

  let needs_typed_schemas =
    import_analysis.operations_need_typed_schemas(operations)
  // `needs_option_type` represents the bare `Option(...)` type
  // appearing in client function SIGNATURES. Optional response
  // headers do not surface in signatures (only as `Some`/`None`
  // constructors inside function bodies), so they are not added
  // here.
  let needs_option_type =
    import_analysis.operations_have_optional_params(operations)
    || import_analysis.operations_have_optional_body(operations)
  let needs_some_ctor =
    needs_option_type
    || has_optional_response_headers
    || any_operation_has_server(ctx)
    || has_multipart_optional_field
    // DeepObject params unwrap optional outer / inner
    // properties through `Some(...) -> ... None -> query`.
    || has_deep_object_param
  let needs_none_ctor =
    needs_option_type
    || has_optional_response_headers
    || any_operation_has_no_server(ctx)
    || has_multipart_optional_field
    || has_deep_object_param

  // Typed response headers (`type: integer`, `type: number`)
  // are extracted via `int.parse` / `float.parse`, so we must import
  // those modules whenever any operation declares such a header.
  let has_int_response_header =
    list.any(operations, fn(op) {
      let context.AnalyzedOperation(_, operation, _, _) = op
      list.any(dict.to_list(operation.responses), fn(entry) {
        let #(_, ref_or) = entry
        case ref_or {
          Value(response) ->
            list.any(dict.to_list(response.headers), fn(h_entry) {
              let #(_, header) = h_entry
              case header.schema {
                Some(Inline(openapi.IntegerSchema(..))) -> True
                _ -> False
              }
            })
          _ -> False
        }
      })
    })
  let has_float_response_header =
    list.any(operations, fn(op) {
      let context.AnalyzedOperation(_, operation, _, _) = op
      list.any(dict.to_list(operation.responses), fn(entry) {
        let #(_, ref_or) = entry
        case ref_or {
          Value(response) ->
            list.any(dict.to_list(response.headers), fn(h_entry) {
              let #(_, header) = h_entry
              case header.schema {
                Some(Inline(openapi.NumberSchema(..))) -> True
                _ -> False
              }
            })
          _ -> False
        }
      })
    })

  // Form-urlencoded bodies stringify each scalar leaf via
  // `int.to_string` / `float.to_string` for the matching primitive
  // types (a Bool is written as `true` / `false` with no import). The
  // form-body emitter walks the tree recursively, so the import-needs
  // analyser has to mirror the same walk to pull `gleam/int` /
  // `gleam/float` into the import set when the body shape calls for
  // them.
  let has_form_urlencoded_int =
    form_body_has_primitive(operations, ctx, fn(s) {
      case s {
        openapi.IntegerSchema(..) -> True
        _ -> False
      }
    })
  let has_form_urlencoded_float =
    form_body_has_primitive(operations, ctx, fn(s) {
      case s {
        openapi.NumberSchema(..) -> True
        _ -> False
      }
    })

  let needs_int =
    has_int_response_header
    || has_form_urlencoded_int
    || has_multipart_int
    || list.any(all_params, fn(p) {
      param_value_schema_is(p, ctx, fn(s) {
        case s {
          openapi.IntegerSchema(..) -> True
          _ -> False
        }
      })
    })
    || deep_object_param_has_property(operations, ctx, fn(s) {
      case s {
        openapi.IntegerSchema(..) -> True
        _ -> False
      }
    })

  let needs_float =
    needs_float_param
    || has_float_response_header
    || has_form_urlencoded_float
    || has_multipart_float

  // Gate on `mt.schema = Some(_)` and on a single media type so the
  // import-needs analyzer agrees with `client_response.gleam`'s
  // emission gate. A schema-less wildcard / octet-stream response
  // falls through to `empty_body_branch`, and a response with several
  // media types is read as text; neither calls `bytes_body(...)`, so
  // emitting the helper anyway leaves it defined-but-unreferenced.
  let needs_bytes_helper =
    list.any(operations, fn(op) {
      let context.AnalyzedOperation(_, operation, _, _) = op
      list.any(dict.to_list(operation.responses), fn(entry) {
        let #(_, ref_or) = entry
        case ref_or {
          Value(response) ->
            list.any(single_content_entry(response), fn(ce) {
              let #(name, mt) = ce
              case ct_util.from_string(name), mt.schema {
                ct_util.ApplicationOctetStream, Some(_) -> True
                ct_util.Wildcard, Some(_) -> True
                _, _ -> False
              }
            })
          _ -> False
        }
      })
    })

  let needs_text_helper =
    list.any(operations, fn(op) {
      let context.AnalyzedOperation(_, operation, _, _) = op
      list.any(dict.to_list(operation.responses), fn(entry) {
        let #(_, ref_or) = entry
        case ref_or {
          Value(response) ->
            list.any(dict.to_list(response.content), fn(ce) {
              let #(_, mt) = ce
              case mt.schema {
                Some(_) -> True
                None -> False
              }
            })
          _ -> False
        }
      })
    })

  let needs_uri =
    has_form_urlencoded
    || list.any(all_params, fn(p) {
      p.in_ == openapi.InPath || p.in_ == openapi.InCookie
    })

  let needs_guards =
    context.config(ctx).validate
    && list.any(operations, fn(op) {
      let context.AnalyzedOperation(_, operation, _, _) = op
      case operation.request_body {
        Some(Value(rb)) -> {
          let content_entries = dict.to_list(rb.content)
          case content_entries {
            [#(_, mt)] ->
              case mt.schema {
                Some(openapi.Reference(name:, ..)) ->
                  guards.schema_has_validator(name, ctx)
                _ -> False
              }
            _ -> False
          }
        }
        _ -> False
      }
    })

  ClientRequirements(
    needs_float: needs_float,
    has_multi_content_response: has_multi_content_response,
    has_form_urlencoded: has_form_urlencoded,
    has_multipart: has_multipart,
    needs_list: needs_list,
    needs_dyn_decode: needs_dyn_decode,
    needs_json: needs_json,
    needs_string: needs_string,
    needs_typed_schemas: needs_typed_schemas,
    needs_option_type: needs_option_type,
    needs_some_ctor: needs_some_ctor,
    needs_none_ctor: needs_none_ctor,
    needs_int: needs_int,
    needs_bytes_helper: needs_bytes_helper,
    needs_text_helper: needs_text_helper,
    needs_uri: needs_uri,
    needs_guards: needs_guards,
  )
}

/// Predicate helpers for multipart object/array fields.
/// Detects whether any operation has a multipart/form-data body
/// containing a property whose resolved schema matches `pred`.
fn multipart_has_field(
  operations: List(context.AnalyzedOperation),
  ctx: Context,
  pred: fn(openapi.SchemaObject) -> Bool,
) -> Bool {
  list.any(operations, fn(op) {
    let context.AnalyzedOperation(_, operation, _, _) = op
    case operation.request_body {
      Some(Value(rb)) ->
        case dict.get(rb.content, "multipart/form-data") {
          Ok(media_type) ->
            multipart_object_props(media_type.schema, ctx)
            |> list.any(fn(entry) {
              let #(_, prop_ref) = entry
              case
                context.resolve_schema_ref(prop_ref, ctx) |> option.from_result
              {
                Some(s) -> pred(s)
                None -> False
              }
            })
          // nolint: thrown_away_error -- absent multipart key just means no field to inspect
          Error(_) -> False
        }
      _ -> False
    }
  })
}

fn multipart_has_optional_field(
  operations: List(context.AnalyzedOperation),
  ctx: Context,
) -> Bool {
  list.any(operations, fn(op) {
    let context.AnalyzedOperation(_, operation, _, _) = op
    case operation.request_body {
      Some(Value(rb)) ->
        case dict.get(rb.content, "multipart/form-data") {
          Ok(media_type) ->
            case
              option.then(media_type.schema, fn(r) {
                context.resolve_schema_ref(r, ctx) |> option.from_result
              })
            {
              Some(openapi.ObjectSchema(properties:, required:, ..)) ->
                list.any(dict.keys(properties), fn(name) {
                  !list.contains(required, name)
                })
              _ -> False
            }
          // nolint: thrown_away_error -- absent multipart key just means no field to inspect
          Error(_) -> False
        }
      _ -> False
    }
  })
}

/// `multipart_has_field` that also looks at the items of array fields.
fn multipart_has_field_or_item(
  operations: List(context.AnalyzedOperation),
  ctx: Context,
  pred: fn(openapi.SchemaObject) -> Bool,
) -> Bool {
  multipart_has_field(operations, ctx, fn(s) {
    pred(s)
    || case s {
      openapi.ArraySchema(items:, ..) ->
        context.resolve_schema_ref(items, ctx)
        |> option.from_result
        |> option.map(pred)
        == Some(True)
      _ -> False
    }
  })
}

fn multipart_has_inline_object_field(
  operations: List(context.AnalyzedOperation),
  ctx: Context,
) -> Bool {
  list.any(operations, fn(op) {
    let context.AnalyzedOperation(_, operation, _, _) = op
    case operation.request_body {
      Some(Value(rb)) ->
        case dict.get(rb.content, "multipart/form-data") {
          Ok(media_type) ->
            multipart_object_props(media_type.schema, ctx)
            |> list.any(fn(entry) {
              case entry.1 {
                Inline(openapi.ObjectSchema(..)) -> True
                _ -> False
              }
            })
          // nolint: thrown_away_error -- absent multipart key just means no field to inspect
          Error(_) -> False
        }
      _ -> False
    }
  })
}

fn multipart_object_props(
  media_schema: Option(openapi.SchemaRef),
  ctx: Context,
) -> List(#(String, openapi.SchemaRef)) {
  case
    option.then(media_schema, fn(r) {
      context.resolve_schema_ref(r, ctx) |> option.from_result
    })
  {
    Some(openapi.ObjectSchema(properties:, ..)) -> dict.to_list(properties)
    _ -> []
  }
}

/// Mirror of the client emitter's "JSON escape hatch fires" decision
/// for a `application/x-www-form-urlencoded` media type. Returns True
/// when at least one property either has an explicit
/// `encoding[<field>].contentType: application/json` annotation or
/// transitively contains a composite (`oneOf` / `anyOf` / `allOf`)
/// shape — both branches emit `json.to_string(...)` and so require
/// `gleam/json` in the client's import set.
fn form_body_uses_json_escape(mt: openapi.MediaType, ctx: Context) -> Bool {
  let explicit =
    list.any(dict.to_list(mt.encoding), fn(entry) {
      let #(_, enc) = entry
      case enc.content_type {
        Some(value) ->
          case ct_util.from_string(value) {
            ct_util.ApplicationJson -> True
            _ -> False
          }
        None -> False
      }
    })
  let composite = case
    option.then(mt.schema, fn(r) {
      context.resolve_schema_ref(r, ctx) |> option.from_result
    })
  {
    Some(openapi.ObjectSchema(properties:, ..)) ->
      dict.to_list(properties)
      |> list.any(fn(entry) {
        let #(_, child_schema) = entry
        ref_contains_composite(child_schema, ctx)
      })
    _ -> False
  }
  explicit || composite
}

/// Mirror of the client emitter's "JSON escape hatch fires" decision
/// for a query / header / cookie / deepObject parameter. Returns True
/// when the emitter will produce `json.to_string(...)` and so requires
/// `gleam/json` in the import set.
fn param_uses_json_escape(
  param: openapi.Parameter(openapi.Resolved),
  ctx: Context,
) -> Bool {
  let in_query = case param.in_ {
    openapi.InQuery -> True
    _ -> False
  }
  let array_items =
    spec.parameter_schema(param)
    |> option.then(schema_utils.array_items(_, ctx))
  let array_with_non_primitive_items = case in_query, array_items {
    True, Some(items) -> !schema_utils.resolves_to_primitive(items, ctx)
    _, _ -> False
  }
  let deep_object_composite = case
    operation_ir.is_deep_object_param(param, ctx)
  {
    True ->
      case
        option.then(spec.parameter_schema(param), fn(r) {
          context.resolve_schema_ref(r, ctx) |> option.from_result
        })
      {
        Some(openapi.ObjectSchema(properties:, ..)) ->
          dict.to_list(properties)
          |> list.any(fn(entry) {
            let #(_, child_schema) = entry
            ref_contains_composite(child_schema, ctx)
          })
        _ -> False
      }
    False -> False
  }
  array_with_non_primitive_items || deep_object_composite
}

/// Returns True when any operation's `application/x-www-form-urlencoded`
/// body has a primitive leaf (anywhere in the property tree) matching
/// `pred`. The form-body emitter walks objects and arrays recursively,
/// stringifying each scalar leaf with the matching `<gleam>.to_string`
/// helper, so the import-needs analyser has to mirror that walk.
fn form_body_has_primitive(
  operations: List(context.AnalyzedOperation),
  ctx: Context,
  pred: fn(openapi.SchemaObject) -> Bool,
) -> Bool {
  list.any(operations, fn(op) {
    let context.AnalyzedOperation(_, operation, _, _) = op
    case operation.request_body {
      Some(Value(rb)) ->
        list.any(dict.to_list(rb.content), fn(ce) {
          let #(ct_name, mt) = ce
          case ct_util.from_string(ct_name) {
            ct_util.FormUrlEncoded ->
              case
                option.then(mt.schema, fn(r) {
                  context.resolve_schema_ref(r, ctx) |> option.from_result
                })
              {
                Some(s) -> ref_contains_primitive(Inline(s), ctx, pred)
                None -> False
              }
            _ -> False
          }
        })
      _ -> False
    }
  })
}

fn ref_contains_primitive(
  ref: openapi.SchemaRef,
  ctx: Context,
  pred: fn(openapi.SchemaObject) -> Bool,
) -> Bool {
  case context.resolve_schema_ref(ref, ctx) |> option.from_result {
    Some(s) ->
      case pred(s) {
        True -> True
        False ->
          case s {
            openapi.ArraySchema(items:, ..) ->
              ref_contains_primitive(items, ctx, pred)
            openapi.ObjectSchema(properties:, ..) ->
              dict.to_list(properties)
              |> list.any(fn(entry) {
                let #(_, child) = entry
                ref_contains_primitive(child, ctx, pred)
              })
            _ -> False
          }
      }
    None -> False
  }
}

fn ref_contains_composite(ref: openapi.SchemaRef, ctx: Context) -> Bool {
  case context.resolve_schema_ref(ref, ctx) |> option.from_result {
    Some(openapi.OneOfSchema(..))
    | Some(openapi.AnyOfSchema(..))
    | Some(openapi.AllOfSchema(..)) -> True
    Some(openapi.ArraySchema(items:, ..)) -> ref_contains_composite(items, ctx)
    Some(openapi.ObjectSchema(properties:, ..)) ->
      dict.to_list(properties)
      |> list.any(fn(entry) {
        let #(_, child_schema) = entry
        ref_contains_composite(child_schema, ctx)
      })
    _ -> False
  }
}

/// Predicate helper for deepObject query parameter
/// sub-properties. Detects whether any deepObject query parameter has
/// a (recursively-nested) property whose resolved schema matches
/// `pred`. The deepObject codegen path emits `int.to_string` /
/// `float.to_string` for numeric sub-properties, so the import gate
/// must mirror that recursion to pull in `gleam/int` / `gleam/float`.
/// Whether the parameter's value, or each item of an array parameter,
/// resolves through any `$ref` to a schema that matches `pred`. The
/// client stringifies such values with `int.to_string` /
/// `float.to_string`.
fn param_value_schema_is(
  p: openapi.Parameter(openapi.Resolved),
  ctx: context.Context,
  pred: fn(openapi.SchemaObject) -> Bool,
) -> Bool {
  case
    spec.parameter_schema(p)
    |> option.map(context.resolve_schema_ref(_, ctx))
  {
    Some(Ok(openapi.ArraySchema(items:, ..))) ->
      context.resolve_schema_ref(items, ctx)
      |> result.map(pred)
      |> result.unwrap(False)
    Some(Ok(schema)) -> pred(schema)
    _ -> False
  }
}

fn deep_object_param_has_property(
  operations: List(context.AnalyzedOperation),
  ctx: Context,
  pred: fn(openapi.SchemaObject) -> Bool,
) -> Bool {
  list.any(operations, fn(op) {
    let context.AnalyzedOperation(_, operation, _, _) = op
    list.any(operation.parameters, fn(rp) {
      case rp {
        Value(p) ->
          case operation_ir.is_deep_object_param(p, ctx) {
            False -> False
            True ->
              case spec.parameter_schema(p) {
                Some(ref) ->
                  case
                    context.resolve_schema_ref(ref, ctx) |> option.from_result
                  {
                    Some(obj) -> object_properties_match(obj, ctx, pred)
                    None -> False
                  }
                None -> False
              }
          }
        _ -> False
      }
    })
  })
}

/// Walk the leaves of an `ObjectSchema`'s property tree, calling
/// `pred` on each resolved schema. Recurses into nested
/// `ObjectSchema` properties so the import-needs analysis mirrors
/// `emit_deep_object_nested_object/_property` in
/// `oaspec/internal/codegen/client.gleam`.
fn object_properties_match(
  obj: openapi.SchemaObject,
  ctx: Context,
  pred: fn(openapi.SchemaObject) -> Bool,
) -> Bool {
  case obj {
    openapi.ObjectSchema(properties:, ..) ->
      list.any(dict.to_list(properties), fn(entry) {
        let #(_, prop_ref) = entry
        case context.resolve_schema_ref(prop_ref, ctx) |> option.from_result {
          Some(prop_schema) ->
            pred(prop_schema) || object_properties_match(prop_schema, ctx, pred)
          None -> False
        }
      })
    _ -> False
  }
}

/// Optional `gleam/option` import line for client signatures and ctors.
fn option_import(requirements: ClientRequirements) -> Option(String) {
  case
    requirements.needs_option_type,
    requirements.needs_some_ctor,
    requirements.needs_none_ctor
  {
    True, _, _ -> Some("gleam/option.{type Option, None, Some}")
    False, True, True -> Some("gleam/option.{None, Some}")
    False, True, False -> Some("gleam/option.{Some}")
    False, False, True -> Some("gleam/option.{None}")
    False, False, False -> None
  }
}

/// Render the final import list from structured requirements.
pub fn imports(requirements: ClientRequirements, ctx: Context) -> List(String) {
  let base_imports = [
    "gleam/result",
    "oaspec/transport",
    context.config(ctx).package <> "/decode",
    context.config(ctx).package <> "/response_types",
  ]
  // Request literals name their method as `http.Get` etc., so gleam/http is
  // only imported when the client has an operation to build.
  let base_imports = case context.operations(ctx) {
    [] -> base_imports
    _ -> ["gleam/http", ..base_imports]
  }
  let base_imports = case requirements.needs_int {
    True -> ["gleam/int", ..base_imports]
    False -> base_imports
  }
  let base_imports = case option_import(requirements) {
    Some(import_line) -> [import_line, ..base_imports]
    None -> base_imports
  }
  let base_imports = case requirements.needs_typed_schemas {
    True ->
      list.append(
        [
          context.config(ctx).package <> "/types",
          context.config(ctx).package <> "/encode",
        ],
        base_imports,
      )
    False -> base_imports
  }
  let base_imports = [
    context.config(ctx).package <> "/request_types",
    ..base_imports
  ]
  let base_imports = case requirements.needs_string {
    True -> ["gleam/string", ..base_imports]
    False -> base_imports
  }
  let imports = case requirements.needs_dyn_decode {
    True -> ["gleam/dynamic/decode as dyn_decode", ..base_imports]
    False -> base_imports
  }
  let imports = case requirements.needs_json {
    True -> ["gleam/json", ..imports]
    False -> imports
  }
  let imports = case requirements.needs_float {
    True -> ["gleam/float", ..imports]
    False -> imports
  }
  let imports = case requirements.needs_list {
    True -> ["gleam/list", ..imports]
    False -> imports
  }
  // Multipart parts are assembled as bytes.
  let imports = case requirements.has_multipart {
    True -> ["gleam/bit_array", ..imports]
    False -> imports
  }
  let imports = case requirements.needs_uri {
    True -> ["gleam/uri", ..imports]
    False -> imports
  }
  case requirements.needs_guards {
    True -> [context.config(ctx).package <> "/guards", ..imports]
    False -> imports
  }
}

fn any_operation_has_server(ctx: Context) -> Bool {
  list.any(context.operations(ctx), fn(op) {
    let context.AnalyzedOperation(_, operation, _, _) = op
    case operation.servers {
      [] ->
        case context.spec(ctx).servers {
          [] -> False
          _ -> True
        }
      _ -> True
    }
  })
}

fn any_operation_has_no_server(ctx: Context) -> Bool {
  list.any(context.operations(ctx), fn(op) {
    let context.AnalyzedOperation(_, operation, _, _) = op
    case operation.servers {
      [] ->
        case context.spec(ctx).servers {
          [] -> True
          _ -> False
        }
      _ -> False
    }
  })
}

/// The response's media type when it declares exactly one. A response
/// with several media types is decoded as raw text whatever the media
/// types are, so it never calls `bytes_body` or `dyn_decode`.
fn single_content_entry(
  response: openapi.Response(stage),
) -> List(#(String, openapi.MediaType)) {
  case dict.to_list(response.content) {
    [entry] -> [entry]
    _ -> []
  }
}
