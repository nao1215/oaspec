//// `yay` → diagnostic bridge. Turns extractor and selector failures
//// from the `yay` YAML library into the project's `Diagnostic` type
//// via the pure `parser_error.missing_field_with_hint` helper.
////
//// Split out of `parser_error` so the diagnostic-assembly logic itself
//// stays target-neutral and only the yay-specific detail extraction
//// carries the BEAM coupling.

import gleam/int
import gleam/result
import oaspec/internal/openapi/location_index.{type LocationIndex}
import oaspec/internal/openapi/parser_error
import oaspec/openapi.{type Diagnostic}
import yay

/// Extract the required string `field` of the object at `path`.
pub fn require_string(
  node: yay.Node,
  path: String,
  field: String,
  index: LocationIndex,
) -> Result(String, Diagnostic) {
  use error <- result.map_error(yay.extract_string(node, field))
  parser_error.missing_field_with_hint(
    detail: yay.extraction_error_to_string(error),
    path:,
    field:,
    location: location_index.lookup_field(index, path, field),
  )
}

/// Select the required child `field` of the object at `path`. The
/// selector error isn't meaningful to users, but we still thread it into
/// the diagnostic's hint rather than discarding it outright.
pub fn require_node(
  node: yay.Node,
  path: String,
  field: String,
  index: LocationIndex,
) -> Result(yay.Node, Diagnostic) {
  use error <- result.map_error(yay.select_sugar(from: node, selector: field))
  let detail = case error {
    yay.NodeNotFound(at:) ->
      "selector resolved up to segment " <> int.to_string(at)
    yay.SelectorParseError -> "selector parse error"
  }
  parser_error.missing_field_with_hint(
    detail:,
    path:,
    field:,
    location: location_index.lookup_field(index, path, field),
  )
}
