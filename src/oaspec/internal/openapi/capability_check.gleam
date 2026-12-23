import gleam/dict.{type Dict}
import gleam/http.{type Method} as _
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import oaspec/config
import oaspec/internal/capability
import oaspec/internal/codegen/context.{type Context}
import oaspec/internal/openapi/diagnostic
import oaspec/internal/openapi/location_index.{type LocationIndex}
import oaspec/internal/openapi/operations
import oaspec/internal/openapi/schema
import oaspec/internal/openapi/spec
import oaspec/internal/util/http
import oaspec/openapi.{
  type Diagnostic, type MediaType, type OpenApiSpec, type Resolved,
  type SchemaObject, type SchemaRef, type SourceLoc, type Target, AllOfSchema,
  AnyOfSchema, ArraySchema, BooleanSchema, Forbidden, Inline, IntegerSchema,
  NumberSchema, ObjectSchema, OneOfSchema, Ref, Reference, SeverityError,
  SeverityWarning, StringSchema, TargetBoth, TargetServer, Typed, Unspecified,
  Untyped, Value,
}

/// Run capability checks on a resolved spec.
/// Returns errors for unsupported features and warnings for parsed-but-unused features.
///
/// The `index` carries YAML line/column information used to attach
/// `SourceLoc` to each diagnostic. Callers that genuinely
/// have no source-location data (e.g. tests that synthesise a
/// `OpenApiSpec` directly) can pass `location_index.empty()`; every
/// diagnostic will then carry `NoSourceLoc`.
pub fn check(
  spec: OpenApiSpec(Resolved),
  index: LocationIndex,
) -> List(Diagnostic) {
  let schema_errors = check_schemas(spec, index)
  let security_errors = check_security_schemes(spec, index)
  list.flatten([schema_errors, security_errors])
}

/// Check all schemas for unsupported keywords stored during lossless parse.
/// Covers both component schemas and inline schemas in operations.
fn check_schemas(
  spec: OpenApiSpec(Resolved),
  index: LocationIndex,
) -> List(Diagnostic) {
  let component_errors = case spec.components {
    None -> []
    Some(components) ->
      dict.to_list(components.schemas)
      |> list.flat_map(fn(entry) {
        let #(name, schema_ref) = entry
        check_schema_ref("components.schemas." <> name, schema_ref, index)
      })
  }
  let inline_errors = check_inline_schemas(spec, index)
  list.append(component_errors, inline_errors)
}

/// Check inline schemas within operations (request bodies, responses, parameters).
fn check_inline_schemas(
  spec: OpenApiSpec(Resolved),
  index: LocationIndex,
) -> List(Diagnostic) {
  dict.to_list(spec.paths)
  |> list.flat_map(fn(path_entry) {
    let #(path, ref_or) = path_entry
    case ref_or {
      Value(path_item) ->
        check_path_item_schemas("paths." <> path, path_item, index)
      _ -> []
    }
  })
}

fn check_path_item_schemas(
  base_path: String,
  pi: openapi.PathItem(Resolved),
  index: LocationIndex,
) -> List(Diagnostic) {
  operations.path_item_operations(pi)
  |> list.flat_map(fn(entry) {
    let #(method, op) = entry
    check_operation_schemas(
      base_path <> "." <> spec.method_to_lower(method),
      op,
      index,
    )
  })
}

fn check_operation_schemas(
  base_path: String,
  operation: openapi.Operation(Resolved),
  index: LocationIndex,
) -> List(Diagnostic) {
  let body_errors = case operation.request_body {
    Some(Value(body)) ->
      check_content_schemas(base_path <> ".requestBody", body.content, index)
    Some(Ref(_)) | None -> []
  }
  let response_errors = {
    use #(code, ref_or) <- list.flat_map(dict.to_list(operation.responses))
    case ref_or {
      Value(response) ->
        check_content_schemas(
          base_path <> ".responses." <> http.status_code_to_string(code),
          response.content,
          index,
        )
      Ref(_) -> []
    }
  }
  list.append(body_errors, response_errors)
}

