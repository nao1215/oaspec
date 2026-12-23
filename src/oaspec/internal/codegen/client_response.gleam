import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import oaspec/internal/codegen/schema_utils
import oaspec/internal/util/content_type
import oaspec/internal/util/http
import oaspec/internal/util/naming
import oaspec/internal/util/string_extra as se
import oaspec/openapi.{
  type Resolved, type SchemaRef, AllOfSchema, AnyOfSchema, ArraySchema,
  BooleanSchema, Inline, IntegerSchema, NumberSchema, ObjectSchema, OneOfSchema,
  Reference, StringSchema,
}

/// The `default` response branch must capture the actual
/// runtime status code so the decoded `XxxResponseDefault(...)`
/// variant can carry it through to the caller. For all non-default
/// branches the case pattern is the matched status int (or guard
/// expression for `2xx` ranges); the default branch binds `status`
/// instead of using `_` so the variant constructor can pass it on.
fn status_branch_pattern(status_code: openapi.HttpStatusCode) -> String {
  case status_code {
    openapi.DefaultStatus -> "status"
    _ -> http.status_code_to_int_pattern(status_code)
  }
}

/// The expression that builds the response variant. The `default` variant
/// takes the runtime status first, then every variant takes its body, if
/// any, and its headers record, if any.
fn variant_expr(
  variant_name: String,
  status_code: openapi.HttpStatusCode,
  body: Option(String),
  headers: Option(HeadersRecord),
) -> String {
  let status = case status_code {
    openapi.DefaultStatus -> Some("status")
    openapi.Status(_) | openapi.StatusRange(_) -> None
  }
  let headers = option.map(headers, fn(headers) { headers.record_expr })
  case option.values([status, body, headers]) {
    [] -> variant_name
    arguments -> variant_name <> "(" <> string.join(arguments, ", ") <> ")"
  }
}

/// Assembled response-headers record. Tracks both the
/// pre-statements (let bindings or `use` chains that extract each
/// header field from `resp.headers`) and the final constructor
/// expression that references those bound names.
///
/// Required headers and parse-required typed headers (Int / Float /
/// Bool) emit `use ... <- result.try(...)` so a missing or
/// unparseable header short-circuits with
/// `Error(InvalidResponse(detail: ...))`. Optional headers emit a
/// plain `let`, defaulting to `None` when the lookup or parse fails.
type HeadersRecord {
  HeadersRecord(pre_statements: List(String), record_expr: String)
}

