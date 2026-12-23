import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/regexp
import gleam/result
import gleam/string
import oaspec/internal/openapi/diagnostic
import oaspec/internal/openapi/external_loader
import oaspec/internal/openapi/external_loader_planner
import oaspec/internal/openapi/location_index.{type LocationIndex}
import oaspec/internal/openapi/normalize
import oaspec/internal/openapi/operations
import oaspec/internal/openapi/parser_schema
import oaspec/internal/openapi/parser_value
import oaspec/internal/openapi/parser_yay_error
import oaspec/internal/openapi/ref_validation
import oaspec/internal/openapi/resolve
import oaspec/internal/progress.{type Reporter}
import oaspec/internal/util/http
import oaspec/internal/util/string_extra
import oaspec/openapi.{
  type Callback, type Components, type Contact, type Diagnostic, type Encoding,
  type ExternalDoc, type Header, type Info, type License, type Link,
  type MediaType, type OpenApiSpec, type Operation, type Parameter,
  type ParameterIn, type PathItem, type RefOr, type RequestBody, type Resolved,
  type Response, type SchemaRef, type SecurityRequirement, type Server,
  type ServerVariable, type Tag, type Unresolved, Callback, Components, Contact,
  Encoding, ExternalDoc, Header, Info, License, Link, MediaType, NoSourceLoc,
  OpenApiSpec, Operation, Parameter, PathItem, Ref, RequestBody, Response,
  SecurityRequirement, Server, ServerVariable, SourceLoc, Tag, Value,
}
import simplifile
import yay

/// Parse an OpenAPI spec from a file path.
/// Supports both YAML (.yaml, .yml) and JSON (.json) files. Every file read
/// (the root document and each external `$ref` target) is held to
/// `max_input_bytes`.
/// After parsing, resolves relative-file `$ref` values across schemas,
/// parameters, request bodies, responses, and path items — including
/// nested object/array properties and composition branches — by loading
/// the referenced files from disk and merging their definitions into the
/// main spec. Cyclic external ref graphs (`A.yaml → B.yaml → A.yaml`)
/// fail fast with a dedicated diagnostic. HTTP/HTTPS URLs are not
/// followed.
pub fn parse_file(path: String) -> Result(OpenApiSpec(Unresolved), Diagnostic) {
  parse_file_internal(path, [], progress.noop())
  |> result.map(fn(pair) { pair.0 })
}

/// Combined `parse_file` entry point that accepts a `Reporter` and
/// also returns the top-level YAML `LocationIndex`.
/// The CLI uses this so capability-check diagnostics surface
/// `path:line:column:` and progress lines on big specs at the same
/// time. Library callers that don't need progress should pass
/// `progress.noop()`; callers that don't need locations can discard
/// the second tuple element.
pub fn parse_file_with_progress_and_locations(
  path: String,
  reporter: Reporter,
) -> Result(#(OpenApiSpec(Unresolved), LocationIndex), Diagnostic) {
  parse_file_internal(path, [], reporter)
}

