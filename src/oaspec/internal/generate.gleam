import gleam/list
import gleam/result
import oaspec/config.{type Config, Both, Client, Server}
import oaspec/internal/codegen/client
import oaspec/internal/codegen/context.{type Context, type GeneratedFile}
import oaspec/internal/codegen/decoders
import oaspec/internal/codegen/encoders
import oaspec/internal/codegen/guards
import oaspec/internal/codegen/server
import oaspec/internal/codegen/types
import oaspec/internal/codegen/validate
import oaspec/internal/config_check
import oaspec/internal/openapi/capability_check
import oaspec/internal/openapi/diagnostic
import oaspec/internal/openapi/filter
import oaspec/internal/openapi/hoist
import oaspec/internal/openapi/location_index.{type LocationIndex}
import oaspec/internal/openapi/normalize
import oaspec/internal/openapi/reachability
import oaspec/internal/openapi/resolve
import oaspec/internal/progress.{type Reporter}
import oaspec/openapi.{type Diagnostic, type OpenApiSpec, type Unresolved}

/// Result of a successful code generation run.
pub type GenerationSummary {
  GenerationSummary(
    files: List(GeneratedFile),
    spec_title: String,
    warnings: List(Diagnostic),
  )
}

/// Result of a successful validation-only run.
pub type ValidationSummary {
  ValidationSummary(spec_title: String, warnings: List(Diagnostic))
}

/// Errors from the pure generation pipeline.
pub type GenerateError {
  ValidationErrors(errors: List(Diagnostic))
}

/// Intermediate result from the shared pipeline.
/// Contains the validated context and accumulated warnings.
type PreparedContext {
  PreparedContext(
    context: Context,
    spec_title: String,
    warnings: List(Diagnostic),
  )
}

/// Shared pipeline: normalize → resolve → capability_check → hoist → validate.
/// Returns a validated context with accumulated warnings, or errors.
///
/// Each stage goes through `report_stage` so `reporter` sees a
/// "X (took Yms)" line per phase. The GitHub REST OpenAPI is
/// large enough that without these lines callers can't tell whether
/// the process is hung or working.
fn prepare_context(
  spec: OpenApiSpec(Unresolved),
  config: Config,
  reporter: Reporter,
  index: LocationIndex,
) -> Result(PreparedContext, GenerateError) {
  let spec_title = spec.info.title <> " v" <> spec.info.version

  // Normalize OAS 3.1 patterns to 3.0-compatible form
  let spec =
    report_stage(reporter, "normalize OAS 3.1 → 3.0 patterns", fn() {
      normalize.normalize(spec)
    })

  // Resolve component entry aliases ($ref within components)
  use spec <- result.try(
    report_stage(reporter, "resolve component $ref aliases", fn() {
      resolve.resolve(spec)
    })
    |> result.map_error(ValidationErrors),
  )

  // Apply the include filter (if any) before capability
  // check / hoist / validate so every downstream stage sees only the
  // operations the user asked for. Empty filter is a no-op.
  let spec =
    report_stage(reporter, "apply include filter", fn() {
      filter.apply(spec, config.include)
    })

  // Check for unsupported features using capability registry
  use capability_warnings <- result.try(
    report_stage(reporter, "capability check", fn() {
      capability_check.check(spec, index)
      |> diagnostic.filter_by_mode(config.mode)
    })
    |> reject_errors,
  )

  // Hoist inline complex schemas into components.schemas
  let spec =
    report_stage(reporter, "hoist inline complex schemas", fn() {
      hoist.hoist(spec)
    })

  // When an include filter is active, drop component
  // schemas no surviving operation transitively references. Runs
  // after hoist, so synthetic schemas hoisting introduces are still
  // considered. Skipped when no filter is configured: the user
  // didn't ask to subset the API, so we present the spec as-authored
  // — dead component schemas left in the spec stay in the output.
  let spec =
    report_stage(reporter, "prune unreachable component schemas", fn() {
      case config_check.include_is_empty(config.include) {
        True -> spec
        False -> reachability.prune(spec)
      }
    })

  // The generators rename colliding names themselves (see `dedup`), so there
  // is no pass to run here; the line keeps the CLI's progress output as it was.
  let spec =
    report_stage(reporter, "deduplicate generated names", fn() { spec })

  let context = context.new(spec, config)

  // Check for parsed-but-unused features (capability warnings)
  let preserved_warnings =
    report_stage(reporter, "preserved-feature warnings", fn() {
      capability_check.check_preserved(context, index)
      |> diagnostic.filter_by_mode(config.mode)
    })

  // Validate spec for unsupported features
  use validation_warnings <- result.map(
    report_stage(reporter, "validate spec for unsupported features", fn() {
      validate.validate(context)
      |> diagnostic.filter_by_mode(config.mode)
    })
    |> reject_errors,
  )

  PreparedContext(
    context:,
    spec_title:,
    warnings: list.flatten([
      capability_warnings,
      preserved_warnings,
      validation_warnings,
    ]),
  )
}