fn check_content_schemas(
  base_path: String,
  content: Dict(String, MediaType),
  index: LocationIndex,
) -> List(Diagnostic) {
  use #(name, media_type) <- list.flat_map(dict.to_list(content))
  case media_type.schema {
    Some(schema_ref) ->
      check_schema_ref(
        base_path <> ".content." <> name <> ".schema",
        schema_ref,
        index,
      )
    None -> []
  }
}

/// Check a SchemaRef recursively for unsupported keywords.
fn check_schema_ref(
  path: String,
  ref: SchemaRef,
  index: LocationIndex,
) -> List(Diagnostic) {
  case ref {
    Reference(..) -> []
    Inline(schema_obj) -> check_schema(path, schema_obj, index)
  }
}

/// Check a single schema and recurse into children.
fn check_schema(
  path: String,
  schema_obj: SchemaObject,
  index: LocationIndex,
) -> List(Diagnostic) {
  let check_member = fn(name, schema_ref) {
    check_schema_ref(path <> "." <> name, schema_ref, index)
  }
  let child_errors = case schema_obj {
    ObjectSchema(properties:, additional_properties:, ..) ->
      list.append(
        list.flat_map(dict.to_list(properties), fn(property) {
          check_member("properties." <> property.0, property.1)
        }),
        case additional_properties {
          Typed(schema_ref) -> check_member("additionalProperties", schema_ref)
          Forbidden | Untyped | Unspecified -> []
        },
      )
    ArraySchema(items:, ..) -> check_member("items", items)
    AllOfSchema(schemas:, ..) ->
      list.flat_map(schemas, check_member("allOf", _))
    OneOfSchema(schemas:, ..) ->
      list.flat_map(schemas, check_member("oneOf", _))
    AnyOfSchema(schemas:, ..) ->
      list.flat_map(schemas, check_member("anyOf", _))
    StringSchema(..)
    | IntegerSchema(..)
    | NumberSchema(..)
    | BooleanSchema(..) -> []
  }

  list.append(
    check_keywords(
      path,
      schema.get_metadata(schema_obj).unsupported_keywords,
      index,
    ),
    child_errors,
  )
}

/// Report the unsupported keywords the parser recorded on a schema. The
/// location is the first keyword's own YAML path (e.g. `...WithDefs.$defs`)
/// when the index has it, because pointing at the keyword is more useful in
/// editors than the surrounding schema header.
fn check_keywords(
  path: String,
  keywords: List(String),
  index: LocationIndex,
) -> List(Diagnostic) {
  case keywords {
    [] -> []
    [first, ..] -> {
      let notes =
        list.filter_map(keywords, fn(keyword) {
          list.find(capability.registry(), fn(entry) { entry.name == keyword })
          |> result.map(fn(entry) { entry.note })
        })
      [
        diagnostic.capability(
          severity: SeverityError,
          target: TargetBoth,
          path: path,
          detail: "Unsupported JSON Schema keyword '"
            <> string.join(keywords, "', '")
            <> "' found. Remove or model differently. See: "
            <> string.join(notes, "; "),
          hint: Some(
            "Remove the keyword or restructure the schema using supported constructs.",
          ),
          loc: location_index.lookup_with_ancestor(index, path <> "." <> first),
        ),
      ]
    }
  }
}

/// Reject `UnsupportedScheme` entries: OAS 3.1 `mutualTLS` from the
/// parser, or any type in a hand-built spec.
fn check_security_schemes(
  spec: OpenApiSpec(Resolved),
  index: LocationIndex,
) -> List(Diagnostic) {
  case spec.components {
    None -> []
    Some(components) ->
      dict.to_list(components.security_schemes)
      |> list.filter_map(fn(entry) {
        let #(name, ref_or) = entry
        case ref_or {
          Value(openapi.UnsupportedScheme(scheme_type:)) -> {
            let path = "components.securitySchemes." <> name
            Ok(diagnostic.capability(
              severity: SeverityError,
              target: TargetBoth,
              path: path,
              detail: "Unsupported security scheme type: '"
                <> scheme_type
                <> "'. Supported types: apiKey, http, oauth2, openIdConnect.",
              hint: Some(
                "Use apiKey, http (bearer), oauth2, or openIdConnect instead.",
              ),
              loc: location_index.lookup_with_ancestor(index, path),
            ))
          }
          _ -> Error(Nil)
        }
      })
  }
}

