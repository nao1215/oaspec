//// Gleam names for properties, parameters and enum values whose converted
//// names would collide. Only the Gleam side is renamed; the wire names stay
//// as the document has them.
////
//// operationId / function-name collisions are not handled here:
//// `oaspec/internal/codegen/validate.gleam` reports them as errors, because a
//// silent rename would change the generated public API without telling the
//// user.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import oaspec/internal/util/naming
import oaspec/openapi

/// Given a list of original property names (JSON wire names), return a list
/// of deduped snake_case Gleam field names. The returned list is parallel
/// to the input: result[i] is the Gleam name for input[i].
pub fn dedup_property_names(prop_names: List(String)) -> List(String) {
  let snake_names = list.map(prop_names, naming.to_snake_case)
  deduplicate_strings(snake_names)
}

/// Given the parameters of a single operation, return a parallel list of
/// deduped snake_case Gleam field names. Parameters whose wire names map to
/// the same snake_case field (e.g. `id` in path AND `id` in query) get the
/// same `_2`/`_3` suffix treatment used for property names. The reserved
/// label `body` is taken first so a parameter literally named `body` is
/// renamed instead of clashing with the request type's body field.
///
/// The function is order-sensitive: the first occurrence keeps its base
/// snake_case form, later occurrences get the suffix. Pass the parameters
/// in the same order the spec lists them so type emission, server dispatch,
/// and client builder agree on the final field name.
pub fn dedup_param_field_names(
  params: List(openapi.Parameter(stage)),
) -> List(String) {
  let snake_names =
    list.map(params, fn(p) { avoid_module_alias(naming.to_snake_case(p.name)) })
  // Reserve every local the generated client function binds (`path`
  // for the URL template, `query` for the form-style key/value list,
  // `headers`, plus the request-record `body`). A parameter literally
  // named `path` would otherwise shadow the URL local and break the
  // pattern-match shape downstream.
  let reserved = ["body", "path", "query", "headers"]
  let with_reserved = list.append(reserved, snake_names)
  case deduplicate_strings(with_reserved) {
    [_, _, _, _, ..rest] -> rest
    _ -> []
  }
}

/// Module names the generated client (and server) bodies refer to as
/// `module.member`. A parameter bound under one of these names would shadow
/// the module (`http.Get`, `transport.Request`, `list.reverse(query)`) and
/// the generated code would not compile, so such a parameter gets a
/// trailing underscore, the same escape `naming` uses for keywords.
const generated_module_aliases = [
  "bool", "decode", "dyn_decode", "encode", "float", "guards", "http", "int",
  "json", "list", "option", "request_types", "response_types", "result",
  "string", "transport", "types", "uri",
]

/// `name`, with an underscore when it is one of those modules.
pub fn avoid_module_alias(name: String) -> String {
  use <- bool.guard(!list.contains(generated_module_aliases, name), name)
  name <> "_"
}

/// Given a list of original enum values (JSON wire values), return a list
/// of deduped PascalCase Gleam variant suffixes. The returned list is
/// parallel to the input. Uses the bare-digit tail (`Foo`, `Foo2`, …)
/// because PascalCase names cannot legally carry an underscore in a
/// Gleam type-variant identifier.
pub fn dedup_enum_variants(enum_values: List(String)) -> List(String) {
  let pascal_names = list.map(enum_values, naming.to_pascal_case)
  deduplicate_strings_with_separator(pascal_names, "")
}

/// Deduplicate a list of strings by appending `_2`, `_3`, … for
/// duplicates (snake_case identifiers).
fn deduplicate_strings(names: List(String)) -> List(String) {
  deduplicate_strings_with_separator(names, "_")
}

/// Shared dedup driver. The separator goes between the base name and
/// the numeric suffix; pass `_` for snake_case fields and `""` for
/// PascalCase variants. Skips any name that already appears elsewhere
/// in the input and any suffix this call has already handed out, so
/// the output has no collisions in either direction.
fn deduplicate_strings_with_separator(
  names: List(String),
  separator: String,
) -> List(String) {
  let input_names =
    list.fold(names, dict.new(), fn(acc, name) { dict.insert(acc, name, True) })
  let #(result_rev, _) =
    list.fold(names, #([], dict.new()), fn(acc, name) {
      let #(result, claimed) = acc
      case dict.has_key(claimed, name) {
        False -> #([name, ..result], dict.insert(claimed, name, True))
        True -> {
          let unique_name =
            next_unique_name(name, input_names, claimed, 2, separator)
          #([unique_name, ..result], dict.insert(claimed, unique_name, True))
        }
      }
    })
  list.reverse(result_rev)
}

/// Pick the first `base<separator><n>` candidate that collides neither
/// with another literal input name nor with a name this call has
/// already minted.
fn next_unique_name(
  base: String,
  input_names: Dict(String, Bool),
  claimed: Dict(String, Bool),
  suffix: Int,
  separator: String,
) -> String {
  let candidate = base <> separator <> int.to_string(suffix)
  case
    dict.has_key(input_names, candidate) || dict.has_key(claimed, candidate)
  {
    True -> next_unique_name(base, input_names, claimed, suffix + 1, separator)
    False -> candidate
  }
}
