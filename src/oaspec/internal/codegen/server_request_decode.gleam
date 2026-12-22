//// Source text of the expressions the generated router uses to read
//// parameters and form / multipart bodies.

import gleam/bool
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import oaspec/internal/codegen/codec_helpers
import oaspec/internal/codegen/context.{type Context}
import oaspec/internal/codegen/operation_ir
import oaspec/internal/codegen/schema_dispatch
import oaspec/internal/codegen/schema_utils
import oaspec/internal/openapi/spec
import oaspec/internal/util/content_type
import oaspec/internal/util/naming
import oaspec/openapi.{
  type AdditionalProperties, type Resolved, type SchemaRef, Forbidden, Inline,
  ObjectSchema, Reference, Typed, Unspecified, Untyped, Value,
}

/// Expression that case-insensitively parses a string to Bool.
/// Accepts "true"/"True"/"TRUE" etc. as True, everything else as False.
/// Generated clients send `true` / `false`.
const bool_parse_expr =
  "case string.lowercase(v) { \"true\" -> True _ -> False }"

const form_content_type = "application/x-www-form-urlencoded"

const multipart_content_type = "multipart/form-data"

/// A property of a deep-object parameter or of a form / multipart body.
pub type ObjectField {
  ObjectField(
    name: String,
    field_name: String,
    schema_ref: SchemaRef,
    required: Bool,
  )
}

pub type BodyFieldKind {
  BodyFieldUnknown
  BodyFieldString
  BodyFieldInt
  BodyFieldFloat
  BodyFieldBool
  BodyFieldStringArray
  BodyFieldIntArray
  BodyFieldFloatArray
  BodyFieldBoolArray
}

pub fn schema_ref_body_field_kind(
  schema_ref: Option(SchemaRef),
  ctx: Context,
) -> BodyFieldKind {
  case schema_ref {
    Some(schema_ref) -> body_field_kind(schema_ref, ctx)
    None -> BodyFieldUnknown
  }
}

pub fn body_field_kind(schema_ref: SchemaRef, ctx: Context) -> BodyFieldKind {
  case context.resolve_schema_ref(schema_ref, ctx) {
    Ok(openapi.StringSchema(..)) -> BodyFieldString
    Ok(openapi.IntegerSchema(..)) -> BodyFieldInt
    Ok(openapi.NumberSchema(..)) -> BodyFieldFloat
    Ok(openapi.BooleanSchema(..)) -> BodyFieldBool
    Ok(openapi.ArraySchema(items:, ..)) ->
      list_kind(body_field_kind(items, ctx))
    _ -> BodyFieldUnknown
  }
}

fn list_kind(item_kind: BodyFieldKind) -> BodyFieldKind {
  case item_kind {
    BodyFieldString -> BodyFieldStringArray
    BodyFieldInt -> BodyFieldIntArray
    BodyFieldFloat -> BodyFieldFloatArray
    BodyFieldBool -> BodyFieldBoolArray
    BodyFieldUnknown
    | BodyFieldStringArray
    | BodyFieldIntArray
    | BodyFieldFloatArray
    | BodyFieldBoolArray -> BodyFieldUnknown
  }
}

/// The kind of an inline schema with inline items; `BodyFieldUnknown` for
/// anything written as a `$ref`.
fn inline_field_kind(
  schema_ref: Option(SchemaRef),
  ctx: Context,
) -> BodyFieldKind {
  case schema_ref {
    Some(Inline(openapi.ArraySchema(items: Reference(..), ..)))
    | Some(Reference(..))
    | None -> BodyFieldUnknown
    Some(Inline(_) as schema_ref) -> body_field_kind(schema_ref, ctx)
  }
}

/// The kind an optional query parameter is parsed as: a `$ref` is followed
/// for a scalar, so that it gets the same `int.parse` / `float.parse` /
/// boolean parsing as its inline equivalent.
fn query_field_kind(
  schema_ref: Option(SchemaRef),
  ctx: Context,
) -> BodyFieldKind {
  case schema_ref {
    Some(Reference(..) as schema_ref) ->
      case body_field_kind(schema_ref, ctx) {
        BodyFieldInt -> BodyFieldInt
        BodyFieldFloat -> BodyFieldFloat
        BodyFieldBool -> BodyFieldBool
        _ -> BodyFieldUnknown
      }
    Some(Inline(_)) | None -> inline_field_kind(schema_ref, ctx)
  }
}

pub fn body_field_kind_needs_int(kind: BodyFieldKind) -> Bool {
  case kind {
    BodyFieldInt | BodyFieldIntArray -> True
    _ -> False
  }
}

pub fn body_field_kind_needs_float(kind: BodyFieldKind) -> Bool {
  case kind {
    BodyFieldFloat | BodyFieldFloatArray -> True
    _ -> False
  }
}

