//// yay → JsonValue bridge helpers used by the parsing layer.
////
//// Split out of `oaspec/internal/openapi/value` so the JsonValue type itself
//// stays target-neutral (pure Gleam, no yay/BEAM dependency) and only the
//// extraction helpers that touch yay nodes carry the BEAM-only coupling.

import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import oaspec/openapi.{
  type JsonValue, JsonArray, JsonBool, JsonFloat, JsonInt, JsonNull, JsonObject,
  JsonString,
}
import yay

/// Convert a yay.Node to a JsonValue.
fn from_node(node: yay.Node) -> JsonValue {
  case node {
    yay.NodeNil -> JsonNull
    yay.NodeStr(value) -> JsonString(value)
    yay.NodeBool(value) -> JsonBool(value)
    yay.NodeInt(value) -> JsonInt(value)
    yay.NodeFloat(value) -> JsonFloat(value)
    yay.NodeSeq(items) -> JsonArray(list.map(items, from_node))
    yay.NodeMap(entries) ->
      string_entries(entries)
      |> list.map(fn(entry) { #(entry.0, from_node(entry.1)) })
      |> dict.from_list
      |> JsonObject
  }
}

/// Try to extract a JsonValue from a node at a given key.
/// Returns None if the key is absent or nil.
pub fn extract_optional(node: yay.Node, key: String) -> Option(JsonValue) {
  case yay.select_sugar(from: node, selector: key) {
    Ok(yay.NodeNil) -> None
    Ok(child) -> Some(from_node(child))
    // nolint: thrown_away_error -- yay.SelectorError here only signals absent/mismatched key; absence is represented as None
    Error(_) -> None
  }
}

/// Extract an optional bool, collapsing yay's
/// `Result(Option(Bool), _)` into a plain `Option(Bool)`.
pub fn optional_bool(node: yay.Node, key: String) -> Option(Bool) {
  case yay.extract_optional_bool(node, key) {
    Ok(value) -> value
    // nolint: thrown_away_error -- yay extractor errors collapse to "absent" for these helpers; the explicit Diagnostic surface is a separate concern handled elsewhere
    Error(_) -> None
  }
}

/// Extract an optional string, collapsing yay's nested result/option.
pub fn optional_string(node: yay.Node, key: String) -> Option(String) {
  case yay.extract_optional_string(node, key) {
    Ok(value) -> value
    // nolint: thrown_away_error -- absence is the only meaningful outcome here; see optional_bool
    Error(_) -> None
  }
}

/// Extract an optional int, collapsing yay's nested result/option.
pub fn optional_int(node: yay.Node, key: String) -> Option(Int) {
  case yay.extract_optional_int(node, key) {
    Ok(value) -> value
    // nolint: thrown_away_error -- absence is the only meaningful outcome here; see optional_bool
    Error(_) -> None
  }
}

/// Extract an optional float, collapsing yay's nested result/option.
pub fn optional_float(node: yay.Node, key: String) -> Option(Float) {
  case yay.extract_optional_float(node, key) {
    Ok(value) -> value
    // nolint: thrown_away_error -- absence is the only meaningful outcome here; see optional_bool
    Error(_) -> None
  }
}

/// Extract a bool with a default. Replaces the very common
/// `extract_optional_bool |> result.unwrap(None) |> option.unwrap(default)`
/// chain.
pub fn bool_default(node: yay.Node, key: String, default: Bool) -> Bool {
  option.unwrap(optional_bool(node, key), default)
}

/// Extract a string with a default.
pub fn string_default(node: yay.Node, key: String, default: String) -> String {
  option.unwrap(optional_string(node, key), default)
}

/// Extract a dict of JsonValues from a node at a given key.
/// Returns empty dict if key is absent.
pub fn extract_map(node: yay.Node, key: String) -> Dict(String, JsonValue) {
  use _name, value <- map_entries(node, key)
  from_node(value)
}

/// Extract a list of strings, or `[]` when the key is absent or holds
/// anything else.
pub fn string_list(node: yay.Node, key: String) -> List(String) {
  case yay.extract_string_list(node, key) {
    Ok(values) -> values
    // nolint: thrown_away_error -- absence is the only meaningful outcome here; see optional_bool
    Error(_) -> []
  }
}

/// Parse the node at `key`, or return None when the key is absent.
pub fn try_optional(
  node: yay.Node,
  key: String,
  parse: fn(yay.Node) -> Result(a, error),
) -> Result(Option(a), error) {
  case yay.select_sugar(from: node, selector: key) {
    Ok(child) -> parse(child) |> result.map(Some)
    // nolint: thrown_away_error -- yay.SelectorError here only signals an absent key
    Error(_) -> Ok(None)
  }
}

/// Convert every string-keyed entry of the map at `key`. Returns an empty
/// dict when the key is absent or does not hold a map.
pub fn map_entries(
  node: yay.Node,
  key: String,
  convert: fn(String, yay.Node) -> a,
) -> Dict(String, a) {
  case yay.select_sugar(from: node, selector: key) {
    Ok(yay.NodeMap(entries)) ->
      string_entries(entries)
      |> list.map(fn(entry) { #(entry.0, convert(entry.0, entry.1)) })
      |> dict.from_list
    _ -> dict.new()
  }
}

/// Like `map_entries`, stopping at the first entry that fails to parse.
pub fn try_map_entries(
  node: yay.Node,
  key: String,
  parse: fn(String, yay.Node) -> Result(a, error),
) -> Result(Dict(String, a), error) {
  case yay.select_sugar(from: node, selector: key) {
    Ok(yay.NodeMap(entries)) -> try_dict(string_entries(entries), parse)
    _ -> Ok(dict.new())
  }
}

/// Build a dict by parsing entries in order, stopping at the first failure.
pub fn try_dict(
  entries: List(#(String, yay.Node)),
  parse: fn(String, yay.Node) -> Result(a, error),
) -> Result(Dict(String, a), error) {
  use parsed, #(key, node) <- list.try_fold(entries, dict.new())
  use value <- result.map(parse(key, node))
  dict.insert(parsed, key, value)
}

/// The entries of a map whose key is a string.
pub fn string_entries(
  entries: List(#(yay.Node, yay.Node)),
) -> List(#(String, yay.Node)) {
  list.filter_map(entries, fn(entry) {
    case entry {
      #(yay.NodeStr(key), node) -> Ok(#(key, node))
      _ -> Error(Nil)
    }
  })
}