/// Generate the branch of one declared response. Emits an arm of the
/// `case resp.status { ... }` ladder inside a generated
/// `decode_<op>_response` function.
///
/// Body extraction is performed before decoding: text-shaped responses
/// extract via `text_body(resp.body)` and binary responses via
/// `bytes_body(resp.body)`. Both helpers return `ClientError` values so
/// the caller can short-circuit with `use`. A response with several
/// content types carries the raw text body.
pub fn generate_response(
  sb: se.StringBuilder,
  op_id: String,
  status_code: openapi.HttpStatusCode,
  response: openapi.Response(Resolved),
) -> se.StringBuilder {
  let variant_name =
    "response_types."
    <> naming.schema_to_type_name(op_id)
    <> "Response"
    <> http.status_code_suffix(status_code)
  let headers = build_headers_record(variant_name, response)
  let variant = variant_expr(variant_name, status_code, _, headers)
  let text = "use text <- result.try(text_body(resp.body))"
  case dict.to_list(response.content) {
    [] | [#(_, openapi.MediaType(schema: None, ..))] ->
      branch(sb, status_code, [], headers, ["Ok(" <> variant(None) <> ")"])
    [_, _, ..] ->
      branch(sb, status_code, [text], headers, [
        "Ok(" <> variant(Some("text")) <> ")",
      ])
    [#(name, openapi.MediaType(schema: Some(schema_ref), ..))] ->
      case content_type.from_string(name) {
        content_type.ApplicationOctetStream | content_type.Wildcard ->
          branch(
            sb,
            status_code,
            ["use bytes <- result.try(bytes_body(resp.body))"],
            headers,
            ["Ok(" <> variant(Some("bytes")) <> ")"],
          )
        content_type.TextPlain
        | content_type.ApplicationXml
        | content_type.TextXml ->
          branch(sb, status_code, [text], headers, [
            "Ok(" <> variant(Some("text")) <> ")",
          ])
        content_type.ApplicationJson
        | content_type.MultipartFormData
        | content_type.FormUrlEncoded
        | content_type.UnsupportedContentType(_) ->
          branch(sb, status_code, [text], headers, [
            "case "
              <> get_response_decode_expr(schema_ref, op_id, status_code)
              <> " {",
            "  Ok(decoded) -> Ok(" <> variant(Some("decoded")) <> ")",
            "  Error(_) -> Error(DecodeFailure(detail: \"Failed to decode response body\"))",
            "}",
          ])
      }
  }
}

/// Emit one arm: the statements that extract the body, those that extract
/// the headers, then the result. A single expression goes on the arm's own
/// line.
fn branch(
  sb: se.StringBuilder,
  status_code: openapi.HttpStatusCode,
  extract_body: List(String),
  headers: Option(HeadersRecord),
  result: List(String),
) -> se.StringBuilder {
  let extract_headers = case headers {
    Some(headers) -> headers.pre_statements
    None -> []
  }
  let pattern = status_branch_pattern(status_code)
  case list.flatten([extract_body, extract_headers, result]) {
    [expression] -> se.indent(sb, 2, pattern <> " -> " <> expression)
    lines ->
      list.fold(lines, se.indent(sb, 2, pattern <> " -> {"), fn(sb, line) {
        se.indent(sb, 3, line)
      })
      |> se.indent(2, "}")
  }
}

/// Build the typed-headers record for a response, or
/// `None` if the response declares no headers. Returns a
/// `HeadersRecord` carrying both the per-field extraction
/// pre-statements and the final constructor expression that
/// references the bound names.
///
/// Header type plumbing:
///   - Optional + String → `let <fn> = list.key_find(...) |> result.map(Some) |> result.unwrap(None)`
///   - Required + String → `use <fn> <- result.try(list.key_find(...) |> result.map_error(...))`
///   - Optional + Int / Float → same as String, plus `result.try(int.parse)` / `result.try(float.parse)`
///   - Required + Int / Float → use chain that errors on missing OR unparseable values
///   - Optional + Bool   → case match for "true" / "false" (anything else → None)
///   - Required + Bool   → case match wrapped in `use ... <- result.try(...)`
///
/// `$ref`-typed response headers (`schema: $ref: ...`) and complex
/// inline shapes (Object / Array / allOf / oneOf / anyOf) are
/// rejected at generation time with a clear `panic` so the user
/// sees the gap explicitly rather than getting a cryptic compile
/// error in the generated module.
fn build_headers_record(
  variant_name: String,
  response: openapi.Response(Resolved),
) -> Option(HeadersRecord) {
  case schema_utils.sorted_entries(response.headers) {
    [] -> None
    headers -> {
      let fields =
        list.map(headers, fn(entry) {
          let field_name = naming.to_snake_case(entry.0)
          #(field_name, header_field_extraction(field_name, entry.0, entry.1))
        })
      let arguments = list.map(fields, fn(field) { field.0 <> ": " <> field.0 })
      Some(HeadersRecord(
        pre_statements: list.map(fields, fn(field) { field.1 }),
        record_expr: variant_name
          <> "Headers("
          <> string.join(arguments, ", ")
          <> ")",
      ))
    }
  }
}

/// Classification of a response header's schema, restricted to
/// shapes the client extractor can produce code for.
///
/// Composite shapes ($ref, object, array, allOf, oneOf, anyOf) are
/// caught at validate time by `validate.validate_response_headers`
/// and surface as a `Diagnostic` before codegen runs.
/// Reaching them here therefore means the validator was bypassed or
/// regressed — the panic is defensive and should never fire on a
/// spec that went through the standard `parse_file → validate →
/// generate` pipeline.
type HeaderFieldType {
  StringHeader
  IntHeader
  FloatHeader
  BoolHeader
}

fn classify_header_schema(
  schema_opt: Option(SchemaRef),
  header_name: String,
) -> HeaderFieldType {
  case schema_opt {
    None -> StringHeader
    Some(Inline(StringSchema(..))) -> StringHeader
    Some(Inline(IntegerSchema(..))) -> IntHeader
    Some(Inline(NumberSchema(..))) -> FloatHeader
    Some(Inline(BooleanSchema(..))) -> BoolHeader
    Some(Reference(name:, ..)) ->
      panic as unreachable_header_panic(
          header_name,
          "$ref to component schema '" <> name <> "'",
        )
    Some(Inline(ObjectSchema(..))) ->
      panic as unreachable_header_panic(header_name, "inline object schema")
    Some(Inline(ArraySchema(..))) ->
      panic as unreachable_header_panic(header_name, "inline array schema")
    Some(Inline(AllOfSchema(..))) ->
      panic as unreachable_header_panic(header_name, "allOf composition")
    Some(Inline(OneOfSchema(..))) ->
      panic as unreachable_header_panic(header_name, "oneOf composition")
    Some(Inline(AnyOfSchema(..))) ->
      panic as unreachable_header_panic(header_name, "anyOf composition")
  }
}

fn unreachable_header_panic(header_name: String, kind: String) -> String {
  "oaspec internal error: codegen reached an unsupported response header"
  <> " schema (header '"
  <> header_name
  <> "', schema kind: "
  <> kind
  <> "). validate.validate_response_headers should have rejected this spec"
  <> " before codegen ran. Please report this with the spec attached so the"
  <> " validation gap can be fixed."
}

fn header_field_extraction(
  field_name: String,
  header_name: String,
  header: openapi.Header,
) -> String {
  // HTTP headers are case-insensitive on the wire; normalise to
  // lowercase so the lookup works regardless of how the upstream
  // server cased the name.
  let lookup =
    "list.key_find(resp.headers, \"" <> string.lowercase(header_name) <> "\")"
  let invalid = fn(kind) {
    "InvalidResponse(detail: \"missing or invalid required "
    <> kind
    <> " header: "
    <> header_name
    <> "\")"
  }
  // `parse` turns the String of the lookup into the field's type.
  let extract = fn(parse, kind) {
    case header.required {
      True ->
        "use "
        <> field_name
        <> " <- result.try("
        <> lookup
        <> parse
        <> " |> result.map_error(fn(_) { "
        <> invalid(kind)
        <> " }))"
      False ->
        "let "
        <> field_name
        <> " = "
        <> lookup
        <> parse
        <> " |> result.map(Some) |> result.unwrap(None)"
    }
  }
  case classify_header_schema(header.schema, header_name), header.required {
    StringHeader, _ -> extract("", "string")
    IntHeader, _ -> extract(" |> result.try(int.parse)", "integer")
    FloatHeader, _ -> extract(" |> result.try(float.parse)", "number")
    BoolHeader, False ->
      "let "
      <> field_name
      <> " = case "
      <> lookup
      <> " { Ok(\"true\") -> Some(True) Ok(\"false\") -> Some(False) _ -> None }"
    BoolHeader, True ->
      "use "
      <> field_name
      <> " <- result.try(case "
      <> lookup
      <> " { Ok(\"true\") -> Ok(True) Ok(\"false\") -> Ok(False) _ -> Error("
      <> invalid("boolean")
      <> ") })"
  }
}

/// Decoder expression for a response body. The emitted expression
/// references `text` (which the caller's surrounding `use` brings into
/// scope from `text_body(resp.body)`).
///
/// `decode` in the generated client is the per-spec decode module, which
/// has no `list` combinator; `gleam/dynamic/decode` is imported as
/// `dyn_decode`. An array of `$ref` items goes through the per-schema
/// decoder instead of the synthetic `decode_<schema>_list` wrapper, which
/// is only emitted for object schemas.
pub fn get_response_decode_expr(
  schema_ref: openapi.SchemaRef,
  op_id: String,
  status_code: openapi.HttpStatusCode,
) -> String {
  case schema_ref {
    Reference(name:, ..) ->
      "decode.decode_" <> naming.to_snake_case(name) <> "(text)"
    Inline(ArraySchema(items:, ..)) -> {
      let item_decoder = case items {
        Reference(name:, ..) ->
          "decode." <> naming.to_snake_case(name) <> "_decoder()"
        Inline(inner) -> inline_schema_to_decoder(inner)
      }
      "json.parse(text, dyn_decode.list(" <> item_decoder <> "))"
    }
    Inline(StringSchema(..) as schema_obj)
    | Inline(IntegerSchema(..) as schema_obj)
    | Inline(NumberSchema(..) as schema_obj)
    | Inline(BooleanSchema(..) as schema_obj) ->
      "json.parse(text, " <> inline_schema_to_decoder(schema_obj) <> ")"
    Inline(ObjectSchema(..))
    | Inline(AllOfSchema(..))
    | Inline(OneOfSchema(..))
    | Inline(AnyOfSchema(..)) ->
      "decode.decode_"
      <> naming.to_snake_case(op_id)
      <> "_response_"
      <> naming.to_snake_case(http.status_code_suffix(status_code))
      <> "(text)"
  }
}

/// Convert an inline schema to a decoder expression for use in generated
/// client code (uses `dyn_decode` to avoid colliding with the `decode`
/// module that holds the spec-derived decoders).
pub fn inline_schema_to_decoder(s: openapi.SchemaObject) -> String {
  case s {
    openapi.StringSchema(..) -> "dyn_decode.string"
    openapi.IntegerSchema(..) -> "dyn_decode.int"
    openapi.NumberSchema(..) -> "dyn_decode.float"
    openapi.BooleanSchema(..) -> "dyn_decode.bool"
    _ -> "dyn_decode.string"
  }
}