/// Generate parse expression for a path parameter (already bound as String).
/// Returns a safe expression that does not crash on invalid input.
/// For types that need parsing (int, float, bool, a string enum, a list of
/// numbers, bools or enum items), returns the raw `Result` so the router can wrap it in a
/// case expression that answers 400 on failure. A `$ref` schema is read
/// through to its target, and an array is the `simple` style
/// comma-separated list.
pub fn param_parse_expr(
  var_name: String,
  param: openapi.Parameter(Resolved),
  ctx: Context,
) -> String {
  let split = "string.split(" <> var_name <> ", \",\")"
  let schema_ref = spec.parameter_schema(param)
  case path_param_enum(param, ctx), enum_array_items(schema_ref, ctx) {
    Some(#(type_name, values)), _ ->
      enum_match_result_expr(var_name, type_name, values)
    None, Some(#(type_name, values)) ->
      enum_list_result_expr(split, type_name, values)
    None, None ->
      case schema_ref_body_field_kind(schema_ref, ctx) {
        BodyFieldInt -> "int.parse(" <> var_name <> ")"
        BodyFieldFloat -> "float.parse(" <> var_name <> ")"
        BodyFieldBool ->
          "{ let v = " <> var_name <> " " <> bool_parse_expr <> " }"
        BodyFieldStringArray -> split
        BodyFieldIntArray -> "list.try_map(" <> split <> ", int.parse)"
        BodyFieldFloatArray -> "list.try_map(" <> split <> ", float.parse)"
        BodyFieldBoolArray ->
          "list.map(" <> split <> ", fn(v) { " <> bool_parse_expr <> " })"
        BodyFieldString | BodyFieldUnknown -> var_name
      }
  }
}

/// Return true when the parse expression returns a Result that the router
/// must unwrap. Bool and string params are always safe.
pub fn param_needs_result_unwrap(
  param: openapi.Parameter(Resolved),
  ctx: Context,
) -> Bool {
  use <- bool.guard(
    option.is_some(enum_array_items(spec.parameter_schema(param), ctx)),
    True,
  )
  case path_param_enum(param, ctx) {
    Some(_) -> True
    None ->
      case schema_ref_body_field_kind(spec.parameter_schema(param), ctx) {
        BodyFieldInt
        | BodyFieldFloat
        | BodyFieldIntArray
        | BodyFieldFloatArray -> True
        BodyFieldBool
        | BodyFieldBoolArray
        | BodyFieldString
        | BodyFieldStringArray
        | BodyFieldUnknown -> False
      }
  }
}

fn path_param_enum(
  param: openapi.Parameter(Resolved),
  ctx: Context,
) -> Option(#(String, List(String))) {
  case spec.parameter_schema(param) {
    Some(schema_ref) -> schema_ref_string_enum(schema_ref, ctx)
    None -> None
  }
}

/// Whether the path parameter's parse expression calls into
/// `gleam/string` (a Bool, or a list split on commas).
pub fn path_param_needs_string(
  param: openapi.Parameter(Resolved),
  ctx: Context,
) -> Bool {
  path_param_is_list(param, ctx)
  || schema_ref_body_field_kind(spec.parameter_schema(param), ctx)
  == BodyFieldBool
}

/// Whether the path parameter is a list, whose parse expression calls
/// into `gleam/list`.
pub fn path_param_is_list(
  param: openapi.Parameter(Resolved),
  ctx: Context,
) -> Bool {
  case schema_ref_body_field_kind(spec.parameter_schema(param), ctx) {
    BodyFieldStringArray
    | BodyFieldIntArray
    | BodyFieldFloatArray
    | BodyFieldBoolArray -> True
    BodyFieldInt
    | BodyFieldFloat
    | BodyFieldBool
    | BodyFieldString
    | BodyFieldUnknown -> False
  }
}

/// How the router reads a required query, header or cookie parameter.
pub type RequiredParam {
  /// The value has to parse: the router opens a case on the
  /// `Result`-typed `expr` and binds the parsed value to `binding`.
  Checked(expr: String, binding: String)
  /// The value cannot fail to parse and is used as it is.
  Plain(expr: String)
}

/// `raw` is the name of a variable that the router has already bound to the
/// raw value in an enclosing case expression, so the lookup never
/// `let assert`s. It is the `List(String)` of every occurrence for a query
/// parameter read by `reads_all_occurrences`, and a single String otherwise.
pub fn required_param(
  raw: String,
  param: openapi.Parameter(Resolved),
  ctx: Context,
) -> RequiredParam {
  let schema_ref = spec.parameter_schema(param)
  // Header / cookie arrays are comma-separated in a single string.
  let split = fn(delimiter) {
    "string.split(" <> raw <> ", \"" <> delimiter <> "\")"
  }
  let items = case param.in_, reads_all_occurrences(param) {
    openapi.InQuery, True -> raw
    openapi.InQuery, False ->
      split(operation_ir.delimiter_for_style(param.style))
    openapi.InPath, _ | openapi.InHeader, _ | openapi.InCookie, _ -> split(",")
  }
  let parsed = raw <> "_parsed"
  let parsed_list = raw <> "_parsed_list"
  let trimmed_items = "list.map(" <> items <> ", string.trim)"
  let map_items = fn(item) {
    Plain("list.map(" <> items <> ", fn(item) { " <> item <> " })")
  }
  use <- option.lazy_unwrap(
    option.map(enum_array_items(schema_ref, ctx), fn(enum) {
      Checked(enum_list_result_expr(items, enum.0, enum.1), parsed_list)
    }),
  )
  use <- option.lazy_unwrap(
    option.then(schema_ref, schema_ref_string_enum(_, ctx))
    |> option.map(fn(enum) {
      Checked(enum_match_result_expr(raw, enum.0, enum.1), parsed)
    }),
  )
  case inline_field_kind(schema_ref, ctx) {
    BodyFieldInt -> Checked("int.parse(" <> raw <> ")", parsed)
    BodyFieldFloat -> Checked("float.parse(" <> raw <> ")", parsed)
    BodyFieldIntArray ->
      Checked("list.try_map(" <> trimmed_items <> ", int.parse)", parsed_list)
    BodyFieldFloatArray ->
      Checked("list.try_map(" <> trimmed_items <> ", float.parse)", parsed_list)
    BodyFieldStringArray -> map_items("string.trim(item)")
    BodyFieldBoolArray -> map_items(array_item_bool_parse(True))
    BodyFieldBool ->
      Plain("{ let v = " <> raw <> " " <> bool_parse_expr <> " }")
    BodyFieldString | BodyFieldUnknown -> Plain(raw)
  }
}

/// True when a query parameter is an exploded array, whose value is every
/// occurrence of the key.
pub fn reads_all_occurrences(param: openapi.Parameter(Resolved)) -> Bool {
  case spec.parameter_schema(param) {
    Some(Inline(openapi.ArraySchema(..))) ->
      operation_ir.effective_explode(param)
    _ -> False
  }
}

/// Opening and closing text of the nested case that looks up one required
/// field of a deep-object parameter or a form / multipart body in the
/// `source` dict and binds it to `binding`. A missing or unparseable value
/// falls through to `Error(Nil)`. `trim` trims array items before parsing.
fn required_field_case(
  key: String,
  source: String,
  trim: Bool,
  binding: String,
  schema_ref: SchemaRef,
  ctx: Context,
) -> #(String, String) {
  let lookup = "case dict.get(" <> source <> ", \"" <> key <> "\") { "
  let fail = " _ -> Error(Nil) }"
  let bind = " { Ok(" <> binding <> ") -> "
  let parse_case = fn(parse_expr) {
    #(lookup <> "Ok([v, ..]) -> case " <> parse_expr <> bind, fail <> fail)
  }
  let parse_list_case = fn(parse_item) {
    let item = case trim {
      True -> "string.trim(item)"
      False -> "item"
    }
    #(
      lookup
        <> "Ok(vs) -> case list.try_map(vs, fn(item) { "
        <> parse_item(item)
        <> " })"
        <> bind,
      fail <> fail,
    )
  }
  let let_case = fn(pattern, value_expr) {
    #(
      lookup <> pattern <> " -> { let " <> binding <> " = " <> value_expr <> " ",
      " }" <> fail,
    )
  }
  case schema_ref_string_enum(schema_ref, ctx) {
    Some(#(type_name, values)) ->
      parse_case(enum_match_result_expr("v", type_name, values))
    None ->
      case body_field_kind(schema_ref, ctx) {
        BodyFieldStringArray ->
          case trim {
            True ->
              let_case("Ok(vs)", "list.map(vs, fn(item) { string.trim(item) })")
            False -> let_case("Ok(vs)", "vs")
          }
        BodyFieldIntArray ->
          parse_list_case(fn(item) { "int.parse(" <> item <> ")" })
        BodyFieldFloatArray ->
          parse_list_case(fn(item) { "float.parse(" <> item <> ")" })
        BodyFieldBoolArray -> parse_list_case(bool_result_expr)
        BodyFieldInt -> parse_case("int.parse(v)")
        BodyFieldFloat -> parse_case("float.parse(v)")
        BodyFieldBool -> parse_case(bool_result_expr("v"))
        BodyFieldString | BodyFieldUnknown -> #(
          lookup <> "Ok([" <> binding <> ", ..]) -> ",
          fail,
        )
      }
  }
}