/// Render a `paths.<url>.<method>` YAML pointer for the AnalyzedOperation
/// the LocationIndex was built from. The index keys URLs verbatim
/// (matching yamerl's literal YAML key text) so no `~1` escaping is
/// needed; method names are folded to lowercase to match the YAML
/// document.
fn operation_yaml_prefix(url: String, method: Method) -> String {
  "paths." <> url <> "." <> spec.method_to_lower(method)
}

/// Translate a capability-check `op_id`-rooted path into a YAML pointer
/// the LocationIndex understands. Unmatched paths (e.g. `webhooks`,
/// `components.*`) pass through unchanged.
fn capability_path_to_yaml(
  path: String,
  operations: List(context.AnalyzedOperation),
) -> String {
  case string.split(path, ".") {
    [first, ..rest] ->
      case
        list.find_map(operations, fn(op) {
          let context.AnalyzedOperation(op_id, _, url, method) = op
          case op_id == first {
            True -> Ok(operation_yaml_prefix(url, method))
            False -> Error(Nil)
          }
        })
      {
        Ok(prefix) ->
          case rest {
            [] -> prefix
            _ -> prefix <> "." <> string.join(rest, ".")
          }
        // nolint: thrown_away_error -- non-op_id paths (e.g. `webhooks`, `components.*`) pass through unchanged; there is no error to propagate here.
        Error(_) -> path
      }
    [] -> path
  }
}

/// Resolve a SourceLoc for a capability-check diagnostic path by
/// translating to a YAML pointer (op_id → paths.<url>.<method>) and
/// falling back to the closest known ancestor when the exact path
/// isn't in the index.
fn lookup_loc(ctx: Context, index: LocationIndex, path: String) -> SourceLoc {
  let yaml_path = capability_path_to_yaml(path, context.operations(ctx))
  location_index.lookup_with_ancestor(index, yaml_path)
}

/// Check for parsed-but-unused AST features, emitting warnings.
/// This is the single source of truth for "parsed but not generated" diagnostics.
/// Requires Context because some checks iterate over resolved operations.
pub fn check_preserved(ctx: Context, index: LocationIndex) -> List(Diagnostic) {
  let spec = context.spec(ctx)
  let operations = context.operations(ctx)
  let warn_when = fn(condition, path, detail, hint) {
    case condition {
      True -> [
        preserved_warning(
          TargetBoth,
          path,
          detail,
          hint,
          location_index.lookup_with_ancestor(index, path),
        ),
      ]
      False -> []
    }
  }
  let component_warnings = case spec.components {
    None -> []
    Some(components) ->
      list.flatten([
        // Component headers `$ref`'d from a response.headers entry
        // reach the wire through the generated router. Standalone
        // component header definitions that aren't referenced by
        // any response are still dropped on the floor.
        warn_when(
          !dict.is_empty(components.headers),
          "components.headers",
          "Component headers are wired into generated code only when referenced from a response.headers entry; standalone definitions are not surfaced.",
          "If a component header should reach a client, reference it from the relevant response.headers entry.",
        ),
        warn_when(
          !dict.is_empty(components.examples),
          "components.examples",
          "Component examples are parsed but not used by code generation.",
          "Component examples will not appear in generated code. Include examples in descriptions instead.",
        ),
        warn_when(
          !dict.is_empty(components.links),
          "components.links",
          "Component links are parsed but not used by code generation.",
          "Component links will not appear in generated code. No action needed.",
        ),
        warn_when(
          !dict.is_empty(components.callbacks),
          "components.callbacks",
          "Component callbacks are parsed and preserved but not used by code generation.",
          "Callback endpoints will not appear in generated code. No action needed unless you expected handler stubs for them.",
        ),
      ])
  }
  list.flatten([
    warn_when(
      !dict.is_empty(spec.webhooks),
      "webhooks",
      "Webhooks are parsed but not used by code generation.",
      "Webhooks will not appear in generated code. No action needed unless you expected them.",
    ),
    list.flat_map(operations, preserved_in_responses(_, ctx, index)),
    list.flat_map(operations, preserved_in_request_body(_, ctx, index)),
    warn_when(
      option.is_some(spec.external_docs),
      "externalDocs",
      "External docs are parsed but not used by code generation.",
      "External docs will not appear in generated code. Include documentation in descriptions instead.",
    ),
    warn_when(
      spec.tags != [],
      "tags",
      "Top-level tags are parsed but not used by code generation.",
      "Tags will not appear in generated code. No action needed.",
    ),
    component_warnings,
    list.flat_map(operations, preserved_callbacks(_, ctx, index)),
  ])
}