/// Run one stage and report how long it took.
fn report_stage(reporter: Reporter, label: String, body: fn() -> a) -> a {
  let #(elapsed, value) = progress.timed(body)
  progress.report(
    reporter,
    label <> " (took " <> progress.format_ms(elapsed) <> ")",
  )
  value
}

/// Fail with the error diagnostics, or return the warnings.
fn reject_errors(
  issues: List(Diagnostic),
) -> Result(List(Diagnostic), GenerateError) {
  case diagnostic.errors_only(issues) {
    [] -> Ok(diagnostic.warnings_only(issues))
    errors -> Error(ValidationErrors(errors:))
  }
}

/// Pure generation pipeline: parse → normalize → resolve → capability_check → hoist → validate → codegen.
/// Takes an already-parsed spec and config; returns generated files or errors.
/// Does not perform IO — callers handle writing files and printing output.
///
/// Capability-check diagnostics from this entry point carry no source
/// location information. Callers that already have a YAML
/// `LocationIndex` (e.g. via `parser.parse_file_with_progress_and_locations`)
/// should prefer `generate_with_progress_and_locations` so capability-check
/// errors surface line/column for the offending spec node.
pub fn generate(
  spec: OpenApiSpec(Unresolved),
  cfg: Config,
) -> Result(GenerationSummary, GenerateError) {
  generate_with_progress_and_locations(
    spec,
    location_index.empty(),
    cfg,
    progress.noop(),
  )
}

/// Combined entry point that accepts both a `LocationIndex` and a
/// `Reporter`. The CLI uses this so it can show
/// per-stage progress AND surface `path:line:column:` in capability
/// errors at the same time. Library callers that need only one of the
/// two can pass `location_index.empty()` or `progress.noop()`.
pub fn generate_with_progress_and_locations(
  spec: OpenApiSpec(Unresolved),
  index: LocationIndex,
  cfg: Config,
  reporter: Reporter,
) -> Result(GenerationSummary, GenerateError) {
  use prepared <- result.try(prepare_context(spec, cfg, reporter, index))
  let files = generate_all_files(prepared.context, reporter)
  Ok(GenerationSummary(
    files:,
    spec_title: prepared.spec_title,
    warnings: prepared.warnings,
  ))
}

/// Validation-only pipeline: parse → normalize → resolve → capability_check → hoist → validate.
/// Runs the same checks as generate() but skips code generation and file writing.
pub fn validate_only(
  spec: OpenApiSpec(Unresolved),
  cfg: Config,
) -> Result(ValidationSummary, GenerateError) {
  validate_only_with_progress_and_locations(
    spec,
    location_index.empty(),
    cfg,
    progress.noop(),
  )
}

/// Combined `validate_only` entry point that accepts both a
/// `LocationIndex` and a `Reporter`.
pub fn validate_only_with_progress_and_locations(
  spec: OpenApiSpec(Unresolved),
  index: LocationIndex,
  cfg: Config,
  reporter: Reporter,
) -> Result(ValidationSummary, GenerateError) {
  use prepared <- result.try(prepare_context(spec, cfg, reporter, index))
  Ok(ValidationSummary(
    spec_title: prepared.spec_title,
    warnings: prepared.warnings,
  ))
}

/// Pure file generation with per-substage progress events.
///
/// Each substage emits its own `<phase> (took ...)` line via
/// `progress.timed_stage` so a slow phase surfaces against a specific
/// stage rather than the opaque outer render wrapper.
fn generate_all_files(ctx: Context, reporter: Reporter) -> List(GeneratedFile) {
  let common = [
    #("generate types", types.generate),
    #("generate decoders", decoders.generate),
    #("generate encoders", encoders.generate),
    #("generate guards", guards.generate),
  ]
  let server = #("generate server", server.generate)
  let client = #("generate client", client.generate)
  let stages = case context.config(ctx).mode {
    Server -> [server]
    Client -> [client]
    Both -> [server, client]
  }
  use #(label, generate_files) <- list.flat_map(list.append(common, stages))
  progress.timed_stage(reporter:, label:, body: fn() { generate_files(ctx) })
}