/// `Ok(True)` / `Ok(False)` for `true` / `false` in any case, `Error(Nil)`
/// for any other value of the String expression `value`.
fn bool_result_expr(value: String) -> String {
  "case string.lowercase("
  <> value
  <> ") { \"true\" -> Ok(True) \"false\" -> Ok(False) _ -> Error(Nil) }"
}

/// `Result(Option(T), Nil)` for a value that may be absent: `Ok(None)` when
/// `lookup` does not match `present`, the parsed value in `Some` when
/// `parsed` is `Ok`, and `Error(Nil)` when a present value does not parse.
fn optional_checked_result_expr(
  lookup: String,
  present: String,
  parsed: String,
) -> String {
  "case "
  <> lookup
  <> " { "
  <> present
  <> " -> case "
  <> parsed
  <> " { Ok(value) -> Ok(Some(value)) _ -> Error(Nil) } _ -> Ok(None) }"
}

/// For an optional query, header or cookie parameter that is an array of
/// `$ref` string enum items, the expression of type
/// `Result(Option(List(T)), Nil)` that reads it. A present item that is not
/// one of the enum's values is `Error(Nil)`, which the router answers with
/// 400. `None` for every other parameter.
pub fn optional_checked_param_result_expr(
  param: openapi.Parameter(Resolved),
  ctx: Context,
) -> Option(String) {
  use #(type_name, values) <- option.then(enum_array_items(
    spec.parameter_schema(param),
    ctx,
  ))
  let parse_items = fn(items) {
    enum_list_result_expr(items, type_name, values)
  }
  // A query value is a list of every occurrence; a header or cookie value
  // is one String. A path parameter is always required.
  use #(lookup, multi) <- option.then(case param.in_ {
    openapi.InQuery ->
      Some(#("dict.get(query, \"" <> param.name <> "\")", True))
    openapi.InHeader ->
      Some(#(
        "dict.get(headers, \"" <> string.lowercase(param.name) <> "\")",
        False,
      ))
    openapi.InCookie ->
      Some(#("cookie_lookup(headers, \"" <> param.name <> "\")", False))
    openapi.InPath -> None
  })
  let delim = operation_ir.delimiter_for_style(param.style)
  let #(present, parsed) = case multi {
    True ->
      case operation_ir.effective_explode(param) {
        True -> #("Ok(vs)", parse_items("vs"))
        False -> #(
          "Ok(vs)",
          // An empty item, as in `?picks=` or `?picks=a,`, does not
          // parse, so it answers 400 as it does for a required list.
          parse_items(
            "list.flat_map(vs, fn(v) { string.split(v, \"" <> delim <> "\") })",
          ),
        )
      }
    False -> #("Ok(v)", parse_items("string.split(v, \",\")"))
  }
  Some(optional_checked_result_expr(lookup, present, parsed))
}

