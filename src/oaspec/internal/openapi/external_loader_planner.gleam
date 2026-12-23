//// Pure planning helpers for the external `$ref` loader. This module
//// contains every decision the loader makes that does not require
//// filesystem IO: ref-string parsing, schema lookups inside a parsed
//// external document, alias resolution, and collision diagnostics.
////
//// The companion `external_loader` module orchestrates the IO side
//// (calling the `parse_file` callback) and delegates each pure decision
//// here. Splitting these responsibilities lets every diagnostic — local
//// collision, cross-file collision, missing component, alias chain,
//// chained external ref — be unit tested without staging fixture files
//// on disk.

import filepath
import gleam/bool
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import oaspec/internal/openapi/diagnostic
import oaspec/openapi.{
  type Components, type Diagnostic, type OpenApiSpec, type Parameter,
  type PathItem, type RequestBody, type Response, type SchemaRef,
  type Unresolved, Inline, Reference,
}

/// Names in the current spec that are *not themselves* external refs.
/// These are the schemas the external loader must not silently overwrite.
pub fn local_schema_names(entries: List(#(String, SchemaRef))) -> List(String) {
  list.filter_map(entries, fn(entry) {
    case extract_external_ref(entry.1) {
      Some(_) -> Error(Nil)
      None -> Ok(entry.0)
    }
  })
}

/// Detect external refs like `./other.yaml#/components/parameters/Foo`.
/// Returns Some(#(file_path, component_prefix, name)) or None.
/// Supported prefixes: parameters, requestBodies, responses, pathItems.
pub fn extract_external_component_ref(
  ref_str: String,
) -> Option(#(String, String, String)) {
  use <- bool.guard(!is_relative_ref(ref_str), None)
  case string.split_once(ref_str, "#") {
    Ok(#(file_path, fragment)) ->
      try_component_prefix(file_path, fragment, [
        "/components/parameters/",
        "/components/requestBodies/",
        "/components/responses/",
        "/components/pathItems/",
      ])
    _ -> None
  }
}

/// Try each component prefix against a fragment, returning the first match.
fn try_component_prefix(
  file_path: String,
  fragment: String,
  prefixes: List(String),
) -> Option(#(String, String, String)) {
  case prefixes {
    [] -> None
    [prefix, ..rest] ->
      case string.starts_with(fragment, prefix) {
        True ->
          component_name(fragment, prefix)
          |> option.map(fn(name) { #(file_path, prefix, name) })
        False -> try_component_prefix(file_path, fragment, rest)
      }
  }
}

/// The component name after `prefix`, or None when `ref` does not start with
/// it, names nothing or points below the component.
fn component_name(ref: String, prefix: String) -> Option(String) {
  use <- bool.guard(!string.starts_with(ref, prefix), None)
  case string.replace(ref, prefix, "") {
    "" -> None
    name -> bool.guard(string.contains(name, "/"), None, fn() { Some(name) })
  }
}

fn is_relative_ref(ref: String) -> Bool {
  string.starts_with(ref, "./") || string.starts_with(ref, "../")
}

/// Look up a parameter by name in an external file's components.
pub fn find_external_parameter(
  loaded: OpenApiSpec(Unresolved),
  name: String,
  source_path: String,
) -> Result(Parameter(Unresolved), Diagnostic) {
  use components <- find_external_component(
    loaded,
    name,
    source_path,
    section: "parameters",
    kind: "parameter",
  )
  components.parameters
}

/// Look up a request body by name in an external file's components.
pub fn find_external_request_body(
  loaded: OpenApiSpec(Unresolved),
  name: String,
  source_path: String,
) -> Result(RequestBody(Unresolved), Diagnostic) {
  use components <- find_external_component(
    loaded,
    name,
    source_path,
    section: "requestBodies",
    kind: "request body",
  )
  components.request_bodies
}

/// Look up a response by name in an external file's components.
pub fn find_external_response(
  loaded: OpenApiSpec(Unresolved),
  name: String,
  source_path: String,
) -> Result(Response(Unresolved), Diagnostic) {
  use components <- find_external_component(
    loaded,
    name,
    source_path,
    section: "responses",
    kind: "response",
  )
  components.responses
}

/// Look up a path item by name in an external file's components.
pub fn find_external_path_item(
  loaded: OpenApiSpec(Unresolved),
  name: String,
  source_path: String,
) -> Result(PathItem(Unresolved), Diagnostic) {
  use components <- find_external_component(
    loaded,
    name,
    source_path,
    section: "pathItems",
    kind: "path item",
  )
  components.path_items
}

/// Look up `name` in the `components.<section>` map that `entries` picks
/// out of an external file. A missing components block, a missing entry and
/// an entry that is itself a `$ref` are each reported as an error.
fn find_external_component(
  loaded: OpenApiSpec(Unresolved),
  name: String,
  source_path: String,
  section section: String,
  kind kind: String,
  entries entries: fn(openapi.Components(Unresolved)) ->
    dict.Dict(String, openapi.RefOr(a)),
) -> Result(a, Diagnostic) {
  let error = fn(detail, hint) { Error(blocked(source_path, detail, hint)) }
  case loaded.components {
    Some(components) ->
      case dict.get(entries(components), name) {
        Ok(openapi.Value(value)) -> Ok(value)
        Ok(openapi.Ref(_)) ->
          error(
            "External "
              <> kind
              <> " '"
              <> name
              <> "' in '"
              <> source_path
              <> "' is itself a $ref; chained external refs are not supported.",
            "Inline the "
              <> kind
              <> " in the external file or flatten the ref chain.",
          )
        Error(Nil) ->
          error(
            "External file '"
              <> source_path
              <> "' has no components."
              <> section
              <> "."
              <> name,
            "Verify the ref path and that the referenced file defines the "
              <> kind
              <> ".",
          )
      }
    None ->
      error(
        "External file '" <> source_path <> "' has no components block.",
        "Add a components." <> section <> " section to the referenced file.",
      )
  }
}

/// Reject a nested property ref whose fragment name collides with a schema
/// that was authored inline in the main spec. Without this guard the nested
/// import would silently rebind to the local schema — even if its shape is
/// unrelated — because the merged dict already holds that slot.
pub fn check_nested_local_collision(
  fragment_name: String,
  source_path: String,
  original_local_names: List(String),
) -> Result(Nil, Diagnostic) {
  check_name_is_free(
    "Nested property $ref",
    fragment_name,
    source_path,
    original_local_names,
  )
}

fn check_name_is_free(
  importer: String,
  fragment_name: String,
  source_path: String,
  original_local_names: List(String),
) -> Result(Nil, Diagnostic) {
  use <- bool.guard(
    !list.contains(original_local_names, fragment_name),
    Ok(Nil),
  )
  Error(blocked(
    source_path,
    importer
      <> " imports schema '"
      <> fragment_name
      <> "' from '"
      <> source_path
      <> "', but a local schema with the same name is already defined.",
    "Rename one of the colliding schemas, or point the external ref at a file whose fragment name is unique.",
  ))
}

/// Same shape as `check_cross_file_collision` but reads from the
/// `imports: Dict(fragment_name, #(source_path, target_schema))` dict used
/// by the nested-property phase.
pub fn check_nested_cross_file_collision(
  fragment_name: String,
  resolved_path: String,
  imports: dict.Dict(String, #(String, SchemaRef)),
) -> Result(Nil, Diagnostic) {
  case dict.get(imports, fragment_name) {
    Ok(#(previous_path, _)) ->
      check_same_source(
        "Nested property $ref",
        fragment_name,
        resolved_path,
        previous_path,
      )
    Error(Nil) -> Ok(Nil)
  }
}

fn check_same_source(
  importer: String,
  fragment_name: String,
  resolved_path: String,
  previous_path: String,
) -> Result(Nil, Diagnostic) {
  use <- bool.guard(previous_path == resolved_path, Ok(Nil))
  Error(blocked(
    resolved_path,
    importer
      <> " imports schema '"
      <> fragment_name
      <> "' from '"
      <> resolved_path
      <> "', but the same name was already imported from '"
      <> previous_path
      <> "'.",
    "Rename one of the schemas in the source files so imports do not collide.",
  ))
}

/// Reject an external ref whose fragment name would collide with a schema
/// already defined locally in the same spec. The case where the entry name
/// equals the fragment name (`Widget: $ref: './other.yaml#/.../Widget'`) is
/// intentionally allowed — we treat it as the user asking for that slot to
/// hold the imported schema.
pub fn check_local_collision(
  entry_name: String,
  fragment_name: String,
  source_path: String,
  original_local_names: List(String),
) -> Result(Nil, Diagnostic) {
  use <- bool.guard(entry_name == fragment_name, Ok(Nil))
  check_name_is_free(
    "External $ref",
    fragment_name,
    source_path,
    original_local_names,
  )
}

/// Reject two external refs that both pull the same fragment name from
/// different source files. Re-importing the same name from the same path is
/// allowed (idempotent) to keep error messages narrow.
pub fn check_cross_file_collision(
  fragment_name: String,
  resolved_path: String,
  imported: dict.Dict(String, String),
) -> Result(Nil, Diagnostic) {
  case dict.get(imported, fragment_name) {
    Ok(previous_path) ->
      check_same_source(
        "External $ref",
        fragment_name,
        resolved_path,
        previous_path,
      )
    Error(Nil) -> Ok(Nil)
  }
}

/// Detect a `./...#/components/schemas/Name` or `../...#/components/schemas/Name`
/// ref. Returns `Some(#(file_path, schema_name))` when it matches, `None`
/// otherwise.
pub fn extract_external_ref(
  schema_ref: SchemaRef,
) -> Option(#(String, String)) {
  case schema_ref {
    Reference(ref:, ..) -> {
      use <- bool.guard(!is_relative_ref(ref), None)
      case string.split_once(ref, "#") {
        Ok(#(file_path, fragment)) ->
          component_name(fragment, "/components/schemas/")
          |> option.map(fn(name) { #(file_path, name) })
        Error(Nil) -> None
      }
    }
    Inline(_) -> None
  }
}

/// Look up a schema by name in an external file. Returns the inline schema
/// (resolving one level of local aliasing) or surfaces a diagnostic if the
/// file lacks `components`, the schema is missing, or the alias chain is
/// not single-hop / cross-file.
pub fn find_external_schema(
  loaded: OpenApiSpec(Unresolved),
  name: String,
  source_path: String,
) -> Result(SchemaRef, Diagnostic) {
  case loaded.components {
    Some(components) -> find_schema_follow_alias(components, name, source_path)
    None ->
      Error(blocked(
        source_path,
        "External file '" <> source_path <> "' has no components block.",
        "Add a components.schemas section to the referenced file or inline the schema.",
      ))
  }
}

/// Look up `name` in the external file's `components.schemas`. If the
/// value is inline, return it directly. If it is a local alias
/// (`#/components/schemas/Other`) pointing at another schema *in the
/// same file*, follow the alias one level. Cross-file chained refs and
/// longer alias chains still surface a diagnostic.
fn find_schema_follow_alias(
  components: Components(Unresolved),
  name: String,
  source_path: String,
) -> Result(SchemaRef, Diagnostic) {
  let external_schema = "External schema '" <> name <> "' in '" <> source_path
  case dict.get(components.schemas, name) {
    Ok(Inline(_) as schema) -> Ok(schema)
    Ok(Reference(ref:, ..)) ->
      case component_name(ref, "#/components/schemas/") {
        Some(aliased) ->
          case dict.get(components.schemas, aliased) {
            Ok(Inline(_) as schema) -> Ok(schema)
            Ok(Reference(..)) | Error(Nil) ->
              Error(blocked(
                source_path,
                external_schema
                  <> "' aliases '"
                  <> aliased
                  <> "', but the target is itself a $ref or missing; only a single level of aliasing inside the same file is supported.",
                "Flatten the alias chain in the external file so the target resolves to an inline schema.",
              ))
          }
        None ->
          Error(blocked(
            source_path,
            external_schema
              <> "' is itself a $ref pointing outside this file; chained external refs are not supported yet.",
            "Inline the external schema or flatten the ref to live inside the same file.",
          ))
      }
    Error(Nil) ->
      Error(blocked(
        source_path,
        "External file '"
          <> source_path
          <> "' has no components.schemas."
          <> name,
        "Verify the ref path and that the referenced file defines the schema.",
      ))
  }
}

/// The diagnostic for an external ref that cannot be imported.
fn blocked(source_path: String, detail: String, hint: String) -> Diagnostic {
  diagnostic.validation_error_both(path: source_path, detail:, hint: Some(hint))
}

/// Helper used by `parser.parse_file` to compute a spec's base directory.
/// Empty-string (current working directory) is returned when the filepath
/// module can't extract a parent — callers can then pass `Some("")` which
/// resolves relative refs against CWD.
pub fn base_dir_of(path: String) -> Option(String) {
  case filepath.directory_name(path) {
    "" -> Some(".")
    dir -> Some(dir)
  }
}