fn preserved_warning(
  target: Target,
  path: String,
  detail: String,
  hint: String,
  loc: SourceLoc,
) -> Diagnostic {
  diagnostic.capability(
    severity: SeverityWarning,
    target:,
    path:,
    detail:,
    hint: Some(hint),
    loc:,
  )
}

fn preserved_in_responses(
  operation: context.AnalyzedOperation,
  ctx: Context,
  index: LocationIndex,
) -> List(Diagnostic) {
  let context.AnalyzedOperation(op_id, operation, _path, _method) = operation
  use #(status_code, ref_or) <- list.flat_map(dict.to_list(operation.responses))
  case ref_or {
    Ref(_) -> []
    Value(response) -> {
      let base_path =
        op_id <> ".responses." <> http.status_code_to_string(status_code)
      let multi_content_warnings = case
        context.config(ctx).mode,
        dict.size(response.content) > 1
      {
        config.Server, True | config.Both, True -> {
          let path = base_path <> ".content"
          [
            preserved_warning(
              TargetServer,
              path,
              "Multiple response content types are not fully supported for server code generation. Generated server responses lose the content-type header.",
              "Use a single content type per response for full server code generation support.",
              lookup_loc(ctx, index, path),
            ),
          ]
        }
        config.Server, False | config.Both, False | config.Client, _ -> []
      }
      let link_warnings = case dict.is_empty(response.links) {
        True -> []
        False -> {
          let path = base_path <> ".links"
          [
            preserved_warning(
              TargetBoth,
              path,
              "Response links are parsed but not used by code generation.",
              "Response links will not appear in generated code. No action needed.",
              lookup_loc(ctx, index, path),
            ),
          ]
        }
      }
      list.flatten([
        multi_content_warnings,
        link_warnings,
        preserved_encodings(
          base_path,
          response.content,
          "MediaType encoding is parsed but not used by code generation.",
          "Encoding settings will not affect generated code. No action needed.",
          ctx,
          index,
        ),
      ])
    }
  }
}

fn preserved_in_request_body(
  operation: context.AnalyzedOperation,
  ctx: Context,
  index: LocationIndex,
) -> List(Diagnostic) {
  let context.AnalyzedOperation(op_id, operation, _path, _method) = operation
  case operation.request_body {
    Some(Value(body)) ->
      preserved_encodings(
        op_id <> ".requestBody",
        body.content,
        "Request-body encoding is parsed but not used by code generation.",
        "Encoding settings (contentType, style, explode) will not affect generated code. No action needed.",
        ctx,
        index,
      )
    Some(Ref(_)) | None -> []
  }
}

/// Warn about every media type under `base_path` that has an `encoding`.
fn preserved_encodings(
  base_path: String,
  content: Dict(String, MediaType),
  detail: String,
  hint: String,
  ctx: Context,
  index: LocationIndex,
) -> List(Diagnostic) {
  use #(name, media_type) <- list.filter_map(dict.to_list(content))
  case dict.is_empty(media_type.encoding) {
    True -> Error(Nil)
    False -> {
      let path = base_path <> ".content." <> name <> ".encoding"
      let loc = lookup_loc(ctx, index, path)
      Ok(preserved_warning(TargetBoth, path, detail, hint, loc))
    }
  }
}

fn preserved_callbacks(
  operation: context.AnalyzedOperation,
  ctx: Context,
  index: LocationIndex,
) -> List(Diagnostic) {
  let context.AnalyzedOperation(op_id, operation, _path, _method) = operation
  case dict.is_empty(operation.callbacks) {
    True -> []
    False -> {
      let path = op_id <> ".callbacks"
      [
        preserved_warning(
          TargetBoth,
          path,
          "Operation-level callbacks are parsed and preserved but not used by code generation.",
          "The callback endpoints listed here will not appear in generated server/client code. No action needed unless you expected handler stubs.",
          lookup_loc(ctx, index, path),
        ),
      ]
    }
  }
}