/// Wrap the record constructor `constructor` in the nested `cases` so it
/// becomes `Ok(constructor)` only when every case matched.
fn checked_constructor(
  cases: List(#(String, String)),
  constructor: String,
) -> String {
  let opening = cases |> list.map(fn(c) { c.0 }) |> string.concat
  let closing =
    cases |> list.reverse |> list.map(fn(c) { c.1 }) |> string.concat
  opening <> "Ok(" <> constructor <> ")" <> closing
}

/// If `schema_ref` is a `$ref` to a string enum schema, return the
/// generated Gleam type name and the list of enum values (in spec
/// order). Used by query parameter codegen to emit a string→variant
/// match for `$ref`-based enum query parameters.
fn schema_ref_string_enum(
  schema_ref: SchemaRef,
  ctx: Context,
) -> Option(#(String, List(String))) {
  case schema_ref {
    Reference(name: ref_name, ..) ->
      case context.resolve_schema_ref(schema_ref, ctx) {
        Ok(openapi.StringSchema(enum_values: values, ..)) ->
          case values {
            [_, ..] -> Some(#(naming.schema_to_type_name(ref_name), values))
            [] -> None
          }
        _ -> None
      }
    _ -> None
  }
}

/// True when the parameter's schema is a `$ref` to a string enum, or an
/// array of them: the router then refers to the enum's variants in the
/// `types` module.
pub fn parameter_uses_enum_type(
  param: openapi.Parameter(Resolved),
  ctx: Context,
) -> Bool {
  let schema_ref = spec.parameter_schema(param)
  option.is_some(option.then(schema_ref, schema_ref_string_enum(_, ctx)))
  || option.is_some(enum_array_items(schema_ref, ctx))
}

/// Render the inline Gleam expression that converts the String expression
/// `value` into `Result(types.<TypeName><Variant>, Nil)`.
pub fn enum_match_result_expr(
  value: String,
  type_name: String,
  values: List(String),
) -> String {
  enum_match_expr(value, type_name, values, "Ok", "Error(Nil)")
}

fn enum_match_expr(
  value: String,
  type_name: String,
  values: List(String),
  wrapper: String,
  otherwise: String,
) -> String {
  let arms =
    list.map(values, fn(value) {
      "\""
      <> codec_helpers.escape_for_string_literal(value)
      <> "\" -> "
      <> wrapper
      <> "(types."
      <> type_name
      <> naming.to_pascal_case(value)
      <> ") "
    })
  "case "
  <> value
  <> " { "
  <> string.concat(arms)
  <> "_ -> "
  <> otherwise
  <> " }"
}

/// The enum type name and values of an inline array schema whose items are
/// a `$ref` to a string enum. `None` for every other schema.
fn enum_array_items(
  schema_ref: Option(SchemaRef),
  ctx: Context,
) -> Option(#(String, List(String))) {
  case schema_ref {
    Some(Inline(openapi.ArraySchema(items:, ..))) ->
      schema_ref_string_enum(items, ctx)
    _ -> None
  }
}

/// `Result(List(types.<TypeName>), Nil)` for the `List(String)` expression
/// `items`: every item, trimmed, must be one of the enum's `values`.
fn enum_list_result_expr(
  items: String,
  type_name: String,
  values: List(String),
) -> String {
  "list.try_map("
  <> items
  <> ", fn(item) { "
  <> enum_match_result_expr("string.trim(item)", type_name, values)
  <> " })"
}

/// Expression of type `Option(T)` for an optional query, header or cookie
/// parameter.
pub fn optional_param_expr(
  param: openapi.Parameter(Resolved),
  ctx: Context,
) -> String {
  let schema_ref = spec.parameter_schema(param)
  case param.in_ {
    openapi.InQuery ->
      query_optional_expr(
        param.name,
        schema_ref,
        operation_ir.effective_explode(param),
        param.style,
        ctx,
      )
    openapi.InHeader | openapi.InPath ->
      single_value_optional_expr(
        "dict.get(headers, \"" <> string.lowercase(param.name) <> "\")",
        "_",
        schema_ref,
        ctx,
      )
    openapi.InCookie ->
      single_value_optional_expr(
        "cookie_lookup(headers, \"" <> param.name <> "\")",
        "Error(_)",
        schema_ref,
        ctx,
      )
  }
}

/// How many values a lookup returns for one key.
type Occurrences {
  /// The lookup returns every value as a `List(String)`.
  Many
  /// The lookup returns one `String`; a list is comma-separated in it.
  One
}

/// `Option(T)` for a value that may be absent. `miss` is the pattern of the
/// arm for an absent value. Unparseable scalars and unknown enum values
/// are read as `None`; unparseable list items as `0`.
fn optional_value_expr(
  lookup: String,
  occurrences: Occurrences,
  trim_items: Bool,
  miss: String,
  enum: Option(#(String, List(String))),
  kind: BodyFieldKind,
) -> String {
  let #(one_pattern, list_pattern, items) = case occurrences {
    Many -> #("[v, ..]", "vs", "vs")
    One -> #("v", "v", "string.split(v, \",\")")
  }
  let read = fn(pattern, value) {
    "case "
    <> lookup
    <> " { Ok("
    <> pattern
    <> ") -> "
    <> value
    <> " "
    <> miss
    <> " -> None }"
  }
  let read_items = fn(item) {
    read(
      list_pattern,
      "Some(list.map(" <> items <> ", fn(item) { " <> item <> " }))",
    )
  }
  case enum, kind {
    Some(#(type_name, values)), _ ->
      read(one_pattern, enum_match_expr("v", type_name, values, "Some", "None"))
    None, BodyFieldStringArray ->
      case trim_items {
        True -> read_items("string.trim(item)")
        False -> read(list_pattern, "Some(" <> items <> ")")
      }
    None, BodyFieldIntArray ->
      read_items(array_item_number_parse("int", "0", trim_items))
    None, BodyFieldFloatArray ->
      read_items(array_item_number_parse("float", "0.0", trim_items))
    None, BodyFieldBoolArray -> read_items(array_item_bool_parse(trim_items))
    None, BodyFieldInt ->
      read(one_pattern, "{ case int.parse(v) { Ok(n) -> Some(n) _ -> None } }")
    None, BodyFieldFloat ->
      read(
        one_pattern,
        "{ case float.parse(v) { Ok(n) -> Some(n) _ -> None } }",
      )
    None, BodyFieldBool -> read(one_pattern, "Some(" <> bool_parse_expr <> ")")
    None, BodyFieldString | None, BodyFieldUnknown ->
      read(one_pattern, "Some(v)")
  }
}

/// Parse expression for a numeric array item, with optional trimming.
/// Uses a case expression instead of `let assert` to avoid panicking on
/// malformed input — bad values fall back to zero.
fn array_item_number_parse(module: String, zero: String, trim: Bool) -> String {
  let parse = fn(item) {
    "case "
    <> module
    <> ".parse("
    <> item
    <> ") { Ok(n) -> n _ -> "
    <> zero
    <> " }"
  }
  case trim {
    True -> "let trimmed = string.trim(item) " <> parse("trimmed")
    False -> parse("item")
  }
}

/// Parse expression for array items: bool, with optional trimming.
fn array_item_bool_parse(trim: Bool) -> String {
  case trim {
    True -> "let v = string.trim(item) " <> bool_parse_expr
    False -> "let v = item " <> bool_parse_expr
  }
}

/// Expression for an optional query parameter or deep-object property.
fn query_optional_expr(
  key: String,
  schema_ref: Option(SchemaRef),
  explode: Bool,
  style: Option(openapi.ParameterStyle),
  ctx: Context,
) -> String {
  let lookup = "dict.get(query, \"" <> key <> "\")"
  // A parameter that is not exploded has its items in one delimited value.
  // Every occurrence is accepted (`?tags=a&tags=b` keeps `b`), and the empty
  // strings produced by empty input or trailing delimiters are filtered
  // out, so `?tags=` is `Some([])`, not `Some([""])`.
  let read_delimited = fn(convert) {
    "case "
    <> lookup
    <> " { Ok(vs) -> Some(vs |> list.flat_map(fn(v) { string.split(v, \""
    <> operation_ir.delimiter_for_style(style)
    <> "\") }) |> "
    <> convert
    <> ") _ -> None }"
  }
  let parse_items = fn(module) {
    read_delimited(
      "list.filter_map(fn(item) { let trimmed = string.trim(item) case trimmed { \"\" -> Error(Nil) _ -> "
      <> module
      <> ".parse(trimmed) } })",
    )
  }
  case explode, inline_field_kind(schema_ref, ctx) {
    False, BodyFieldStringArray ->
      read_delimited(
        "list.map(string.trim) |> list.filter(fn(s) { s != \"\" })",
      )
    False, BodyFieldIntArray -> parse_items("int")
    False, BodyFieldFloatArray -> parse_items("float")
    False, BodyFieldBoolArray ->
      read_delimited(
        "list.filter(fn(s) { string.trim(s) != \"\" }) |> list.map(fn(item) { "
        <> array_item_bool_parse(True)
        <> " })",
      )
    _, _ ->
      optional_value_expr(
        lookup,
        Many,
        True,
        "_",
        option.then(schema_ref, schema_ref_string_enum(_, ctx)),
        query_field_kind(schema_ref, ctx),
      )
  }
}

/// Expression for an optional value whose lookup returns a single String.
fn single_value_optional_expr(
  lookup: String,
  miss: String,
  schema_ref: Option(SchemaRef),
  ctx: Context,
) -> String {
  optional_value_expr(
    lookup,
    One,
    True,
    miss,
    option.then(schema_ref, schema_ref_string_enum(_, ctx)),
    inline_field_kind(schema_ref, ctx),
  )
}

/// Expression for an optional form / multipart body field, looked up in the
/// dict named `source`.
fn body_optional_expr(
  key: String,
  source: String,
  trim_items: Bool,
  schema_ref: SchemaRef,
  ctx: Context,
) -> String {
  optional_value_expr(
    "dict.get(" <> source <> ", \"" <> key <> "\")",
    Many,
    trim_items,
    "_",
    schema_ref_string_enum(schema_ref, ctx),
    body_field_kind(schema_ref, ctx),
  )
}

fn deep_object_fields(
  param: openapi.Parameter(Resolved),
  ctx: Context,
) -> List(ObjectField) {
  case spec.parameter_schema(param) {
    Some(schema_ref) -> object_fields(schema_ref, ctx)
    None -> []
  }
}

/// The properties of a deep-object query parameter, or nothing for any
/// other parameter.
pub fn deep_object_param_fields(
  param: openapi.Parameter(Resolved),
  ctx: Context,
) -> List(ObjectField) {
  use <- bool.guard(!operation_ir.is_deep_object_param(param, ctx), [])
  deep_object_fields(param, ctx)
}

fn deep_object_type_name(
  param: openapi.Parameter(Resolved),
  op_id: String,
) -> String {
  case spec.parameter_schema(param) {
    Some(Reference(name:, ..)) -> "types." <> naming.schema_to_type_name(name)
    _ ->
      "types."
      <> naming.schema_to_type_name(op_id)
      <> "Param"
      <> naming.to_pascal_case(param.name)
  }
}

/// True when the deep-object parameter has a required property, so the
/// router must look it up into a Result and answer 400 when it is missing
/// or does not parse.
pub fn deep_object_has_required_properties(
  param: openapi.Parameter(Resolved),
  ctx: Context,
) -> Bool {
  list.any(deep_object_fields(param, ctx), fn(field) { field.required })
}

/// Expression of type `Result(T, Nil)` (or `Result(Option(T), Nil)` for an
/// optional parameter) that builds the deep-object record. The router binds
/// it and answers 400 on `Error`.
pub fn deep_object_result_expr(
  param: openapi.Parameter(Resolved),
  op_id: String,
  ctx: Context,
) -> String {
  let cases =
    deep_object_fields(param, ctx)
    |> list.filter(fn(field) { field.required })
    |> list.map(fn(field) {
      required_field_case(
        param.name <> "[" <> field.name <> "]",
        "query",
        True,
        deep_object_binding(field),
        field.schema_ref,
        ctx,
      )
    })
  let result = checked_constructor(cases, deep_object_expr(param, op_id, ctx))
  case param.required {
    True -> result
    False -> result_when_present(deep_object_presence_check(param, ctx), result)
  }
}

/// `Ok(None)` when `is_present` is False, and the value of `result` in
/// `Some` otherwise.
fn result_when_present(is_present: String, result: String) -> String {
  "case "
  <> is_present
  <> " { True -> case "
  <> result
  <> " { Ok(value) -> Ok(Some(value)) _ -> Error(Nil) } False -> Ok(None) }"
}

/// Plain expression that builds the optional deep-object record when the
/// parameter has no required property.
pub fn deep_object_optional_expr(
  param: openapi.Parameter(Resolved),
  op_id: String,
  ctx: Context,
) -> String {
  "case "
  <> deep_object_presence_check(param, ctx)
  <> " { True -> Some("
  <> deep_object_expr(param, op_id, ctx)
  <> ") False -> None }"
}

fn deep_object_presence_check(
  param: openapi.Parameter(Resolved),
  ctx: Context,
) -> String {
  case deep_object_additional_properties(param, ctx) {
    Untyped -> "deep_object_present_any(query, \"" <> param.name <> "\")"
    Typed(_) | Forbidden | Unspecified ->
      "deep_object_present(query, \""
      <> param.name
      <> "\", "
      <> field_names_literal(deep_object_fields(param, ctx))
      <> ")"
  }
}

/// The wire names of `fields` as a Gleam list of string literals.
fn field_names_literal(fields: List(ObjectField)) -> String {
  let names = list.map(fields, fn(field) { "\"" <> field.name <> "\"" })
  "[" <> string.join(names, ", ") <> "]"
}

fn deep_object_binding(field: ObjectField) -> String {
  "deep_" <> field.field_name
}

/// Record constructor for the deep-object parameter. Required properties
/// are read from the `deep_<field>` variables that `deep_object_result_expr`
/// binds; optional ones are looked up inline.
pub fn deep_object_expr(
  param: openapi.Parameter(Resolved),
  op_id: String,
  ctx: Context,
) -> String {
  let fields = deep_object_fields(param, ctx)
  let arguments =
    list.map(fields, fn(field) {
      let value = case field.required {
        True -> deep_object_binding(field)
        False ->
          query_optional_expr(
            param.name <> "[" <> field.name <> "]",
            Some(field.schema_ref),
            True,
            None,
            ctx,
          )
      }
      field.field_name <> ": " <> value
    })
  let additional_properties = case
    deep_object_additional_properties(param, ctx)
  {
    // Forbidden and Unspecified both suppress the generated record's
    // additional_properties field.
    Forbidden | Unspecified -> []
    Untyped -> [
      "additional_properties: coerce_dict(deep_object_additional_properties(query, \""
      <> param.name
      <> "\", "
      <> field_names_literal(fields)
      <> "))",
    ]
    // Typed additional properties need type-specific conversion;
    // use empty dict as fallback until type-aware collection is implemented
    Typed(_) -> ["additional_properties: dict.new()"]
  }
  deep_object_type_name(param, op_id)
  <> "("
  <> string.join(list.append(arguments, additional_properties), ", ")
  <> ")"
}

pub fn deep_object_additional_properties(
  param: openapi.Parameter(Resolved),
  ctx: Context,
) -> AdditionalProperties {
  case spec.parameter_schema(param) {
    Some(schema_ref) -> schema_ref_additional_properties(schema_ref, ctx)
    None -> Forbidden
  }
}

pub fn request_body_uses_form_urlencoded(
  rb: openapi.RequestBody(Resolved),
) -> Bool {
  dict.has_key(rb.content, form_content_type)
}

pub fn request_body_uses_multipart(rb: openapi.RequestBody(Resolved)) -> Bool {
  dict.has_key(rb.content, multipart_content_type)
}

/// An `application/octet-stream` request body is raw
/// bytes, so the router takes `body: BitArray` instead of
/// `body: String`. The single-arm dispatch (no other content types
/// allowed alongside binary) is enforced by the validator.
pub fn operation_uses_octet_stream_body(
  operation: openapi.Operation(Resolved),
) -> Bool {
  case operation.request_body {
    Some(Value(rb)) -> dict.has_key(rb.content, "application/octet-stream")
    _ -> False
  }
}

fn object_fields(schema_ref: SchemaRef, ctx: Context) -> List(ObjectField) {
  case context.resolve_schema_ref(schema_ref, ctx) {
    Ok(ObjectSchema(properties:, required:, ..)) ->
      schema_utils.sorted_entries(properties)
      |> list.map(fn(entry) {
        let #(name, schema_ref) = entry
        ObjectField(
          name:,
          field_name: naming.to_snake_case(name),
          schema_ref:,
          required: list.contains(required, name),
        )
      })
    _ -> []
  }
}

/// The schema of the body's `content_type`, if it has one.
fn body_schema(
  rb: openapi.RequestBody(Resolved),
  content_type: String,
) -> Option(SchemaRef) {
  case dict.get(rb.content, content_type) {
    Ok(media_type) -> media_type.schema
    Error(Nil) -> None
  }
}

fn form_fields(
  rb: openapi.RequestBody(Resolved),
  ctx: Context,
) -> List(ObjectField) {
  body_schema(rb, form_content_type)
  |> option.map(object_fields(_, ctx))
  |> option.unwrap([])
}

/// The fields of a form body, each followed by the fields of the nested
/// object it holds, one level down.
pub fn form_fields_with_nested(
  rb: openapi.RequestBody(Resolved),
  ctx: Context,
) -> List(ObjectField) {
  use field <- list.flat_map(form_fields(rb, ctx))
  [field, ..object_fields(field.schema_ref, ctx)]
}

pub fn form_body_has_nested_object(
  rb: openapi.RequestBody(Resolved),
  ctx: Context,
) -> Bool {
  list.any(form_fields(rb, ctx), fn(field) {
    schema_ref_resolves_to_object(field.schema_ref, ctx)
  })
}

pub fn multipart_fields(
  rb: openapi.RequestBody(Resolved),
  ctx: Context,
) -> List(ObjectField) {
  body_schema(rb, multipart_content_type)
  |> option.map(object_fields(_, ctx))
  |> option.unwrap([])
}

fn schema_ref_resolves_to_object(schema_ref: SchemaRef, ctx: Context) -> Bool {
  case context.resolve_schema_ref(schema_ref, ctx) {
    Ok(ObjectSchema(..)) -> True
    _ -> False
  }
}

fn schema_ref_additional_properties(
  schema_ref: SchemaRef,
  ctx: Context,
) -> AdditionalProperties {
  case context.resolve_schema_ref(schema_ref, ctx) {
    Ok(ObjectSchema(additional_properties:, ..)) -> additional_properties
    _ -> Forbidden
  }
}

/// The argument for the record's additional_properties field, if it has one.
fn additional_properties_argument(
  additional_properties: AdditionalProperties,
) -> String {
  case additional_properties {
    // Forbidden and Unspecified both mean the generated record has no
    // additional_properties field.
    Forbidden | Unspecified -> ""
    Typed(_) | Untyped -> ", additional_properties: dict.new()"
  }
}

/// The record type a form or multipart body is decoded into.
fn body_type_name(schema_ref: SchemaRef, op_id: String) -> String {
  case schema_ref {
    Reference(name:, ..) -> schema_dispatch.component_type(name)
    Inline(ObjectSchema(..)) ->
      schema_dispatch.component_type(op_id) <> "Request"
    Inline(_) -> "String"
  }
}

fn nested_type_name(schema_ref: SchemaRef) -> String {
  case schema_ref {
    Reference(name:, ..) -> schema_dispatch.component_type(name)
    Inline(_) -> "String"
  }
}

/// A record constructor and the nested cases that bind every field that
/// must be checked. Without cases the constructor can be used on its own;
/// `checked_constructor` combines the two otherwise.
type BodyRecord {
  BodyRecord(cases: List(#(String, String)), constructor: String)
}

fn body_record(
  type_name: String,
  fields: List(#(List(#(String, String)), String)),
  additional_properties: AdditionalProperties,
) -> BodyRecord {
  let arguments = list.map(fields, fn(field) { field.1 })
  BodyRecord(
    cases: list.flat_map(fields, fn(field) { field.0 }),
    constructor: type_name
      <> "("
      <> string.join(arguments, ", ")
      <> additional_properties_argument(additional_properties)
      <> ")",
  )
}

/// Form objects nested deeper than this are read as plain values.
const max_form_nesting = 5

fn is_form_object(
  field: ObjectField,
  ctx: Context,
  nesting_depth: Int,
) -> Bool {
  nesting_depth < max_form_nesting
  && schema_ref_resolves_to_object(field.schema_ref, ctx)
}

/// The record of the form object `schema_ref`, whose keys start with
/// `prefix`.
fn form_record(
  type_name: String,
  prefix: String,
  schema_ref: SchemaRef,
  ctx: Context,
  nesting_depth: Int,
) -> BodyRecord {
  body_record(
    type_name,
    list.map(object_fields(schema_ref, ctx), form_field_parts(
      prefix,
      _,
      ctx,
      nesting_depth,
    )),
    schema_ref_additional_properties(schema_ref, ctx),
  )
}

/// One field of a form object: the cases that bind it when it must be
/// checked, and its `field: value` text.
fn form_field_parts(
  prefix: String,
  field: ObjectField,
  ctx: Context,
  nesting_depth: Int,
) -> #(List(#(String, String)), String) {
  let key = case prefix {
    "" -> field.name
    _ -> prefix <> "[" <> field.name <> "]"
  }
  let binding = "body_" <> field.field_name
  let checked = fn(case_) { #([case_], field.field_name <> ": " <> binding) }
  let unchecked = fn(value) { #([], field.field_name <> ": " <> value) }
  use <- bool.lazy_guard(!is_form_object(field, ctx, nesting_depth), fn() {
    case field.required {
      True ->
        checked(required_field_case(
          key,
          "form_body",
          True,
          binding,
          field.schema_ref,
          ctx,
        ))
      False ->
        unchecked(body_optional_expr(
          key,
          "form_body",
          True,
          field.schema_ref,
          ctx,
        ))
    }
  })
  let is_present =
    "form_object_present(form_body, \""
    <> key
    <> "\", "
    <> field_names_literal(object_fields(field.schema_ref, ctx))
    <> ")"
  let record =
    form_record(
      nested_type_name(field.schema_ref),
      key,
      field.schema_ref,
      ctx,
      nesting_depth + 1,
    )
  case record.cases, field.required {
    [], True -> unchecked(record.constructor)
    [], False ->
      unchecked(
        "case "
        <> is_present
        <> " { True -> Some("
        <> record.constructor
        <> ") False -> None }",
      )
    [_, ..], _ -> {
      let result = checked_constructor(record.cases, record.constructor)
      let result = case field.required {
        True -> result
        False -> result_when_present(is_present, result)
      }
      checked(#(
        "case " <> result <> " { Ok(" <> binding <> ") -> ",
        " _ -> Error(Nil) }",
      ))
    }
  }
}

fn form_body_record(
  rb: openapi.RequestBody(Resolved),
  op_id: String,
  ctx: Context,
) -> BodyRecord {
  case body_schema(rb, form_content_type) {
    Some(schema_ref) ->
      form_record(body_type_name(schema_ref, op_id), "", schema_ref, ctx, 0)
    None -> body_record("String", [], Forbidden)
  }
}

fn multipart_body_record(
  rb: openapi.RequestBody(Resolved),
  op_id: String,
  ctx: Context,
) -> BodyRecord {
  let schema_ref = body_schema(rb, multipart_content_type)
  let fields =
    list.map(multipart_fields(rb, ctx), fn(field) {
      let binding = "body_" <> field.field_name
      case field.required {
        True -> #(
          [
            required_field_case(
              field.name,
              "multipart_body",
              False,
              binding,
              field.schema_ref,
              ctx,
            ),
          ],
          field.field_name <> ": " <> binding,
        )
        False -> #(
          [],
          field.field_name
            <> ": "
            <> body_optional_expr(
            field.name,
            "multipart_body",
            False,
            field.schema_ref,
            ctx,
          ),
        )
      }
    })
  case schema_ref {
    Some(schema_ref) ->
      body_record(
        body_type_name(schema_ref, op_id),
        fields,
        schema_ref_additional_properties(schema_ref, ctx),
      )
    None -> body_record("String", [], Forbidden)
  }
}

/// The record of a body whose only content type is a form or multipart one.
fn single_body_record(
  rb: openapi.RequestBody(Resolved),
  op_id: String,
  ctx: Context,
) -> Option(BodyRecord) {
  case dict.keys(rb.content) {
    [name] ->
      case content_type.from_string(name) {
        content_type.FormUrlEncoded -> Some(form_body_record(rb, op_id, ctx))
        content_type.MultipartFormData ->
          Some(multipart_body_record(rb, op_id, ctx))
        content_type.ApplicationJson
        | content_type.TextPlain
        | content_type.ApplicationOctetStream
        | content_type.ApplicationXml
        | content_type.TextXml
        | content_type.Wildcard
        | content_type.UnsupportedContentType(_) -> None
      }
    _ -> None
  }
}

/// For a form-urlencoded or multipart body with a field that must be
/// checked, an expression of type `Result(T, Nil)` (`Result(Option(T), Nil)`
/// for an optional body) that builds the body record. The router binds it
/// and answers 400 on `Error`. `None` for every other body.
pub fn checked_body_result_expr(
  rb: openapi.RequestBody(Resolved),
  op_id: String,
  ctx: Context,
) -> Option(String) {
  case single_body_record(rb, op_id, ctx) {
    None | Some(BodyRecord(cases: [], ..)) -> None
    Some(BodyRecord(cases:, constructor:)) -> {
      let result = checked_constructor(cases, constructor)
      Some(case rb.required {
        True -> result
        False ->
          "case body { \"\" -> Ok(None) _ -> case "
          <> result
          <> " { Ok(value) -> Ok(Some(value)) _ -> Error(Nil) } }"
      })
    }
  }
}

pub fn query_schema_needs_string(schema_ref: Option(SchemaRef)) -> Bool {
  case schema_ref {
    Some(Inline(openapi.ArraySchema(..))) -> True
    Some(Inline(openapi.BooleanSchema(..))) -> True
    _ -> False
  }
}

/// Whether reading a parameter of this schema calls `int.parse`.
pub fn query_schema_needs_int(
  schema_ref: Option(SchemaRef),
  ctx: Context,
) -> Bool {
  body_field_kind_needs_int(query_field_kind(schema_ref, ctx))
}

/// Whether reading a parameter of this schema calls `float.parse`.
pub fn query_schema_needs_float(
  schema_ref: Option(SchemaRef),
  ctx: Context,
) -> Bool {
  body_field_kind_needs_float(query_field_kind(schema_ref, ctx))
}

/// Generate the body decode expression for a request body that is not
/// checked first (see `checked_body_result_expr`) and is not required JSON,
/// which the router decodes into `decoded_body` before it builds the
/// request.
pub fn generate_body_decode_expr(
  rb: openapi.RequestBody(Resolved),
  op_id: String,
  ctx: Context,
) -> String {
  let body = case single_body_record(rb, op_id, ctx) {
    Some(record) -> record.constructor
    None -> "body"
  }
  case dict.to_list(rb.content), rb.required {
    [#(name, media_type)], False ->
      case content_type.from_string(name) {
        content_type.ApplicationJson ->
          "case body { \"\" -> None _ -> { case "
          <> json_body_decode_expr(media_type.schema, op_id)
          <> " { Ok(decoded) -> Some(decoded) _ -> None } } }"
        _ -> "case body { \"\" -> None _ -> Some(" <> body <> ") }"
      }
    _, False -> "case body { \"\" -> None _ -> Some(" <> body <> ") }"
    _, True -> body
  }
}

/// The call that decodes a JSON body of the given schema.
pub fn json_body_decode_expr(
  schema_ref: Option(SchemaRef),
  op_id: String,
) -> String {
  let name = case schema_ref {
    Some(Reference(name:, ..)) -> naming.to_snake_case(name)
    Some(Inline(_)) | None -> naming.to_snake_case(op_id) <> "_request_body"
  }
  "decode.decode_" <> name <> "(body)"
}
