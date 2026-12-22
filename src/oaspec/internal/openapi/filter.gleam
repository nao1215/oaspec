//// Subset filter for the OpenAPI generation pipeline.
////
//// Applies the user's `include:` config (`tags` and / or `paths`)
//// to a Resolved OpenApiSpec by keeping only operations whose tag
//// list intersects `include.tags` OR whose path matches one of
//// `include.paths`. Paths whose every operation gets dropped are
//// removed from `spec.paths`. Components, webhooks, security
//// schemes, and other top-level fields are left untouched —
//// component pruning is a separate optimisation.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import oaspec/config.{type Include}
import oaspec/internal/config_check
import oaspec/internal/openapi/operations
import oaspec/openapi.{
  type OpenApiSpec, type Operation, type PathItem, type Resolved, OpenApiSpec,
  PathItem, Ref, Value,
}

/// Apply the include filter to a Resolved spec. When the filter is
/// empty (`include_is_empty == True`), the spec is returned
/// unchanged. Otherwise paths are walked, each operation is checked
/// against tag and path criteria, and operations / paths that fail
/// are dropped.
pub fn apply(
  spec: OpenApiSpec(Resolved),
  include: Include,
) -> OpenApiSpec(Resolved) {
  use <- bool.guard(config_check.include_is_empty(include), spec)
  let paths = {
    use path, ref_or_item <- dict_filter_map(spec.paths)
    case ref_or_item {
      Value(item) -> {
        let item = filter_path_item(path, item, include)
        case operations.path_item_operations(item) {
          [] -> Error(Nil)
          [_, ..] -> Ok(Value(item))
        }
      }
      // Resolve eliminates `Ref(_)` before this filter runs; if one
      // somehow survives we leave it alone rather than silently
      // dropping it, which would mask a deeper bug.
      Ref(_) -> Ok(ref_or_item)
    }
  }
  OpenApiSpec(..spec, paths:)
}

fn dict_filter_map(
  entries: Dict(key, a),
  transform: fn(key, a) -> Result(b, Nil),
) -> Dict(key, b) {
  dict.fold(entries, dict.new(), fn(kept, key, value) {
    case transform(key, value) {
      Ok(value) -> dict.insert(kept, key, value)
      Error(Nil) -> kept
    }
  })
}

fn filter_path_item(
  path: String,
  item: PathItem(Resolved),
  include: Include,
) -> PathItem(Resolved) {
  let filter_operation = option.then(_, fn(operation) {
    case keep_operation(path, operation, include) {
      True -> Some(operation)
      False -> None
    }
  })
  PathItem(
    ..item,
    get: filter_operation(item.get),
    post: filter_operation(item.post),
    put: filter_operation(item.put),
    delete: filter_operation(item.delete),
    patch: filter_operation(item.patch),
    head: filter_operation(item.head),
    options: filter_operation(item.options),
    trace: filter_operation(item.trace),
  )
}

fn keep_operation(
  path: String,
  operation: Operation(Resolved),
  include: Include,
) -> Bool {
  // OR semantics across the two axes: an operation passes if its
  // tags intersect `include.tags` OR its path matches one of
  // `include.paths`. An empty axis matches nothing; with both empty
  // `apply` returns the spec as it is.
  tags_match(operation.tags, include.tags) || path_matches(path, include.paths)
}

fn tags_match(op_tags: List(String), include_tags: List(String)) -> Bool {
  list.any(op_tags, fn(t) { list.contains(include_tags, t) })
}

/// Match a path string against a list of include patterns. A pattern
/// ending in `/**` matches any path that has the prefix-up-to-`/**`
/// followed by a `/` segment. Otherwise the pattern is compared by
/// exact equality.
fn path_matches(path: String, patterns: List(String)) -> Bool {
  list.any(patterns, fn(pattern) {
    case string.ends_with(pattern, "/**") {
      // Drop the trailing `**` and require the path to extend the
      // remaining `<prefix>/`, so `/repos/**` matches `/repos/foo` but
      // not `/repository`.
      True -> string.starts_with(path, string.drop_end(pattern, 2))
      False -> path == pattern
    }
  })
}