/// Internal parse entry that threads the `visited` stack through every
/// external-ref recursion so `A.yaml -> B.yaml -> A.yaml` cycles fail
/// fast with a dedicated diagnostic instead of spinning forever.
///
/// Returns both the parsed spec and the YAML `LocationIndex` built from
/// the file's content. Recursive external-ref resolution discards
/// nested files' indices — only the top-level file's index is surfaced
/// (capability-check needs *one* canonical index, and external refs
/// land back at their `$ref` site in the main file anyway).
fn parse_file_internal(
  path: String,
  visited: List(String),
  reporter: Reporter,
) -> Result(#(OpenApiSpec(Unresolved), LocationIndex), Diagnostic) {
  let canonical = canonicalize_ref_path(path)
  use <- bool.guard(
    list.contains(visited, canonical),
    Error(cyclic_external_ref_diagnostic(canonical, visited)),
  )

  let #(elapsed, read_result) = progress.timed(fn() { simplifile.read(path) })
  use content <- result.try(
    read_result
    |> result.map_error(fn(err) {
      diagnostic.file_error(
        detail: "Cannot read file: "
        <> path
        <> " ("
        <> simplifile.describe_error(err)
        <> ")",
      )
    }),
  )
  use _ <- result.try(enforce_input_byte_limit(content))
  progress.report(
    reporter,
    "read "
      <> path
      <> " ("
      <> format_size(string.byte_size(content))
      <> ", took "
      <> progress.format_ms(elapsed)
      <> ")",
  )

  let is_json = looks_like_json_path(path)
  let #(elapsed, parsed) =
    progress.timed(fn() {
      case is_json {
        True -> parse_json_string_with_locations(content)
        False -> parse_string_with_locations(content)
      }
    })
  progress.report(reporter, case is_json {
    True ->
      "parse JSON document via OTP json (took "
      <> progress.format_ms(elapsed)
      <> ")"
    False ->
      "parse YAML document via yamerl (took "
      <> progress.format_ms(elapsed)
      <> ")"
  })
  use #(spec, index) <- result.try(parsed)
  let new_visited = [canonical, ..visited]
  let #(elapsed, resolved) =
    progress.timed(fn() {
      external_loader.resolve_external_component_refs(
        spec,
        external_loader_planner.base_dir_of(path),
        fn(sub_path) {
          parse_file_internal(sub_path, new_visited, reporter)
          |> result.map(fn(pair) { pair.0 })
        },
      )
    })
  progress.report(
    reporter,
    "resolve relative-file $ref components (took "
      <> progress.format_ms(elapsed)
      <> ")",
  )
  resolved
  |> result.map(fn(s) { #(s, index) })
}

fn format_size(bytes: Int) -> String {
  case bytes < 1024 {
    True -> int.to_string(bytes) <> " B"
    False ->
      case bytes < 1024 * 1024 {
        True -> int.to_string(bytes / 1024) <> " KiB"
        False -> int.to_string(bytes / { 1024 * 1024 }) <> " MiB"
      }
  }
}

/// Normalize a path string for cycle detection. This is not a full
/// canonicalization (no symlink resolution, no realpath call); it just
/// collapses the `./` and duplicate-slash noise that `filepath.join`
/// can leave behind so the same file reached via two equivalent
/// relative paths compares equal.
fn canonicalize_ref_path(path: String) -> String {
  let segments =
    path
    |> string.split("/")
    |> list.filter(fn(seg) { seg != "" && seg != "." })
  case string.starts_with(path, "/") {
    True -> "/" <> string.join(segments, "/")
    False -> string.join(segments, "/")
  }
}

fn cyclic_external_ref_diagnostic(
  current: String,
  visited: List(String),
) -> Diagnostic {
  let chain = list.reverse([current, ..visited])
  diagnostic.invalid_value(
    path: "external_ref",
    detail: "Cyclic external $ref graph detected: "
      <> string.join(chain, " -> ")
      <> ". oaspec requires external ref graphs to be acyclic.",
    loc: NoSourceLoc,
  )
}

/// Parse a YAML document and build the `LocationIndex` of its nodes.
///
/// yamerl applies YAML 1.1 implicit-type rules (`Yes` is a bool, `1.10` a
/// float), and it is too slow on large documents: it effectively hangs on
/// the ~12 MB GitHub REST OpenAPI. JSON goes through
/// `parse_json_string_with_locations`, which has neither problem.
fn parse_string_with_locations(
  content: String,
) -> Result(#(OpenApiSpec(Unresolved), LocationIndex), Diagnostic) {
  use #(root, index) <- result.try(parse_to_node(content))
  use spec <- result.map(parse_root(root, index))
  #(spec, index)
}

/// Normalise OAS 3.1 patterns, resolve component aliases and check that
/// every schema `$ref` resolves. Returns the first diagnostic on failure.
pub fn resolve_spec(
  spec: OpenApiSpec(Unresolved),
) -> Result(OpenApiSpec(Resolved), Diagnostic) {
  use resolved <- result.try(
    normalize.normalize(spec)
    |> resolve.resolve
    |> result.map_error(first_diagnostic),
  )
  ref_validation.validate_schema_refs(resolved)
  |> result.replace(resolved)
  |> result.map_error(first_diagnostic)
}

/// Resolve and ref validation report every problem; callers of
/// `resolve_spec` get the first one.
fn first_diagnostic(errors: List(Diagnostic)) -> Diagnostic {
  case errors {
    [first, ..] -> first
    [] ->
      diagnostic.invalid_value(
        path: "",
        detail: "Reference validation failed without a diagnostic — this is a bug, please report it.",
        loc: NoSourceLoc,
      )
  }
}

/// 16 MiB. Stripe's full OpenAPI is ~6 MB and GitHub's REST API is ~12 MB,
/// so both clear it with headroom.
const max_input_bytes = 16_777_216

/// The cap is checked before any parser work begins, so an oversized
/// input is refused rather than handed to yamerl / `json:decode/3`, both of
/// which allocate a tree proportional to the input.
fn enforce_input_byte_limit(content: String) -> Result(Nil, Diagnostic) {
  let actual = string.byte_size(content)
  use <- bool.guard(actual <= max_input_bytes, Ok(Nil))
  Error(diagnostic.parse_limit_exceeded(
    limit: "max_input_bytes",
    configured: max_input_bytes,
    actual:,
  ))
}

/// Parse a JSON document using OTP's native JSON decoder instead of
/// yamerl. Roughly two orders of magnitude faster on large specs because
/// the YAML pre-processing and constructor passes are skipped.
///
/// OTP's `json:decode/3` does not expose token positions, so the returned
/// `LocationIndex` is always empty and diagnostics carry `NoSourceLoc`.
fn parse_json_string_with_locations(
  content: String,
) -> Result(#(OpenApiSpec(Unresolved), LocationIndex), Diagnostic) {
  let index = location_index.empty()
  use root <- result.try(decode_json_to_node(content))
  use spec <- result.map(parse_root(root, index))
  #(spec, index)
}

/// Parse a document from a string and build the `LocationIndex` of its
/// nodes. Content larger than `max_input_bytes` is refused before parsing.
///
/// Content whose first non-whitespace byte is `{` or `[` goes to the JSON
/// parser, anything else to the YAML parser.
///
/// This step is structural only: it does not verify that every `$ref`
/// points at an existing component. `resolve_spec` does.
pub fn parse_string_or_json_with_locations(
  content: String,
) -> Result(#(OpenApiSpec(Unresolved), LocationIndex), Diagnostic) {
  use _ <- result.try(enforce_input_byte_limit(content))
  case looks_like_json(content) {
    True -> parse_json_string_with_locations(content)
    False -> parse_string_with_locations(content)
  }
}

fn looks_like_json(content: String) -> Bool {
  case string.trim_start(content) {
    "{" <> _ -> True
    "[" <> _ -> True
    _ -> False
  }
}

/// Run yamerl on `content` and return the root node plus a
/// location index built from the same content. Both pieces are
/// consumed by `parse_root` to produce the OpenApiSpec.
@external(erlang, "oaspec_yaml_safe_ffi", "parse_string")
fn ffi_parse_yaml_safe(
  content: String,
) -> Result(List(yay.Document), yay.YamlError)

fn parse_to_node(
  content: String,
) -> Result(#(yay.Node, LocationIndex), Diagnostic) {
  // `oaspec_yaml_safe_ffi.parse_string` is a thin adapter over
  // `yay:parse_string/1` that normalises yay v2.0.x's raw
  // `{yaml_error, Msg, {Line, Col}}` FFI tuple into the Gleam
  // encoding `yay.YamlError` is documented to carry. Calling
  // `yay.parse_string` directly here would crash the BEAM with a
  // `case_clause` for any input that triggers the alias /
  // anchor resolution path — a one-line malformed
  // YAML payload can DoS a server-side spec validator. The
  // adapter is local to this module; the rest of the parser
  // keeps consuming the documented `yay.YamlError` surface.
  use documents <- result.try(
    ffi_parse_yaml_safe(content)
    |> result.map_error(fn(error) {
      case error {
        yay.ParsingError(msg:, loc:) ->
          diagnostic.yaml_error(
            detail: msg,
            loc: SourceLoc(line: loc.line, column: loc.column),
          )
        yay.UnexpectedParsingError ->
          diagnostic.yaml_error(
            detail: "Unexpected parsing error",
            loc: NoSourceLoc,
          )
      }
    }),
  )
  use root <- result.map(first_document_root(documents))
  #(root, location_index.build(content))
}

fn first_document_root(
  documents: List(yay.Document),
) -> Result(yay.Node, Diagnostic) {
  case documents {
    [first, ..] -> Ok(yay.document_root(first))
    [] ->
      Error(diagnostic.yaml_error(detail: "Empty document", loc: NoSourceLoc))
  }
}

@external(erlang, "oaspec_json_ffi", "parse_string")
fn ffi_parse_json(content: String) -> Result(List(yay.Document), yay.YamlError)

/// Decode a JSON string into a yay.Node via the OTP `json` module.
/// Wraps the FFI's `Result(List(Document), YamlError)` shape into a
/// `Diagnostic` so it lines up with `parse_to_node`'s contract.
fn decode_json_to_node(content: String) -> Result(yay.Node, Diagnostic) {
  ffi_parse_json(content)
  |> result.map_error(fn(error) {
    case error {
      yay.ParsingError(msg:, loc:) ->
        diagnostic.yaml_error(detail: msg, loc: case loc.line, loc.column {
          0, 0 -> NoSourceLoc
          _, _ -> SourceLoc(line: loc.line, column: loc.column)
        })
      yay.UnexpectedParsingError ->
        diagnostic.yaml_error(
          detail: "Unexpected JSON parsing error",
          loc: NoSourceLoc,
        )
    }
  })
  |> result.try(first_document_root)
}

fn looks_like_json_path(path: String) -> Bool {
  let lower = string.lowercase(path)
  string.ends_with(lower, ".json")
}

/// Parse the root OpenAPI object.
fn parse_root(
  node: yay.Node,
  index: LocationIndex,
) -> Result(OpenApiSpec(Unresolved), Diagnostic) {
  use openapi <- result.try(extract_openapi_field(node, index))

  use _ <- result.try(validate_openapi_version(
    openapi,
    location_index.lookup_field(index, "", "openapi"),
  ))

  use info <- result.try(parse_info(node, index))

  // OAS 3.0 marks `paths` as required at the document root; OAS 3.1
  // makes it optional (the spec may consist of `webhooks` /
  // `components` only). Enforce the 3.0 contract here so the
  // `validate` subcommand and downstream codegen do not silently
  // accept a 3.0 document with no operations. Run after `parse_info`
  // so a spec missing both reports the info-missing error first
  // (matches existing diagnostic priority).
  use _ <- result.try(case is_openapi_3_0(openapi) {
    True -> require_paths_present(node, index)
    False -> Ok(Nil)
  })

  // Components come before paths, so their errors are reported first. The
  // section is optional, but if present it must parse correctly.
  use components <- result.try(
    parser_value.try_optional(node, "components", parse_components(_, index)),
  )
  // OAS 3.0 §4.7.7.1: component map keys MUST match `^[a-zA-Z0-9._-]+$`.
  // Walking the parsed Components dicts is enough — invalid keys would
  // already be there. Validate-after-parse keeps the per-map parsers
  // unchanged and centralises the diagnostic.
  use _ <- result.try(case components {
    Some(c) -> validate_component_keys(c, index)
    None -> Ok(Nil)
  })
  // The Security Scheme `type` enum depends on the document version
  // (3.1 adds `mutualTLS`), and this is the only point that knows both
  // the version and each scheme's name. Runs after the key check so the
  // pointer is built from a name already known to be valid.
  use _ <- result.try(case components {
    Some(c) ->
      validate_security_scheme_types(
        c.security_schemes,
        is_openapi_3_0(openapi),
        index,
      )
    None -> Ok(Nil)
  })

  use paths <- result.try(parse_paths(node, index))
  // OAS 3.0 §4.7.10.1: operationId MUST be unique across all operations
  // in the API. Collect from every Value(PathItem) — Ref entries skipped
  // since the resolved operationId is not visible at parse time.
  use _ <- result.try(validate_unique_operation_ids(paths, index))
  // OAS 3.0 §4.7.12.1: every templated path variable MUST correspond to
  // a parameter included in the parameters list, and conversely every
  // `in: path` parameter MUST reference a variable that exists in the
  // path template. Path-level and operation-level parameters are merged
  // per operation before the cross-check.
  use _ <- result.try(validate_path_template_params(paths, index))
  // OAS 3.0 §4.7.9.1: templated paths with the same hierarchy but
  // different placeholder names are identical — `/users/{id}` and
  // `/users/{name}` collide on the same routing template. Reject the
  // collision so codegen does not emit two handlers for one route.
  use _ <- result.try(validate_unique_path_templates(paths, index))
  use servers <- result.try(parse_servers(node, index))
  use security <- result.try(parse_security_requirements(node, "", index))
  use webhooks <- result.try(parse_webhooks(node, index))
  let tags = parse_tags(node)
  let external_docs = parse_optional_external_docs(node)
  let json_schema_dialect =
    parser_value.optional_string(node, "jsonSchemaDialect")

  Ok(OpenApiSpec(
    openapi:,
    info:,
    paths:,
    components:,
    servers:,
    security:,
    webhooks:,
    tags:,
    external_docs:,
    json_schema_dialect:,
  ))
}

/// Reject spec files whose `openapi` field is not in the supported 3.0.x /
/// 3.1.x range. OpenAPI 3.x is what oaspec claims to generate from, so
/// accepting 2.0 or 4.0.0 would let users feed specs that are either
/// subtly or grossly incompatible with the generator.
fn validate_openapi_version(
  version: String,
  loc: openapi.SourceLoc,
) -> Result(Nil, Diagnostic) {
  use <- bool.guard(is_supported_openapi_version(version), Ok(Nil))
  Error(diagnostic.invalid_value(
    path: "openapi",
    detail: "Unsupported OpenAPI version: '"
      <> version
      <> "'. oaspec only supports OpenAPI 3.0.x and 3.1.x.",
    loc: loc,
  ))
}

fn is_supported_openapi_version(version: String) -> Bool {
  case string.split(version, ".") {
    // Three-segment form: major.minor.patch. The patch must be a
    // non-negative integer — `3.0.foo`, `3.0.-1`, and `3.0.0.1` must all
    // fail so the "exact accepted range" guarantee holds.
    ["3", "0", patch] | ["3", "1", patch] ->
      case int.parse(patch) {
        Ok(n) if n >= 0 -> True
        _ -> False
      }
    // Two-segment "3.0" / "3.1" is tolerated for authors who quote the
    // short form intentionally (`openapi: '3.0'`). An unquoted `3.0` is
    // a YAML float and is rejected before this check.
    ["3", "0"] | ["3", "1"] -> True
    _ -> False
  }
}

/// Extract the root `openapi` field. The OAS 3.0 / 3.1 schema requires
/// this field to be a string, and both parsers enforce that contract
/// uniformly. An unquoted `openapi: 3.0` is a YAML float and is
/// rejected, so version numbers must be quoted (`openapi: '3.0'`).
fn extract_openapi_field(
  node: yay.Node,
  index: LocationIndex,
) -> Result(String, Diagnostic) {
  parser_yay_error.require_string(node, "", "openapi", index)
}

/// Mirror of yay's private `node_type_name` for the diagnostic
/// detail line. Kept local because yay does not export the helper
/// and the alternative (re-pattern-matching at every call site) is
/// noisier than a four-line wrapper.
fn node_kind_name(node: yay.Node) -> String {
  case node {
    yay.NodeNil -> "nil"
    yay.NodeStr(_) -> "string"
    yay.NodeBool(_) -> "bool"
    yay.NodeInt(_) -> "int"
    yay.NodeFloat(_) -> "float"
    yay.NodeSeq(_) -> "list"
    yay.NodeMap(_) -> "map"
  }
}

/// Whether the validated version string belongs to the OAS 3.0.x
/// branch. Drives the rules that differ between 3.0 and 3.1: `paths` is
/// required at the root, and the Security Scheme `type` enum has no
/// `mutualTLS`. Accepts both `3.0.x` and the two-segment `3.0`.
fn is_openapi_3_0(version: String) -> Bool {
  case string.split(version, ".") {
    ["3", "0", _] | ["3", "0"] -> True
    _ -> False
  }
}

/// Verify the `paths` field exists at the document root. Used only
/// for OAS 3.0; `parse_paths` itself stays lenient on the missing
/// case so 3.1 documents continue to parse without `paths`.
fn require_paths_present(
  root: yay.Node,
  index: LocationIndex,
) -> Result(Nil, Diagnostic) {
  case yay.select_sugar(from: root, selector: "paths") {
    Ok(_) -> Ok(Nil)
    Error(_) ->
      Error(diagnostic.missing_field(
        path: "",
        field: "paths",
        loc: location_index.lookup_field(index, "", "paths"),
      ))
  }
}

/// OAS 3.0 §4.7.7.1: keys of the maps inside `components` MUST match
/// `^[a-zA-Z0-9._-]+$`. Other strings (empty, whitespace, `/`, `@`,
/// non-ASCII) would become Gleam identifiers the compiler rejects. The check runs after the
/// per-map parsers populate the Dicts and rejects the first
/// non-conforming key.
fn validate_component_keys(
  components: Components(Unresolved),
  index: LocationIndex,
) -> Result(Nil, Diagnostic) {
  [
    #("schemas", dict.keys(components.schemas)),
    #("responses", dict.keys(components.responses)),
    #("parameters", dict.keys(components.parameters)),
    #("examples", dict.keys(components.examples)),
    #("requestBodies", dict.keys(components.request_bodies)),
    #("headers", dict.keys(components.headers)),
    #("securitySchemes", dict.keys(components.security_schemes)),
    #("links", dict.keys(components.links)),
    #("callbacks", dict.keys(components.callbacks)),
  ]
  |> list.try_each(fn(section) {
    check_component_keys(section.1, section.0, index)
  })
}

fn check_component_keys(
  keys: List(String),
  category: String,
  index: LocationIndex,
) -> Result(Nil, Diagnostic) {
  // nolint: assert_ok_pattern -- the component-key regex is a fixed, known-valid literal
  let assert Ok(key_pattern) = regexp.from_string("^[a-zA-Z0-9._-]+$")
    as "the component key regex literal compiles"
  use key <- list.try_each(keys)
  use <- bool.guard(regexp.check(with: key_pattern, content: key), Ok(Nil))
  Error(diagnostic.invalid_value(
    path: "components." <> category,
    detail: "Component key '"
      <> key
      <> "' must match the OAS regex '^[a-zA-Z0-9._-]+$'.",
    loc: location_index.lookup_field(index, "components", category),
  ))
}

/// OAS 3.0 §4.7.27.1 and OAS 3.1 §4.8.27.1: a Security Scheme's `type`
/// MUST be one of a fixed set of values. `parse_security_scheme` keeps
/// any other value as `UnsupportedScheme` because only `parse_root`
/// knows the version: 3.1 adds `mutualTLS`, which is valid and stays an
/// `UnsupportedScheme` for capability_check to report as a generator
/// limitation. Every other `UnsupportedScheme` is a spec error. `$ref`
/// entries are skipped; their target is checked under its own name.
/// Names are visited in sorted order so the reported scheme does not
/// depend on Dict iteration order.
fn validate_security_scheme_types(
  schemes: Dict(String, RefOr(openapi.SecurityScheme)),
  is_3_0: Bool,
  index: LocationIndex,
) -> Result(Nil, Diagnostic) {
  let allowed = case is_3_0 {
    True ->
      "OAS 3.0 §4.7.27.1 accepts one of 'apiKey', 'http', 'oauth2', 'openIdConnect'."
    False ->
      "OAS 3.1 §4.8.27.1 accepts one of 'apiKey', 'http', 'mutualTLS', 'oauth2', 'openIdConnect'."
  }
  dict.to_list(schemes)
  |> list.sort(by: fn(left, right) { string.compare(left.0, right.0) })
  |> list.try_each(fn(entry) {
    case entry {
      #(_, Value(openapi.UnsupportedScheme(scheme_type: "mutualTLS")))
        if !is_3_0
      -> Ok(Nil)
      #(name, Value(openapi.UnsupportedScheme(scheme_type:))) -> {
        let scheme_path = "components.securitySchemes." <> name
        Error(diagnostic.invalid_value(
          path: scheme_path <> ".type",
          detail: "Invalid security scheme type '"
            <> scheme_type
            <> "'. "
            <> allowed,
          loc: location_index.lookup_field(index, scheme_path, "type"),
        ))
      }
      #(_, Value(_)) | #(_, Ref(_)) -> Ok(Nil)
    }
  })
}

/// Collect every Value(PathItem) operationId across the paths Dict and
/// reject the first duplicate. Ref entries are skipped because the
/// resolved operationId is not visible at parse time.
fn validate_unique_operation_ids(
  paths: Dict(String, RefOr(PathItem(Unresolved))),
  index: LocationIndex,
) -> Result(Nil, Diagnostic) {
  let ids =
    dict.values(paths)
    |> list.flat_map(fn(ref_or_path_item) {
      case ref_or_path_item {
        Value(path_item) -> path_item_operation_ids(path_item)
        Ref(_) -> []
      }
    })
  case string_extra.first_duplicate(ids) {
    Error(Nil) -> Ok(Nil)
    Ok(duplicate) ->
      Error(diagnostic.invalid_value(
        path: "paths",
        detail: "Duplicate operationId '"
          <> duplicate
          <> "'. OAS 3.0 §4.7.10.1 requires operationId to be unique across all operations in the API.",
        loc: location_index.lookup(index, "paths"),
      ))
  }
}

/// Cross-validate every path's templated variables against the
/// `in: path` parameters of every operation in that path item, plus
/// the path-level parameter list. Each direction is required by OAS:
///
/// - every `{var}` in the path MUST have a corresponding parameter,
/// - every `in: path` parameter MUST reference a `{var}` in the path.
///
/// Path-level parameters are inherited by every operation, so the
/// effective parameter set per operation is the path-level list plus
/// the operation's own list. Inline parameters only; `Ref` entries
/// are skipped because the resolved (name, in) is invisible here.
///
fn validate_path_template_params(
  paths: Dict(String, RefOr(PathItem(Unresolved))),
  index: LocationIndex,
) -> Result(Nil, Diagnostic) {
  use #(path, ref_or_path_item) <- list.try_each(dict.to_list(paths))
  // The path-template walker rejected malformed paths already, so
  // reaching this point implies the path parses; any extractor error is
  // treated as "no placeholders" rather than re-emitted.
  case ref_or_path_item, extract_placeholder_names(path, "", False, []) {
    Value(path_item), Ok(path_vars) ->
      validate_path_item_params(path, path_vars, path_item, index)
    // nolint: thrown_away_error -- the path-template walker already surfaced any extractor error upstream
    Value(_), Error(_) | Ref(_), _ -> Ok(Nil)
  }
}

fn validate_path_item_params(
  path: String,
  path_vars: List(String),
  path_item: PathItem(Unresolved),
  index: LocationIndex,
) -> Result(Nil, Diagnostic) {
  // Operations inherit path-level parameters per OAS, so the
  // effective set for each operation is the union of both lists.
  let parameter_lists = case operations.path_item_operations(path_item) {
    [] -> [path_item.parameters]
    operations ->
      list.map(operations, fn(entry) {
        list.append(path_item.parameters, entry.1.parameters)
      })
  }
  use parameters <- list.try_each(parameter_lists)
  cross_check_path_vs_params(
    path,
    path_vars,
    list.unique(inline_path_param_names(parameters)),
    has_parameter_ref(parameters),
    index,
  )
}

fn has_parameter_ref(params: List(RefOr(Parameter(Unresolved)))) -> Bool {
  list.any(params, fn(p) {
    case p {
      Ref(_) -> True
      Value(_) -> False
    }
  })
}

fn inline_path_param_names(
  params: List(RefOr(Parameter(Unresolved))),
) -> List(String) {
  list.filter_map(params, fn(p) {
    case p {
      Value(param) ->
        case param.in_ {
          openapi.InPath -> Ok(param.name)
          _ -> Error(Nil)
        }
      Ref(_) -> Error(Nil)
    }
  })
}

fn cross_check_path_vs_params(
  path: String,
  path_vars: List(String),
  inline_param_names: List(String),
  has_ref: Bool,
  index: LocationIndex,
) -> Result(Nil, Diagnostic) {
  // Skip the missing-param direction when the parameter list contains
  // any `$ref` entries — the resolved (name, in) is invisible at parse
  // time and the validator picks the case up after resolution. The
  // dangling-param direction stays checked: an inline `in: path` name
  // that does not appear in the template is unambiguously wrong even
  // when other parameters are refs.
  let missing_param = case has_ref {
    True -> Error(Nil)
    False ->
      list.find(path_vars, fn(v) { !list.contains(inline_param_names, v) })
  }
  case missing_param {
    Ok(v) ->
      Error(diagnostic.invalid_value(
        path: "paths",
        detail: "Path '"
          <> path
          <> "' declares template variable '{"
          <> v
          <> "}' but no matching parameter entry exists in the operation or path-level parameters list (OAS 3.0 §4.7.12.1).",
        loc: location_index.lookup_field(index, "", "paths"),
      ))
    Error(Nil) -> {
      let dangling_param =
        list.find(inline_param_names, fn(p) { !list.contains(path_vars, p) })
      case dangling_param {
        Ok(p) ->
          Error(diagnostic.invalid_value(
            path: "paths",
            detail: "Path '"
              <> path
              <> "' has an `in: path` parameter '"
              <> p
              <> "' that does not appear in the path template (OAS 3.0 §4.7.12.1).",
            loc: location_index.lookup_field(index, "", "paths"),
          ))
        Error(Nil) -> Ok(Nil)
      }
    }
  }
}

/// Reject `paths:` entries that share the same routing template after
/// the placeholder names are erased. `/users/{id}` and `/users/{name}`
/// produce the same `/users/{}` signature and therefore collapse onto
/// one HTTP route.
fn validate_unique_path_templates(
  paths: Dict(String, RefOr(PathItem(Unresolved))),
  index: LocationIndex,
) -> Result(Nil, Diagnostic) {
  list.try_fold(dict.keys(paths), dict.new(), fn(seen, path) {
    let template = erase_placeholder_names(path)
    case dict.get(seen, template) {
      Error(Nil) -> Ok(dict.insert(seen, template, path))
      Ok(earlier_path) ->
        Error(diagnostic.invalid_value(
          path: "paths",
          detail: "Paths '"
            <> earlier_path
            <> "' and '"
            <> path
            <> "' share the same routing template '"
            <> template
            <> "' (OAS 3.0 §4.7.9.1: templated paths with the same hierarchy but different placeholder names are identical).",
          loc: location_index.lookup(index, "paths"),
        ))
    }
  })
  |> result.replace(Nil)
}

/// Turn `/users/{id}` into `/users/{}`. The path has already passed
/// `validate_path_template_key`, so its braces are balanced.
fn erase_placeholder_names(path: String) -> String {
  string.split(path, "{")
  |> list.map(fn(part) {
    case string.split_once(part, "}") {
      Ok(#(_name, literal)) -> "}" <> literal
      Error(Nil) -> part
    }
  })
  |> string.join("{")
}

fn path_item_operation_ids(pi: PathItem(Unresolved)) -> List(String) {
  operations.path_item_operations(pi)
  |> list.filter_map(fn(entry) { option.to_result(entry.1.operation_id, Nil) })
}

/// Parse the info object.
fn parse_info(
  root: yay.Node,
  index: LocationIndex,
) -> Result(Info, Diagnostic) {
  use node <- result.try(parser_yay_error.require_node(root, "", "info", index))
  use title <- result.try(parser_yay_error.require_string(
    node,
    "info",
    "title",
    index,
  ))
  use version <- result.map(parser_yay_error.require_string(
    node,
    "info",
    "version",
    index,
  ))
  Info(
    title:,
    description: parser_value.optional_string(node, "description"),
    version:,
    summary: parser_value.optional_string(node, "summary"),
    terms_of_service: parser_value.optional_string(node, "termsOfService"),
    contact: parse_optional_contact(node),
    license: parse_optional_license(node),
  )
}

/// Parse servers array.
fn parse_servers(
  root: yay.Node,
  index: LocationIndex,
) -> Result(List(Server), Diagnostic) {
  case yay.select_sugar(from: root, selector: "servers") {
    Ok(yay.NodeSeq(items)) ->
      list.try_map(items, fn(item) { parse_server(item, index) })
    _ -> Ok([])
  }
}

/// Parse a single server object.
fn parse_server(
  node: yay.Node,
  index: LocationIndex,
) -> Result(Server, Diagnostic) {
  use url <- result.map(parser_yay_error.require_string(
    node,
    "servers",
    "url",
    index,
  ))
  Server(
    url:,
    description: parser_value.optional_string(node, "description"),
    variables: parse_server_variables(node),
  )
}

/// Parse the paths object.
fn parse_paths(
  root: yay.Node,
  index: LocationIndex,
) -> Result(Dict(String, RefOr(PathItem(Unresolved))), Diagnostic) {
  case yay.select_sugar(from: root, selector: "paths") {
    Ok(yay.NodeMap(entries)) -> {
      // Path keys are URL templates that MUST be unique per OAS.
      // yamerl silently keeps the last duplicate, so without this check
      // the user's earlier definition disappears into undefined
      // behaviour. Same duplicate-key guard as on responses.
      use _ <- result.try(check_unique_yaml_keys(
        entries: entries,
        path: "paths",
        index: index,
      ))
      parser_value.string_entries(entries)
      |> list.filter(fn(entry) { !string.starts_with(entry.0, "x-") })
      |> parser_value.try_dict(fn(path, node) {
        use _ <- result.try(validate_path_template_key(path, index))
        parse_ref_or(node, parse_path_item(_, path, index))
      })
    }
    // `paths` is present but not a map. The OAS 3.0 / 3.1 schema
    // marks Paths Object as `"type": "object"`, so a list / scalar /
    // null value here is a spec violation. Reject loudly so the
    // `validate` subcommand and downstream codegen do not silently
    // produce empty output.
    Ok(other) ->
      Error(diagnostic.invalid_value(
        path: "paths",
        detail: "paths must be a Paths Object (map), got "
          <> node_kind_name(other),
        loc: location_index.lookup_field(index, "", "paths"),
      ))
    // `paths` is absent. Stay lenient here: the 3.0-required check is
    // enforced earlier in `parse_root` via `require_paths_present`,
    // and 3.1 documents may legitimately omit `paths`.
    _ -> Ok(dict.new())
  }
}

/// Parse an object that may be a `$ref` instead. The `$ref` is kept as
/// `Ref` for the resolve phase.
fn parse_ref_or(
  node: yay.Node,
  parse: fn(yay.Node) -> Result(a, Diagnostic),
) -> Result(RefOr(a), Diagnostic) {
  case parser_value.optional_string(node, "$ref") {
    Some(ref) -> Ok(Ref(ref))
    None -> result.map(parse(node), Value)
  }
}

/// Validate that a `paths:` key conforms to the OAS 3.0 §4.7.9.1 path
/// templating grammar, so codegen never emits a route the HTTP layer
/// cannot serve. The checks:
///
/// - non-empty,
/// - starts with `/`,
/// - no consecutive `//`,
/// - no `?` (query) or `#` (fragment),
/// - no unencoded whitespace (the OAS path grammar inherits URL path
///   character rules and excludes space / tab in the literal segment),
/// - balanced `{` / `}` with each placeholder matching `[A-Za-z0-9_-]+`,
/// - each placeholder name unique within the path.
fn validate_path_template_key(
  path: String,
  index: LocationIndex,
) -> Result(Nil, Diagnostic) {
  let reject = fn(detail: String) -> Result(Nil, Diagnostic) {
    Error(diagnostic.invalid_value(
      path: "paths",
      detail: "Invalid path key '" <> path <> "': " <> detail,
      loc: location_index.lookup_field(index, "", "paths"),
    ))
  }
  use <- bool.guard(when: path == "", return: reject("must not be empty"))
  use <- bool.guard(
    when: !string.starts_with(path, "/"),
    return: reject("must start with '/'"),
  )
  use <- bool.guard(
    when: string.contains(path, "//"),
    return: reject("must not contain '//'"),
  )
  use <- bool.guard(
    when: string.contains(path, "?"),
    return: reject("must not contain a query string"),
  )
  use <- bool.guard(
    when: string.contains(path, "#"),
    return: reject("must not contain a URL fragment"),
  )
  use <- bool.guard(
    when: string.contains(path, " "),
    return: reject("must not contain spaces"),
  )
  use <- bool.guard(
    when: string.contains(path, "\t"),
    return: reject("must not contain tab characters"),
  )
  validate_path_placeholders(path, reject)
}

/// Errors the placeholder scanner can surface. Kept as an ADT so the
/// caller does not have to inspect raw strings — the user-facing
/// diagnostic detail is rebuilt from the variant in
/// `placeholder_error_detail`.
type PlaceholderError {
  Unclosed
  NestedBrace
  UnmatchedClose
  InvalidName(name: String)
}

/// Walk the path string and verify that every `{...}` placeholder
/// matches `[A-Za-z0-9_-]+` and that no placeholder name repeats.
/// Returns the same `Result(Nil, Diagnostic)` as the caller's
/// `reject` continuation so the diagnostic path / location stays
/// consistent.
fn validate_path_placeholders(
  path: String,
  reject: fn(String) -> Result(Nil, Diagnostic),
) -> Result(Nil, Diagnostic) {
  case extract_placeholder_names(path, "", False, []) {
    Error(error) -> reject(placeholder_error_detail(error))
    Ok(names) ->
      case string_extra.first_duplicate(names) {
        Ok(name) ->
          reject("placeholder '{" <> name <> "}' appears more than once")
        Error(Nil) -> Ok(Nil)
      }
  }
}

fn placeholder_error_detail(err: PlaceholderError) -> String {
  case err {
    Unclosed -> "unclosed '{' placeholder"
    NestedBrace -> "'{' nested inside another placeholder"
    UnmatchedClose -> "'}' without a matching '{'"
    InvalidName(name) ->
      "placeholder name '" <> name <> "' must match [A-Za-z0-9_-]+"
  }
}

fn extract_placeholder_names(
  remaining: String,
  current: String,
  inside: Bool,
  acc: List(String),
) -> Result(List(String), PlaceholderError) {
  case string.pop_grapheme(remaining) {
    Error(Nil) ->
      case inside {
        True -> Error(Unclosed)
        False -> Ok(list.reverse(acc))
      }
    Ok(#("{", rest)) ->
      case inside {
        True -> Error(NestedBrace)
        False -> extract_placeholder_names(rest, "", True, acc)
      }
    Ok(#("}", rest)) ->
      case inside {
        False -> Error(UnmatchedClose)
        True ->
          case is_valid_placeholder_name(current) {
            False -> Error(InvalidName(current))
            True -> extract_placeholder_names(rest, "", False, [current, ..acc])
          }
      }
    Ok(#(ch, rest)) ->
      case inside {
        True -> extract_placeholder_names(rest, current <> ch, True, acc)
        False -> extract_placeholder_names(rest, current, False, acc)
      }
  }
}

/// A placeholder name is one or more ASCII letters, digits, `_` or `-`.
fn is_valid_placeholder_name(name: String) -> Bool {
  name != ""
  && string.to_utf_codepoints(name)
  |> list.all(fn(codepoint) {
    case string.utf_codepoint_to_int(codepoint) {
      c if c >= 0x30 && c <= 0x39 -> True
      c if c >= 0x41 && c <= 0x5A -> True
      c if c >= 0x61 && c <= 0x7A -> True
      0x5F | 0x2D -> True
      _ -> False
    }
  })
}

/// Parse a single path item.
fn parse_path_item(
  node: yay.Node,
  path: String,
  index: LocationIndex,
) -> Result(PathItem(Unresolved), Diagnostic) {
  // Operations are optional, but if present must parse correctly.
  let parse_method = fn(method) {
    parser_value.try_optional(node, method, parse_operation(
      _,
      path <> "." <> method,
      index,
    ))
  }
  use get <- result.try(parse_method("get"))
  use post <- result.try(parse_method("post"))
  use put <- result.try(parse_method("put"))
  use delete <- result.try(parse_method("delete"))
  use patch <- result.try(parse_method("patch"))
  use head <- result.try(parse_method("head"))
  use options <- result.try(parse_method("options"))
  use trace <- result.try(parse_method("trace"))
  use parameters <- result.try(parse_parameters_list(node, index))
  use servers <- result.map(parse_servers(node, index))
  PathItem(
    summary: parser_value.optional_string(node, "summary"),
    description: parser_value.optional_string(node, "description"),
    get:,
    post:,
    put:,
    delete:,
    patch:,
    head:,
    options:,
    trace:,
    parameters:,
    servers:,
  )
}

/// Parse a single operation.
fn parse_operation(
  node: yay.Node,
  context: String,
  index: LocationIndex,
) -> Result(Operation(Unresolved), Diagnostic) {
  use parameters <- result.try(parse_parameters_list(node, index))
  // requestBody is optional; absent is Ok(None), present-but-broken is Error.
  use request_body <- result.try(
    parser_value.try_optional(
      node,
      "requestBody",
      parse_ref_or(_, parse_request_body(_, context, index)),
    ),
  )
  // OpenAPI 3.x requires responses, but webhook operations in the wild
  // often omit them, so a missing field is left to validation.
  use responses <- result.try(parse_responses(node, index))
  use security <- result.try(parse_optional_security_requirements(
    node,
    context,
    index,
  ))
  use callbacks <- result.try(parse_callbacks(node, context, index))
  use servers <- result.map(parse_servers(node, index))
  Operation(
    operation_id: parser_value.optional_string(node, "operationId"),
    summary: parser_value.optional_string(node, "summary"),
    description: parser_value.optional_string(node, "description"),
    tags: parser_value.string_list(node, "tags"),
    parameters:,
    request_body:,
    responses:,
    deprecated: parser_value.bool_default(node, "deprecated", False),
    security:,
    callbacks:,
    servers:,
    external_docs: parse_optional_external_docs(node),
  )
}

/// Parse parameters list from a node.
fn parse_parameters_list(
  node: yay.Node,
  index: LocationIndex,
) -> Result(List(RefOr(Parameter(Unresolved))), Diagnostic) {
  case yay.select_sugar(from: node, selector: "parameters") {
    Ok(yay.NodeSeq(items)) -> {
      use parameters <- result.try(
        list.try_map(items, parse_ref_or(_, parse_parameter(_, index))),
      )
      // OAS 3.0 §4.7.10.5: "The list MUST NOT include duplicated
      // parameters. A unique parameter is defined by a combination
      // of a name and location." Inline parameters are checked here;
      // `Ref` entries are skipped because the resolved (name, in)
      // pair is not visible at parse time.
      check_unique_parameters(parameters, index)
      |> result.replace(parameters)
    }
    _ -> Ok([])
  }
}

/// Reject parameter names the OAS path-template grammar and the
/// URL query/header word grammar both refuse — empty strings,
/// strings made entirely of whitespace, strings containing a space
/// or tab. Lets through the conservative `[A-Za-z0-9_.-]+` set the
/// HTTP grammars share.
fn validate_parameter_name(
  name: String,
  index: LocationIndex,
) -> Result(Nil, Diagnostic) {
  let reject = fn(detail) {
    Error(diagnostic.invalid_value(
      path: "parameter",
      detail:,
      loc: location_index.lookup_field(index, "parameter", "name"),
    ))
  }
  use <- bool.guard(
    when: name == "",
    return: reject("Parameter name must not be empty."),
  )
  use <- bool.guard(
    when: string.trim(name) == "",
    return: reject("Parameter name must not be whitespace-only."),
  )
  use <- bool.guard(
    when: string.contains(name, " ") || string.contains(name, "\t"),
    return: reject(
      "Parameter name must not contain spaces or tabs (got '" <> name <> "').",
    ),
  )
  Ok(Nil)
}

fn check_unique_parameters(
  parameters: List(RefOr(Parameter(Unresolved))),
  index: LocationIndex,
) -> Result(Nil, Diagnostic) {
  let keys =
    list.filter_map(parameters, fn(ref_or_parameter) {
      case ref_or_parameter {
        Value(parameter) ->
          Ok(parameter_in_string(parameter.in_) <> "/" <> parameter.name)
        Ref(_) -> Error(Nil)
      }
    })
  case string_extra.first_duplicate(keys) {
    Error(Nil) -> Ok(Nil)
    Ok(duplicate) ->
      Error(diagnostic.invalid_value(
        path: "parameters",
        detail: "Duplicate parameter (name + in): '"
          <> duplicate
          <> "'. OAS 3.0 §4.7.10.5 requires the (name, in) pair to be unique within an operation.",
        loc: location_index.lookup(index, "parameters"),
      ))
  }
}

fn parameter_in_string(in_: openapi.ParameterIn) -> String {
  case in_ {
    openapi.InPath -> "path"
    openapi.InQuery -> "query"
    openapi.InHeader -> "header"
    openapi.InCookie -> "cookie"
  }
}

/// Parse a single inline parameter.
fn parse_parameter(
  node: yay.Node,
  index: LocationIndex,
) -> Result(Parameter(Unresolved), Diagnostic) {
  use name <- result.try(parser_yay_error.require_string(
    node,
    "parameter",
    "name",
    index,
  ))
  // OAS does not document an empty parameter name. Whitespace-laden
  // names break the `[A-Za-z0-9_-]+` path-template grammar and the
  // URL query/header word grammar alike. Reject both early so the
  // codegen does not produce empty-keyed bindings.
  use _ <- result.try(validate_parameter_name(name, index))
  let path = "parameter." <> name
  use location <- result.try(parser_yay_error.require_string(
    node,
    path,
    "in",
    index,
  ))
  use in_ <- result.try(parse_parameter_in(location, index))
  // OAS 3.0 §4.7.12.1: "If the parameter location is 'path', this
  // property is REQUIRED and its value MUST be true." Both the
  // missing-`required` case and the explicit
  // `required: false` case must reject.
  let required = parser_value.bool_default(node, "required", False)
  use _ <- result.try(case in_, required {
    openapi.InPath, False ->
      Error(diagnostic.invalid_value(
        path:,
        detail: "Path parameters must have required: true",
        loc: location_index.lookup(index, path),
      ))
    openapi.InPath, True
    | openapi.InQuery, _
    | openapi.InHeader, _
    | openapi.InCookie, _
    -> Ok(Nil)
  })
  use schema <- result.try(parse_optional_schema(
    node,
    "parameter.schema",
    index,
  ))
  use style <- result.try(parse_optional_style(node, index))
  use content <- result.map(parse_content(node, "content", index))
  Parameter(
    name:,
    in_:,
    description: parser_value.optional_string(node, "description"),
    required:,
    payload: case schema {
      Some(schema_ref) -> openapi.ParameterSchema(schema_ref)
      None -> openapi.ParameterContent(content)
    },
    style:,
    explode: parser_value.optional_bool(node, "explode"),
    deprecated: parser_value.bool_default(node, "deprecated", False),
    allow_reserved: parser_value.bool_default(node, "allowReserved", False),
    examples: parser_value.extract_map(node, "examples"),
  )
}

fn parse_optional_schema(
  node: yay.Node,
  path: String,
  index: LocationIndex,
) -> Result(Option(SchemaRef), Diagnostic) {
  parser_value.try_optional(node, "schema", parser_schema.parse_schema_ref(
    _,
    path,
    index,
  ))
}

fn parse_optional_style(
  node: yay.Node,
  index: LocationIndex,
) -> Result(Option(openapi.ParameterStyle), Diagnostic) {
  case parser_value.optional_string(node, "style") {
    Some(style) -> parse_parameter_style(style, index) |> result.map(Some)
    None -> Ok(None)
  }
}

/// Parse parameter location string.
fn parse_parameter_in(
  value: String,
  index: LocationIndex,
) -> Result(ParameterIn, Diagnostic) {
  case value {
    "path" -> Ok(openapi.InPath)
    "query" -> Ok(openapi.InQuery)
    "header" -> Ok(openapi.InHeader)
    "cookie" -> Ok(openapi.InCookie)
    _ ->
      Error(diagnostic.invalid_value(
        path: "parameter.in",
        detail: "Unknown parameter location: "
          <> value
          <> ". Must be one of: path, query, header, cookie",
        loc: location_index.lookup(index, "parameter.in"),
      ))
  }
}

/// Map a style string to a ParameterStyle ADT value.
fn parse_parameter_style(
  value: String,
  index: LocationIndex,
) -> Result(openapi.ParameterStyle, Diagnostic) {
  case value {
    "form" -> Ok(openapi.FormStyle)
    "simple" -> Ok(openapi.SimpleStyle)
    "deepObject" -> Ok(openapi.DeepObjectStyle)
    "matrix" -> Ok(openapi.MatrixStyle)
    "label" -> Ok(openapi.LabelStyle)
    "spaceDelimited" -> Ok(openapi.SpaceDelimitedStyle)
    "pipeDelimited" -> Ok(openapi.PipeDelimitedStyle)
    _ ->
      Error(diagnostic.invalid_value(
        path: "parameter.style",
        detail: "Unknown parameter style: '"
          <> value
          <> "'. Must be one of: form, simple, deepObject, matrix, label, spaceDelimited, pipeDelimited",
        loc: location_index.lookup(index, "parameter.style"),
      ))
  }
}

/// Parse a request body object.
fn parse_request_body(
  node: yay.Node,
  context: String,
  index: LocationIndex,
) -> Result(RequestBody(Unresolved), Diagnostic) {
  // content is REQUIRED per OpenAPI spec, but may be the empty map
  // `content: {}`.
  use _ <- result.try(case yay.select_sugar(from: node, selector: "content") {
    Ok(yay.NodeMap(_)) -> Ok(Nil)
    _ ->
      Error(diagnostic.missing_field(
        path: context <> ".requestBody",
        field: "content",
        loc: location_index.lookup_field(
          index,
          context <> ".requestBody",
          "content",
        ),
      ))
  })
  use content <- result.map(parse_content(node, context, index))
  RequestBody(
    description: parser_value.optional_string(node, "description"),
    content:,
    required: parser_value.bool_default(node, "required", False),
  )
}

/// Parse the content map (media type -> schema) of a request body, a
/// response or a parameter. An absent map is empty.
fn parse_content(
  node: yay.Node,
  context: String,
  index: LocationIndex,
) -> Result(Dict(String, MediaType), Diagnostic) {
  use _name, media_type <- parser_value.try_map_entries(node, "content")
  use schema <- result.try(parse_optional_schema(
    media_type,
    context <> ".schema",
    index,
  ))
  use encoding <- result.map(parse_encoding_map(media_type, index))
  MediaType(
    schema:,
    example: parser_value.extract_optional(media_type, "example"),
    examples: parser_value.extract_map(media_type, "examples"),
    encoding:,
  )
}

/// Parse responses object.
fn parse_responses(
  node: yay.Node,
  index: LocationIndex,
) -> Result(
  Dict(openapi.HttpStatusCode, RefOr(Response(Unresolved))),
  Diagnostic,
) {
  case yay.select_sugar(from: node, selector: "responses") {
    Ok(yay.NodeMap(entries)) -> {
      // Yamerl tolerates duplicate mapping keys, so two
      // `'200':` entries on the same operation would silently overwrite
      // (later wins). Reject duplicates explicitly before the
      // dict.insert loop so users see a parse-time error.
      use _ <- result.try(check_unique_yaml_keys(
        entries: entries,
        path: "responses",
        index: index,
      ))
      use responses, #(key_node, response_node) <- list.try_fold(
        entries,
        dict.new(),
      )
      let insert_response = fn(status, key) {
        use status <- result.try(result.replace_error(
          status,
          invalid_response_status_diagnostic(key, index),
        ))
        use response <- result.map(parse_response(response_node, index))
        dict.insert(responses, status, response)
      }
      case key_node {
        yay.NodeStr("x-" <> _) -> Ok(responses)
        yay.NodeStr(key) -> insert_response(http.parse_status_code(key), key)
        yay.NodeInt(code) ->
          insert_response(http.http_status_from_int(code), int.to_string(code))
        _ -> Ok(responses)
      }
    }
    _ -> Ok(dict.new())
  }
}

/// Build the parse-time diagnostic for a response status-code key that
/// is outside the OAS-allowed grammar. Listed at module scope so
/// the YAML-string path and the YAML-int path emit the same message.
fn invalid_response_status_diagnostic(
  key: String,
  index: LocationIndex,
) -> Diagnostic {
  diagnostic.invalid_value(
    path: "responses",
    detail: "Invalid response status code key '"
      <> key
      <> "'. OpenAPI accepts 100-599 (canonical 3-digit), the wildcards "
      <> "1XX-5XX, or 'default'.",
    loc: location_index.lookup_field(index, "", "responses"),
  )
}

/// Detect duplicate keys in a YAML mapping before consuming
/// it into a `Dict`. yamerl preserves the original `entries` list with
/// both occurrences of a duplicate key, but `dict.insert` silently
/// overwrites — so without this check, duplicates disappear into
/// undefined behavior (whichever entry happens to be inserted last
/// wins). Returns the *first* duplicate as a `Diagnostic`; we don't
/// accumulate every duplicate to keep the parse-phase contract
/// (one error stops parsing). The location is that of the whole mapping:
/// the index does not retain per-key positions.
fn check_unique_yaml_keys(
  entries entries: List(#(yay.Node, yay.Node)),
  path path: String,
  index index: LocationIndex,
) -> Result(Nil, Diagnostic) {
  let keys = list.filter_map(entries, fn(entry) { key_node_to_string(entry.0) })
  case string_extra.first_duplicate(keys) {
    Error(Nil) -> Ok(Nil)
    Ok(key) ->
      Error(diagnostic.duplicate_key(
        path:,
        key:,
        loc: location_index.lookup(index, path),
      ))
  }
}

/// Render a `yay` key node as a comparable string for duplicate
/// detection. Fails for node types that cannot occur as
/// OpenAPI map keys (lists, maps, etc.); those positions are handled
/// elsewhere as `invalid_value` errors and do not need duplicate
/// checking.
fn key_node_to_string(node: yay.Node) -> Result(String, Nil) {
  case node {
    yay.NodeStr(key) -> Ok(key)
    yay.NodeInt(key) -> Ok(int.to_string(key))
    yay.NodeBool(True) -> Ok("true")
    yay.NodeBool(False) -> Ok("false")
    _ -> Error(Nil)
  }
}

/// Parse a single response object.
fn parse_response(
  node: yay.Node,
  index: LocationIndex,
) -> Result(RefOr(Response(Unresolved)), Diagnostic) {
  parse_ref_or(node, parse_inline_response(_, index))
}

fn parse_inline_response(
  node: yay.Node,
  index: LocationIndex,
) -> Result(Response(Unresolved), Diagnostic) {
  // description is REQUIRED per OpenAPI spec
  use description <- result.try(parser_yay_error.require_string(
    node,
    "response",
    "description",
    index,
  ))
  use content <- result.try(parse_content(node, "response", index))
  use headers <- result.map(parse_headers_map(node, index))
  Response(
    description: Some(description),
    content:,
    headers:,
    links: parse_links_map(node),
  )
}

/// Parse the components section.
fn parse_components(
  node: yay.Node,
  index: LocationIndex,
) -> Result(Components(Unresolved), Diagnostic) {
  use schemas <- result.try(
    parser_value.try_map_entries(node, "schemas", fn(name, schema_node) {
      parser_schema.parse_schema_ref(
        schema_node,
        "components.schemas." <> name,
        index,
      )
    }),
  )
  use parameters <- result.try(
    parse_section(node, "parameters", index, fn(_path, parameter) {
      parse_parameter(parameter, index)
    }),
  )
  use request_bodies <- result.try(
    parse_section(node, "requestBodies", index, fn(path, body) {
      parse_request_body(body, path, index)
    }),
  )
  use responses <- result.try(parse_responses_section(node, index))
  use security_schemes <- result.try(
    parse_section(node, "securitySchemes", index, fn(_path, scheme) {
      parse_security_scheme(scheme, index)
    }),
  )
  use path_items <- result.try(
    parse_section(node, "pathItems", index, fn(path, path_item) {
      parse_path_item(path_item, path, index)
    }),
  )
  use headers <- result.try(parse_headers_map(node, index))
  use callbacks <- result.map(
    parse_section(node, "callbacks", index, fn(path, callback) {
      parse_callback_object(callback, path, index)
    }),
  )
  Components(
    schemas:,
    parameters:,
    request_bodies:,
    responses:,
    security_schemes:,
    path_items:,
    headers:,
    examples: parser_value.extract_map(node, "examples"),
    links: parse_links_map(node),
    callbacks:,
  )
}

/// Parse one `components.<section>` map whose entries are either a `$ref`
/// or an inline object. `parse_value` receives the entry's path, such as
/// `components.pathItems.Foo`. Returns an empty dict when the section is
/// absent.
fn parse_section(
  components_node: yay.Node,
  section: String,
  index: LocationIndex,
  parse_value: fn(String, yay.Node) -> Result(a, Diagnostic),
) -> Result(Dict(String, RefOr(a)), Diagnostic) {
  let section_path = "components." <> section
  use name, node <- parser_value.try_map_entries(components_node, section)
  let path = section_path <> "." <> name
  parse_strict_ref_or(
    node,
    path,
    "`$ref` under "
      <> section_path
      <> " must be a string pointing at '#/components/"
      <> section
      <> "/...'.",
    index,
    parse_value(path, _),
  )
}

/// Like `parse_ref_or`, but a `$ref` that is not a string is rejected with
/// `invalid_ref`.
fn parse_strict_ref_or(
  node: yay.Node,
  path: String,
  invalid_ref: String,
  index: LocationIndex,
  parse: fn(yay.Node) -> Result(a, Diagnostic),
) -> Result(RefOr(a), Diagnostic) {
  case yay.extract_optional_string(node, "$ref") {
    Ok(Some(ref)) -> Ok(Ref(ref))
    Ok(None) -> parse(node) |> result.map(Value)
    Error(_) ->
      Error(diagnostic.invalid_value(
        path: path <> ".$ref",
        detail: invalid_ref,
        loc: location_index.lookup_field(index, path, "$ref"),
      ))
  }
}

/// Parse the responses map from components. Duplicate response names are
/// rejected instead of letting the later one overwrite the earlier one.
fn parse_responses_section(
  components_node: yay.Node,
  index: LocationIndex,
) -> Result(Dict(String, RefOr(Response(Unresolved))), Diagnostic) {
  use _ <- result.try(
    case yay.select_sugar(from: components_node, selector: "responses") {
      Ok(yay.NodeMap(entries)) ->
        check_unique_yaml_keys(entries:, path: "components.responses", index:)
      _ -> Ok(Nil)
    },
  )
  use _path, node <- parse_section(components_node, "responses", index)
  parse_inline_response(node, index)
}

/// Parse a single security scheme.
fn parse_security_scheme(
  node: yay.Node,
  index: LocationIndex,
) -> Result(openapi.SecurityScheme, Diagnostic) {
  let require = fn(path, field) {
    parser_yay_error.require_string(node, path, field, index)
  }
  let description = parser_value.optional_string(node, "description")
  use scheme_type <- result.try(require("securityScheme", "type"))
  case scheme_type {
    "apiKey" -> {
      use name <- result.try(require("securityScheme.apiKey", "name"))
      use location <- result.try(require("securityScheme.apiKey", "in"))
      case location {
        "header" -> Ok(openapi.ApiKeyScheme(name:, in_: openapi.SchemeInHeader))
        "query" -> Ok(openapi.ApiKeyScheme(name:, in_: openapi.SchemeInQuery))
        "cookie" -> Ok(openapi.ApiKeyScheme(name:, in_: openapi.SchemeInCookie))
        _ ->
          Error(diagnostic.invalid_value(
            path: "securityScheme.apiKey.in",
            detail: "Only 'header', 'query' and 'cookie' are supported for apiKey. Got: '"
              <> location
              <> "'",
            loc: location_index.lookup(index, "securityScheme.apiKey.in"),
          ))
      }
    }
    "http" -> {
      use scheme <- result.map(require("securityScheme.http", "scheme"))
      openapi.HttpScheme(
        scheme:,
        bearer_format: parser_value.optional_string(node, "bearerFormat"),
      )
    }
    "oauth2" ->
      Ok(openapi.OAuth2Scheme(description:, flows: parse_oauth2_flows(node)))
    "openIdConnect" -> {
      use open_id_connect_url <- result.map(require(
        "securityScheme.openIdConnect",
        "openIdConnectUrl",
      ))
      openapi.OpenIdConnectScheme(open_id_connect_url:, description:)
    }
    _ ->
      // Keep the raw type so `validate_security_scheme_types` can tell
      // OAS 3.1 `mutualTLS` (valid, reported by capability_check as a
      // generator limitation) from a value outside the enum, which it
      // rejects once the `openapi` version is known.
      Ok(openapi.UnsupportedScheme(scheme_type:))
  }
}

/// Parse OAuth2 flows from a security scheme node.
fn parse_oauth2_flows(node: yay.Node) -> Dict(String, openapi.OAuth2Flow) {
  use _name, flow <- parser_value.map_entries(node, "flows")
  openapi.OAuth2Flow(
    authorization_url: parser_value.optional_string(flow, "authorizationUrl"),
    token_url: parser_value.optional_string(flow, "tokenUrl"),
    refresh_url: parser_value.optional_string(flow, "refreshUrl"),
    scopes: parse_oauth2_scopes(flow),
  )
}

/// Scopes whose description is not a string are left out.
fn parse_oauth2_scopes(flow: yay.Node) -> Dict(String, String) {
  case yay.select_sugar(from: flow, selector: "scopes") {
    Ok(yay.NodeMap(entries)) ->
      list.filter_map(entries, fn(entry) {
        case entry {
          #(yay.NodeStr(name), yay.NodeStr(description)) ->
            Ok(#(name, description))
          _ -> Error(Nil)
        }
      })
      |> dict.from_list
    _ -> dict.new()
  }
}

/// Parse top-level security requirements.
/// Returns Ok([]) if absent, Error if present but malformed.
fn parse_security_requirements(
  node: yay.Node,
  context: String,
  index: LocationIndex,
) -> Result(List(SecurityRequirement), Diagnostic) {
  parse_optional_security_requirements(node, context, index)
  |> result.map(option.unwrap(_, []))
}

/// Parse operation-level security requirements.
/// Returns Ok(None) if absent (inherits top-level), Ok(Some([])) if explicitly
/// empty (opts out), Ok(Some([...])) if specified.
fn parse_optional_security_requirements(
  node: yay.Node,
  context: String,
  index: LocationIndex,
) -> Result(Option(List(SecurityRequirement)), Diagnostic) {
  case yay.select_sugar(from: node, selector: "security") {
    Ok(yay.NodeSeq(items)) ->
      list.try_map(items, parse_security_requirement_object(_, context, index))
      |> result.map(Some)
    _ -> Ok(None)
  }
}

/// Parse a single security requirement object.
/// Returns one SecurityRequirement whose schemes list contains all AND-ed
/// scheme refs. The outer list (caller) represents OR alternatives.
fn parse_security_requirement_object(
  node: yay.Node,
  context: String,
  index: LocationIndex,
) -> Result(SecurityRequirement, Diagnostic) {
  let path = context <> ".security"
  let invalid = fn(path, detail) {
    diagnostic.invalid_value(
      path:,
      detail:,
      loc: location_index.lookup(index, path),
    )
  }
  case node {
    yay.NodeMap(entries) ->
      list.try_map(entries, fn(entry) {
        case entry {
          #(yay.NodeStr(scheme_name), scopes_node) -> {
            let scheme_path = path <> "." <> scheme_name
            use scopes <- result.map(case scopes_node {
              yay.NodeSeq(scopes) ->
                list.try_map(scopes, fn(scope) {
                  case scope {
                    yay.NodeStr(scope) -> Ok(scope)
                    _ -> Error(invalid(scheme_path, "Scope must be a string"))
                  }
                })
              yay.NodeNil -> Ok([])
              _ ->
                Error(invalid(scheme_path, "Scopes must be an array of strings"))
            })
            openapi.SecuritySchemeRef(scheme_name:, scopes:)
          }
          _ -> Error(invalid(path, "Security requirement key must be a string"))
        }
      })
      |> result.map(SecurityRequirement)
    _ -> Error(invalid(path, "Security requirement must be an object"))
  }
}

/// Parse callbacks from an operation node.
/// Returns an empty dict if no callbacks are present.
/// Each entry is a `RefOr(Callback)`: a top-level `$ref` pointing at
/// `#/components/callbacks/foo` is preserved as-is (so the reusable
/// callback reference survives into the resolved AST), while inline
/// definitions are parsed into their URL-expression→PathItem shape.
fn parse_callbacks(
  node: yay.Node,
  context: String,
  index: LocationIndex,
) -> Result(Dict(String, RefOr(Callback(Unresolved))), Diagnostic) {
  use name, callback <- parser_value.try_map_entries(node, "callbacks")
  parse_strict_ref_or(
    callback,
    context <> ".callbacks." <> name,
    "`$ref` under a callback entry must be a string pointing at '#/components/callbacks/...'.",
    index,
    parse_callback_object(_, context, index),
  )
}

/// Parse a single callback object (maps URL expressions -> PathItems).
/// Propagates parse errors from individual URL expression path items.
fn parse_callback_object(
  node: yay.Node,
  context: String,
  index: LocationIndex,
) -> Result(Callback(Unresolved), Diagnostic) {
  let path = context <> ".callbacks"
  let entries = case node {
    yay.NodeMap(entries) -> parser_value.string_entries(entries)
    _ -> []
  }
  use <- bool.guard(
    entries == [],
    Error(diagnostic.missing_field(
      path:,
      field: "url expression",
      loc: location_index.lookup_field(index, path, "url expression"),
    )),
  )
  parser_value.try_dict(entries, fn(url_expression, path_item) {
    parse_ref_or(path_item, parse_path_item(
      _,
      path <> "." <> url_expression,
      index,
    ))
  })
  |> result.map(Callback)
}

/// Parse optional contact from an info node.
fn parse_optional_contact(info_node: yay.Node) -> Option(Contact) {
  case yay.select_sugar(from: info_node, selector: "contact") {
    Ok(contact_node) ->
      Some(Contact(
        name: parser_value.optional_string(contact_node, "name"),
        url: parser_value.optional_string(contact_node, "url"),
        email: parser_value.optional_string(contact_node, "email"),
      ))
    _ -> None
  }
}

/// Parse optional license from an info node.
fn parse_optional_license(info_node: yay.Node) -> Option(License) {
  case yay.select_sugar(from: info_node, selector: "license") {
    Ok(license_node) -> {
      case yay.extract_string(license_node, "name") {
        Ok(name) -> {
          let url = parser_value.optional_string(license_node, "url")
          Some(License(name:, url:))
        }
        _ -> None
      }
    }
    _ -> None
  }
}

/// Parse server variables from a server node.
fn parse_server_variables(node: yay.Node) -> Dict(String, ServerVariable) {
  use _name, variable <- parser_value.map_entries(node, "variables")
  ServerVariable(
    default: parser_value.string_default(variable, "default", ""),
    enum_values: parser_value.string_list(variable, "enum"),
    description: parser_value.optional_string(variable, "description"),
  )
}

/// Parse optional external docs from a node.
fn parse_optional_external_docs(node: yay.Node) -> Option(ExternalDoc) {
  case yay.select_sugar(from: node, selector: "externalDocs") {
    Ok(doc_node) -> {
      case yay.extract_string(doc_node, "url") {
        Ok(url) -> {
          let description =
            parser_value.optional_string(doc_node, "description")
          Some(ExternalDoc(url:, description:))
        }
        _ -> None
      }
    }
    _ -> None
  }
}

/// Parse tags array from root.
fn parse_tags(node: yay.Node) -> List(Tag) {
  case yay.select_sugar(from: node, selector: "tags") {
    Ok(yay.NodeSeq(items)) ->
      list.filter_map(items, fn(tag_node) {
        case yay.extract_string(tag_node, "name") {
          Ok(name) -> {
            let description =
              parser_value.optional_string(tag_node, "description")
            let external_docs = parse_optional_external_docs(tag_node)
            Ok(Tag(name:, description:, external_docs:))
          }
          _ -> Error(Nil)
        }
      })
    _ -> []
  }
}

/// Parse webhooks from root.
fn parse_webhooks(
  node: yay.Node,
  index: LocationIndex,
) -> Result(Dict(String, RefOr(PathItem(Unresolved))), Diagnostic) {
  use name, path_item <- parser_value.try_map_entries(node, "webhooks")
  parse_ref_or(path_item, parse_path_item(_, "webhooks." <> name, index))
}

/// Parse encoding map from a media type node.
fn parse_encoding_map(
  node: yay.Node,
  index: LocationIndex,
) -> Result(Dict(String, Encoding), Diagnostic) {
  use _property, encoding <- parser_value.try_map_entries(node, "encoding")
  use style <- result.map(parse_optional_style(encoding, index))
  Encoding(
    content_type: parser_value.optional_string(encoding, "contentType"),
    style:,
    explode: parser_value.optional_bool(encoding, "explode"),
  )
}

/// Parse headers map from a node.
fn parse_headers_map(
  node: yay.Node,
  index: LocationIndex,
) -> Result(Dict(String, Header), Diagnostic) {
  use name, header <- parser_value.try_map_entries(node, "headers")
  use schema <- result.map(parse_optional_schema(
    header,
    "header." <> name <> ".schema",
    index,
  ))
  Header(
    description: parser_value.optional_string(header, "description"),
    required: parser_value.bool_default(header, "required", False),
    schema:,
  )
}

/// Parse links map from a node.
fn parse_links_map(node: yay.Node) -> Dict(String, Link) {
  use _name, link <- parser_value.map_entries(node, "links")
  Link(
    operation_id: parser_value.optional_string(link, "operationId"),
    description: parser_value.optional_string(link, "description"),
  )
}
