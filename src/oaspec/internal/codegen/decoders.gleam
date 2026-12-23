import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set
import gleam/string
import oaspec/internal/codegen/allof_merge.{type Merged, Merged}
import oaspec/internal/codegen/allof_union
import oaspec/internal/codegen/codec_helpers
import oaspec/internal/codegen/context.{
  type Context, type GeneratedFile, GeneratedFile,
}
import oaspec/internal/codegen/ir_build
import oaspec/internal/codegen/schema_dispatch
import oaspec/internal/codegen/schema_utils
import oaspec/internal/openapi/dedup
import oaspec/internal/util/http
import oaspec/internal/util/naming
import oaspec/internal/util/string_extra as se
import oaspec/openapi.{
  type SchemaRef, AllOfSchema, AnyOfSchema, ArraySchema, BooleanSchema,
  Forbidden, Inline, IntegerSchema, NumberSchema, ObjectSchema, OneOfSchema,
  Reference, StringSchema, Typed, Unspecified, Untyped, Value,
}

/// Generate the `decode.gleam` module for the resolved spec.
pub fn generate(ctx: Context) -> List(GeneratedFile) {
  [
    GeneratedFile(
      path: "decode.gleam",
      content: generate_decoders(ctx, context.operations(ctx)),
      target: context.SharedTarget,
      write_mode: context.Overwrite,
    ),
  ]
}

/// Generate JSON decoders for all component schemas and anonymous types.
fn generate_decoders(
  ctx: Context,
  operations: List(context.AnalyzedOperation),
) -> String {
  // Compute the sorted+filtered schema list once and share it
  // across the import detection and the emission folds,
  // so the import header always agrees with what is emitted.
  let schemas = context.component_schemas(ctx)
  let header =
    se.file_header(context.version)
    |> se.imports(decoder_imports(schemas, operations, ctx))

  // First pass: generate inline enum decoders from object/allOf properties
  let sb =
    list.flat_map(schemas, fn(entry) {
      codec_helpers.inline_enums(entry.0, entry.1, ctx)
    })
    |> list.fold(header, fn(sb, entry) {
      generate_decoder(sb, entry.0, entry.1, ctx)
    })

  // Second pass: generate main type decoders
  let sb =
    list.fold(schemas, sb, fn(sb, entry) {
      generate_decoder(sb, entry.0, entry.1, ctx)
    })

  // Generate decoders for anonymous inline schemas from operations
  list.fold(operations, sb, fn(sb, operation) {
    generate_anonymous_decoders(sb, operation, ctx)
  })
  |> se.to_string
}

fn decoder_imports(
  schemas: List(#(String, SchemaRef)),
  operations: List(context.AnalyzedOperation),
  ctx: Context,
) -> List(String) {
  let any_component = fn(check) {
    list.any(schemas, fn(entry: #(String, SchemaRef)) { check(entry.1) })
  }
  // Anonymous request/response schemas also reach the code paths that need
  // these modules, via `generate_anonymous_decoders`, so they must be
  // inspected too — otherwise the generated module fails to compile.
  let operation_schemas = collect_operation_inline_schemas(operations)
  let any_schema = fn(check) {
    any_component(check) || list.any(operation_schemas, check)
  }

  // Typed/untyped additionalProperties surface a Dict in the record;
  // `additionalProperties: false` also needs Dict at decode time for the
  // closed-schema unknown-key check, even though the field is suppressed
  // from the record.
  let dict_import = case
    any_schema(fn(schema_ref) {
      schema_utils.schema_has_additional_properties(schema_ref, ctx)
      || schema_utils.schema_has_forbidden_additional_properties(
        schema_ref,
        ctx,
      )
    })
  {
    True -> ["gleam/dict"]
    False -> []
  }
  // Strict non-discriminator `oneOf` decoders use `list.filter_map` and
  // `result.map` to count matches across branches per JSON Schema 2020-12
  // §10.2.1.3 — they must reject when 2+ branches match.
  let strict_oneof_imports = case
    any_schema(schema_utils.schema_has_non_discriminator_oneof(_, ctx))
  {
    True -> ["gleam/list", "gleam/result"]
    False -> []
  }
  let types_import = case codec_helpers.needs_types(schemas) {
    True -> [context.config(ctx).package <> "/types"]
    False -> []
  }
  // The decoder of an anyOf names the Option constructors. Only a document
  // with a union inside an allOf counts it here; see
  // `test/generated_import_gaps.txt` for the others.
  let has_any_of =
    any_component(fn(schema_ref) {
      case schema_ref {
        Inline(AnyOfSchema(..)) -> True
        _ -> False
      }
    })
    && any_component(allof_union.has_union_member(_, ctx))
  let option_import = case
    has_any_of || any_component(schema_utils.schema_has_optional_fields(_, ctx))
  {
    True -> [codec_helpers.option_import(schemas)]
    False -> []
  }
  list.flatten([
    dict_import,
    ["gleam/dynamic/decode", "gleam/json"],
    strict_oneof_imports,
    types_import,
    option_import,
  ])
}

/// Generate decoders for the anonymous inline schemas of an operation.
fn generate_anonymous_decoders(
  sb: se.StringBuilder,
  operation: context.AnalyzedOperation,
  ctx: Context,
) -> se.StringBuilder {
  let context.AnalyzedOperation(op_id, operation, _path, _method) = operation
  let generate_anonymous = fn(sb, suffix, schema_obj) {
    let name =
      naming.to_snake_case(op_id) <> "_" <> naming.to_snake_case(suffix)
    generate_decoder(sb, name, Inline(schema_obj), ctx)
  }
  let sb =
    schema_utils.inline_response_schemas(operation, ctx)
    |> list.fold(sb, fn(sb, entry) {
      let suffix = "Response" <> http.status_code_suffix(entry.0)
      generate_anonymous(sb, suffix, entry.1)
    })
  case schema_utils.inline_request_body_schema(operation, ctx) {
    Some(schema_obj) -> generate_anonymous(sb, "RequestBody", schema_obj)
    None -> sb
  }
}

/// Collect every inline schema reachable via operations' request bodies and
/// responses. Used by the `needs_*` import-decision pass so anonymous closed
/// or open-with-additionalProperties object schemas don't slip through and
/// leave `gleam/dict` un-imported when the body of the generated decoder
/// references it.
fn collect_operation_inline_schemas(
  operations: List(context.AnalyzedOperation),
) -> List(SchemaRef) {
  use operation <- list.flat_map(operations)
  let responses =
    dict.values(operation.operation.responses)
    |> list.flat_map(fn(ref_or_response) {
      case ref_or_response {
        Value(response) -> dict.values(response.content)
        openapi.Ref(_) -> []
      }
    })
  let request_body = case operation.operation.request_body {
    Some(Value(body)) -> dict.values(body.content)
    Some(openapi.Ref(_)) | None -> []
  }
  list.append(responses, request_body)
  |> list.filter_map(fn(media_type) {
    case media_type.schema {
      Some(Inline(_) as schema_ref) -> Ok(schema_ref)
      Some(Reference(..)) | None -> Error(Nil)
    }
  })
}

/// The names the generated functions of one schema use.
type Names {
  Names(
    /// The schema name as the document has it.
    schema: String,
    /// The Gleam type name, without the `types.` qualifier.
    type_name: String,
    /// The function that decodes a JSON string.
    parse: String,
    /// The function that returns the `decode.Decoder`.
    decoder: String,
  )
}

fn qualified_type(names: Names) -> String {
  "types." <> names.type_name
}

fn component_decoder(name: String) -> String {
  naming.to_snake_case(name) <> "_decoder()"
}

/// Generate decoder functions for a schema.
fn generate_decoder(
  sb: se.StringBuilder,
  name: String,
  schema_ref: SchemaRef,
  ctx: Context,
) -> se.StringBuilder {
  let names =
    Names(
      schema: name,
      type_name: naming.schema_to_type_name(name),
      parse: "decode_" <> naming.to_snake_case(name),
      decoder: naming.to_snake_case(name) <> "_decoder",
    )
  case schema_ref {
    Inline(ObjectSchema(
      properties:,
      required:,
      additional_properties:,
      metadata:,
      ..,
    )) ->
      sb
      |> maybe_doc_comment(metadata.description)
      |> generate_object_decoder(
        names,
        allof_merge.from_object(
          metadata,
          properties,
          required,
          additional_properties,
        ),
        ctx,
      )

    Inline(StringSchema(metadata:, enum_values: [_, ..] as enum_values, ..)) ->
      sb
      |> maybe_doc_comment(metadata.description)
      |> generate_enum_decoder(names, enum_values, ctx)

    Inline(AllOfSchema(metadata:, schemas:)) ->
      sb
      |> maybe_doc_comment(metadata.description)
      |> generate_object_decoder(
        names,
        allof_merge.merge(metadata, schemas, ctx),
        ctx,
      )

    Inline(OneOfSchema(metadata:, schemas:, discriminator:)) ->
      // Only $ref variants are handled (inline primitives are blocked by
      // the validator).
      case schema_utils.all_references(schemas), discriminator {
        False, _ -> sb
        True, Some(discriminator) ->
          sb
          |> maybe_doc_comment(metadata.description)
          |> generate_discriminated_decoder(names, schemas, discriminator)
        True, None ->
          sb
          |> maybe_doc_comment(metadata.description)
          |> generate_strict_oneof_decoder(names, schemas)
      }

    Inline(AnyOfSchema(metadata:, schemas:, ..)) ->
      sb
      |> maybe_doc_comment(metadata.description)
      |> generate_anyof_decoder(names, schemas)

    Inline(StringSchema(metadata:, enum_values: [], ..) as schema_obj)
    | Inline(IntegerSchema(metadata:, ..) as schema_obj)
    | Inline(NumberSchema(metadata:, ..) as schema_obj)
    | Inline(BooleanSchema(metadata:) as schema_obj) -> {
      let decoder = schema_dispatch.decoder_expr(schema_ref)
      generate_simple_decoder(
        sb,
        names,
        schema_dispatch.schema_type(schema_obj),
        case metadata.nullable {
          True -> "decode.optional(" <> decoder <> ")"
          False -> decoder
        },
      )
    }

    Inline(ArraySchema(metadata:, items:, ..)) ->
      generate_array_decoder(sb, names, items, metadata.nullable, ctx)

    Reference(..) -> sb
  }
}

/// Open `pub fn <x>_decoder() -> decode.Decoder(<gleam_type>) {`.
fn open_decoder(
  sb: se.StringBuilder,
  names: Names,
  gleam_type: String,
) -> se.StringBuilder {
  sb
  |> se.line(
    "pub fn " <> names.decoder <> "() -> decode.Decoder(" <> gleam_type <> ") {",
  )
}

/// Close the decoder function and add its JSON parse wrapper.
fn close_decoder(
  sb: se.StringBuilder,
  names: Names,
  gleam_type: String,
) -> se.StringBuilder {
  sb
  |> se.line("}")
  |> se.blank_line()
  |> se.line(
    "pub fn "
    <> names.parse
    <> "(json_string: String) -> Result("
    <> gleam_type
    <> ", json.DecodeError) {",
  )
  |> se.indent(1, "json.parse(json_string, " <> names.decoder <> "())")
  |> se.line("}")
  |> se.blank_line()
}

/// Generate decoder for an ObjectSchema (properties, required, additionalProperties).
fn generate_object_decoder(
  sb: se.StringBuilder,
  names: Names,
  object: Merged,
  ctx: Context,
) -> se.StringBuilder {
  let Merged(properties:, required:, additional_properties:, unions:, ..) =
    object
  let properties = schema_utils.sorted_entries(properties)
  let wire_names = list.map(properties, fn(entry) { entry.0 })
  let fields = list.zip(properties, dedup.dedup_property_names(wire_names))

  let sb = open_decoder(sb, names, qualified_type(names))
  let sb =
    list.fold(fields, sb, fn(sb, field) {
      let #(#(prop_name, prop_ref), field_name) = field
      emit_field_decoder(
        sb,
        names,
        prop_name,
        prop_ref,
        field_name,
        required,
        ctx,
      )
    })
  // A union of an allOf is read from the object this decoder reads.
  let sb =
    list.fold(unions, sb, fn(sb, union) {
      se.indent(
        sb,
        1,
        "use "
          <> union.field_name
          <> " <- decode.then("
          <> component_decoder(union.name)
          <> ")",
      )
    })
  let union_keys =
    list.map(unions, fn(union) { allof_union.keys(union.name, ctx).declared })
    |> list.fold(set.new(), set.union)
    |> set.drop(wire_names)
    |> set.to_list
    |> list.sort(string.compare)
  let sb =
    emit_additional_properties_decoder(
      sb,
      names,
      list.append(wire_names, union_keys),
      additional_properties,
      ctx,
    )

  // Constant properties are elided from the record, so
  // their decoder consumed-and-discarded the wire value above. They
  // must NOT appear in the success constructor's argument list.
  let record_fields =
    list.filter_map(fields, fn(field) {
      let #(#(prop_name, prop_ref), field_name) = field
      case schema_utils.constant_property_value(prop_ref, prop_name, required) {
        Some(_) -> Error(Nil)
        None -> Ok(field_name)
      }
    })
    |> list.append(list.map(unions, fn(union) { union.field_name }))
  // The generated record surfaces additional_properties only when it is
  // Typed or Untyped.
  let record_fields = case additional_properties {
    Typed(_) | Untyped -> list.append(record_fields, ["additional_properties"])
    Forbidden | Unspecified -> record_fields
  }
  // Schemas with no constructor params (e.g. an empty
  // object `type: object, properties: {}, additionalProperties: false`)
  // surface in the type module as a no-arg variant — `pub type
  // EmptyObject { EmptyObject }`. Calling such a constructor with `()`
  // is invalid Gleam ("This value is being called as a function but
  // its type is: types.EmptyObject"). Emit the bare constructor
  // reference in that case.
  let record = case record_fields {
    [] -> qualified_type(names)
    [_, ..] -> record_constructor(names, record_fields)
  }

  // List decoder for typed client array responses. when
  // the spec also declares `<Schema>List` as a component (Kubernetes
  // / Stripe pattern), the synthetic name `decode_<schema>_list`
  // would collide with the user-declared decoder. Suffix shifts to
  // `_list_items` only in that case so users without the collision
  // see the existing `_list` names unchanged.
  let suffix = synthetic_list_suffix_for(names.schema, ctx)
  let list_names =
    Names(
      ..names,
      parse: names.parse <> suffix,
      decoder: names.decoder <> suffix,
    )
  sb
  |> se.indent(1, "decode.success(" <> record <> ")")
  |> close_decoder(names, qualified_type(names))
  |> generate_simple_decoder(
    list_names,
    "List(" <> qualified_type(names) <> ")",
    "decode.list(" <> names.decoder <> "())",
  )
}

/// `types.Pet(id: id, name: name)`, with each field bound to a variable of
/// the same name.
fn record_constructor(names: Names, fields: List(String)) -> String {
  let arguments = list.map(fields, fn(field) { field <> ": " <> field })
  qualified_type(names) <> "(" <> string.join(arguments, ", ") <> ")"
}

fn emit_field_decoder(
  sb: se.StringBuilder,
  names: Names,
  prop_name: String,
  prop_ref: SchemaRef,
  field_name: String,
  required: List(String),
  ctx: Context,
) -> se.StringBuilder {
  // A required, inline single-value string-enum
  // property is elided from the generated record. The decoder
  // must still observe the wire value and reject mismatches —
  // otherwise a spec violation would silently slip through. The
  // emitted decoder reads the field as a string, validates it
  // against the codegen-time constant via `decode.then`, and
  // discards the value (the record has no slot for it).
  case schema_utils.constant_property_value(prop_ref, prop_name, required) {
    Some(constant_value) ->
      emit_constant_field_decoder(sb, prop_name, constant_value)
    None -> {
      let decoder =
        schema_ref_to_decoder(prop_ref, names.schema, prop_name, ctx)
      let optional_decoder = "decode.optional(" <> decoder <> ")"
      // writeOnly fields may not appear in responses, so treat them
      // as optional even if listed in required
      let is_required =
        list.contains(required, prop_name)
        && !schema_utils.schema_ref_is_write_only(prop_ref, ctx)
      let is_nullable = schema_utils.schema_ref_is_nullable(prop_ref, ctx)
      let field_decoder = case is_required, is_nullable {
        True, True ->
          "decode.field(\"" <> prop_name <> "\", " <> optional_decoder <> ")"
        True, False ->
          "decode.field(\"" <> prop_name <> "\", " <> decoder <> ")"
        False, _ ->
          "decode.optional_field(\""
          <> prop_name
          <> "\", option.None, "
          <> optional_decoder
          <> ")"
      }
      se.indent(sb, 1, "use " <> field_name <> " <- " <> field_decoder)
    }
  }
}

/// Decode the keys the schema does not declare. The dict is read with
/// dynamic values first, to avoid forcing the value decoder on known
/// properties (which may have incompatible types); then the known keys are
/// dropped and only the rest is decoded.
fn emit_additional_properties_decoder(
  sb: se.StringBuilder,
  names: Names,
  known_keys: List(String),
  additional_properties: openapi.AdditionalProperties,
  ctx: Context,
) -> se.StringBuilder {
  let read_all_properties =
    "use all_props <- decode.then(decode.dict(decode.string, decode.new_primitive_decoder(\"Dynamic\", fn(x) { Ok(x) })))"
  let known_keys = list.map(known_keys, fn(key) { "\"" <> key <> "\"" })
  let extra_properties =
    "dict.drop(all_props, [" <> string.join(known_keys, ", ") <> "])"
  case additional_properties {
    Typed(value_ref) -> {
      let value_decoder =
        schema_ref_to_decoder(
          value_ref,
          names.schema,
          "additional_properties",
          ctx,
        )
      sb
      |> se.indent(1, read_all_properties)
      |> se.indent(1, "let extra_props = " <> extra_properties)
      |> se.indent(
        1,
        "let additional_properties_result = dict.fold(extra_props, Ok(dict.new()), fn(acc, k, v) {",
      )
      |> se.indent(2, "case acc {")
      |> se.indent(3, "Ok(decoded_acc) ->")
      |> se.indent(4, "case decode.run(v, " <> value_decoder <> ") {")
      |> se.indent(5, "Ok(decoded) -> Ok(dict.insert(decoded_acc, k, decoded))")
      |> se.indent(5, "Error(_) -> Error(Nil)")
      |> se.indent(4, "}")
      |> se.indent(3, "Error(_) -> Error(Nil)")
      |> se.indent(2, "}")
      |> se.indent(1, "})")
      |> se.indent(
        1,
        "use additional_properties <- decode.then(case additional_properties_result {",
      )
      |> se.indent(2, "Ok(decoded) -> decode.success(decoded)")
      |> se.indent(
        2,
        "Error(_) -> decode.failure(dict.new(), \"additionalProperties\")",
      )
      |> se.indent(1, "})")
    }
    Untyped ->
      sb
      |> se.indent(1, read_all_properties)
      |> se.indent(1, "let additional_properties = " <> extra_properties)
    // Closed schema: read every key, drop the declared ones, and reject
    // the decode if anything remains. The check has to live in the decoder
    // body because `gleam/dynamic/decode` consumes only declared fields,
    // so a post-decode validator would have nothing to inspect.
    Forbidden ->
      sb
      |> se.indent(1, read_all_properties)
      |> se.indent(1, "let extra_props = " <> extra_properties)
      |> se.indent(1, "use _ <- decode.then(case dict.is_empty(extra_props) {")
      |> se.indent(2, "True -> decode.success(Nil)")
      |> se.indent(2, "False -> decode.failure(Nil, \"additionalProperties\")")
      |> se.indent(1, "})")
    Unspecified -> sb
  }
}

/// Generate decoder for a string enum schema.
fn generate_enum_decoder(
  sb: se.StringBuilder,
  names: Names,
  enum_values: List(String),
  ctx: Context,
) -> se.StringBuilder {
  let variants =
    ir_build.enum_variant_names(names.type_name, enum_values, ctx)
    |> list.map(fn(variant) { "types." <> variant })
  let sb =
    sb
    |> open_decoder(names, qualified_type(names))
    |> se.indent(1, "use value <- decode.then(decode.string)")
    |> se.indent(1, "case value {")
  let sb =
    list.zip(enum_values, variants)
    |> list.fold(sb, fn(sb, entry) {
      let #(value, variant) = entry
      se.indent(
        sb,
        2,
        "\"" <> value <> "\" -> decode.success(" <> variant <> ")",
      )
    })
  // Unknown enum values → decode failure, not silent fallback
  sb
  |> se.indent(
    2,
    "_ -> decode.failure("
      <> string.join(list.take(variants, 1), "")
      <> ", \""
      <> names.type_name
      <> ": unknown variant \" <> value)",
  )
  |> se.indent(1, "}")
  |> close_decoder(names, qualified_type(names))
}

/// Generate decoder for an anyOf (inclusive union) schema: a record with
/// one optional field per branch.
fn generate_anyof_decoder(
  sb: se.StringBuilder,
  names: Names,
  schemas: List(SchemaRef),
) -> se.StringBuilder {
  let variants =
    list.map(schemas, fn(schema_ref) {
      case schema_ref {
        Reference(name:, ..) -> #(
          naming.to_snake_case(name),
          component_decoder(name),
        )
        Inline(_) -> #("unknown", "decode.string()")
      }
    })

  let sb = open_decoder(sb, names, qualified_type(names))
  // Try each variant decoder, wrap in Some on success, None on failure
  let sb =
    list.fold(variants, sb, fn(sb, variant) {
      let #(field_name, decoder) = variant
      se.indent(
        sb,
        1,
        "use "
          <> field_name
          <> " <- decode.then(decode.one_of("
          <> decoder
          <> " |> decode.map(option.Some), or: [decode.success(option.None)]))",
      )
    })
  let fields = list.map(variants, fn(variant) { variant.0 })
  sb
  |> se.indent(1, "decode.success(" <> record_constructor(names, fields) <> ")")
  |> close_decoder(names, qualified_type(names))
}

/// Generate a decoder whose body is the single expression `decoder_expr`.
/// Used for primitive types and lists.
fn generate_simple_decoder(
  sb: se.StringBuilder,
  names: Names,
  gleam_type: String,
  decoder_expr: String,
) -> se.StringBuilder {
  sb
  |> open_decoder(names, gleam_type)
  |> se.indent(1, decoder_expr)
  |> close_decoder(names, gleam_type)
}

/// Generate decoder for an ArraySchema. when the array
/// schema itself carries `nullable: true`, the type generator wraps
/// the resulting type alias in `Option(List(T))` (via
/// `schema_dispatch.schema_type`), so the decoder must wrap its
/// `decode.list(...)` body in `decode.optional(...)` to match.
/// Otherwise the emitted variant decoder returns
/// `Decoder(List(T))` while every caller treats it as
/// `Decoder(Option(List(T)))`.
fn generate_array_decoder(
  sb: se.StringBuilder,
  names: Names,
  items: SchemaRef,
  nullable: Bool,
  ctx: Context,
) -> se.StringBuilder {
  // Items use the array-items dispatch, not the generic decoder
  // resolver — the inline-enum naming path in the latter would
  // synthesise a `<base>_decoder()` reference whose suffix-bumped
  // form (when the hoist pass promoted a sibling schema with the
  // same shape) names a function the IR never emits.
  let list_type =
    "List(" <> codec_helpers.qualified_schema_ref_type(items) <> ")"
  let list_decoder =
    "decode.list("
    <> decoder_for_array_items(items, names.schema, "", ctx)
    <> ")"
  case nullable {
    True ->
      generate_simple_decoder(
        sb,
        names,
        "Option(" <> list_type <> ")",
        "decode.optional(" <> list_decoder <> ")",
      )
    False -> generate_simple_decoder(sb, names, list_type, list_decoder)
  }
}

/// Generate decoder for a oneOf with a discriminator: dispatch on the
/// value of the discriminator field.
fn generate_discriminated_decoder(
  sb: se.StringBuilder,
  names: Names,
  schemas: List(SchemaRef),
  discriminator: openapi.Discriminator,
) -> se.StringBuilder {
  let variants =
    list.filter_map(schemas, fn(schema_ref) {
      case schema_ref {
        Reference(ref:, name:) ->
          Ok(#(schema_utils.discriminator_value(discriminator, ref, name), name))
        Inline(_) -> Error(Nil)
      }
    })
  let sb =
    sb
    |> open_decoder(names, qualified_type(names))
    |> se.indent(
      1,
      "use disc_value <- decode.field(\""
        <> discriminator.property_name
        <> "\", decode.string)",
    )
    |> se.indent(1, "case disc_value {")
  let sb =
    list.fold(variants, sb, fn(sb, variant) {
      let #(value, name) = variant
      sb
      |> se.indent(2, "\"" <> value <> "\" -> {")
      |> se.indent(
        3,
        "use inner <- decode.then(" <> component_decoder(name) <> ")",
      )
      |> se.indent(
        3,
        "decode.success(" <> variant_constructor(names, name) <> "(inner))",
      )
      |> se.indent(2, "}")
    })

  // For unknown discriminator values, fail immediately with a
  // discriminator-specific error message. The second decode.then
  // is unreachable at runtime — the leading decode.failure short-
  // circuits decode.then, so the inner variant decoder is never
  // invoked — but it's required at compile time to give the case
  // branch the right Decoder(types.<TypeName>) type. Without this
  // structure, an unknown discriminator whose body also fails to
  // match the first variant would surface the *first variant's*
  // decode error instead of the discriminator error.
  let #(first_decoder, first_variant) = case variants {
    [#(_, name), ..] -> #(
      component_decoder(name),
      variant_constructor(names, name),
    )
    [] -> #("decode.string", qualified_type(names))
  }
  let expected_values =
    list.map(variants, fn(variant) { variant.0 })
    |> list.sort(string.compare)
    |> string.join("|")
  sb
  |> se.indent(2, "_ -> {")
  |> se.indent(
    3,
    "use _ <- decode.then(decode.failure(Nil, \""
      <> names.type_name
      <> ": unknown discriminator '\" <> disc_value <> \"' (expected "
      <> expected_values
      <> ")\"))",
  )
  |> se.indent(3, "use v <- decode.then(" <> first_decoder <> ")")
  |> se.indent(
    3,
    "decode.failure(" <> first_variant <> "(v), \"" <> names.type_name <> "\")",
  )
  |> se.indent(2, "}")
  |> se.indent(1, "}")
  |> close_decoder(names, qualified_type(names))
}

/// The constructor that wraps component `name` in the union type.
fn variant_constructor(names: Names, name: String) -> String {
  qualified_type(names) <> naming.schema_to_type_name(name)
}

/// Generate decoder for a oneOf without a discriminator.
///
/// A `decode.one_of(first, [rest..])` chain is first-match (anyOf
/// semantics); JSON Schema 2020-12 §10.2.1.3 demands exactly-one-match for
/// `oneOf`. Run each branch independently against the raw Dynamic, count
/// successful matches, succeed iff exactly one matched, and emit a
/// distinct failure diagnostic when 2+ branches matched.
fn generate_strict_oneof_decoder(
  sb: se.StringBuilder,
  names: Names,
  schemas: List(SchemaRef),
) -> se.StringBuilder {
  let variants =
    list.filter_map(schemas, fn(schema_ref) {
      case schema_ref {
        Reference(name:, ..) -> Ok(name)
        Inline(_) -> Error(Nil)
      }
    })
  let sb = open_decoder(sb, names, qualified_type(names))
  case variants {
    [] ->
      se.indent(
        sb,
        1,
        "decode.failure("
          <> qualified_type(names)
          <> ", \""
          <> names.type_name
          <> "\")",
      )
    [first, ..] -> {
      let sb = se.indent(sb, 1, "use raw <- decode.then(decode.dynamic)")
      let sb =
        list.index_fold(variants, sb, fn(sb, name, index) {
          se.indent(
            sb,
            1,
            "let r"
              <> int.to_string(index)
              <> " = decode.run(raw, "
              <> component_decoder(name)
              <> ") |> result.map("
              <> variant_constructor(names, name)
              <> ")",
          )
        })
      let attempts =
        list.index_map(variants, fn(_, index) { "r" <> int.to_string(index) })
      sb
      |> se.indent(
        1,
        "let oks = list.filter_map(["
          <> string.join(attempts, ", ")
          <> "], fn(r) {",
      )
      |> se.indent(2, "case r {")
      |> se.indent(3, "Ok(v) -> Ok(v)")
      |> se.indent(3, "Error(_) -> Error(Nil)")
      |> se.indent(2, "}")
      |> se.indent(1, "})")
      |> se.indent(1, "case oks {")
      |> se.indent(2, "[single] -> decode.success(single)")
      |> se.indent(
        2,
        "[first, _, ..] -> decode.failure(first, \""
          <> names.type_name
          <> ": matched multiple oneOf branches; expected exactly one\")",
      )
      |> se.indent(2, "[] -> {")
      |> se.indent(
        3,
        "use fallback <- decode.then(" <> component_decoder(first) <> ")",
      )
      |> se.indent(
        3,
        "decode.failure("
          <> variant_constructor(names, first)
          <> "(fallback), \""
          <> names.type_name
          <> ": no oneOf branch matched\")",
      )
      |> se.indent(2, "}")
      |> se.indent(1, "}")
    }
  }
  |> close_decoder(names, qualified_type(names))
}

/// Convert a SchemaRef to a decoder expression string.
/// parent_name is used to resolve inline enum decoder names; `ctx` is
/// threaded so inline-enum names can be disambiguated against
/// existing component schema names.
fn schema_ref_to_decoder(
  ref: SchemaRef,
  parent_name: String,
  prop_name: String,
  ctx: Context,
) -> String {
  case ref {
    Inline(StringSchema(enum_values: [_, ..], ..)) ->
      // Inline enum: use the generated enum decoder
      component_decoder(ir_build.inline_enum_type_name_for(
        parent_name,
        prop_name,
        ctx,
      ))
    Inline(ArraySchema(items:, ..)) ->
      // Array items skip the inline-enum decoder dispatch: the IR
      // promotes inline string-enums only on object properties, so an
      // `array of inline string-enum` type collapses to `List(String)`
      // and the decoder must use the plain primitive dispatch to
      // match.
      "decode.list("
      <> decoder_for_array_items(items, parent_name, prop_name, ctx)
      <> ")"
    _ -> schema_dispatch.decoder_expr(ref)
  }
}

fn decoder_for_array_items(
  ref: SchemaRef,
  parent_name: String,
  prop_name: String,
  ctx: Context,
) -> String {
  case ref {
    Inline(ArraySchema(..)) ->
      schema_ref_to_decoder(ref, parent_name, prop_name, ctx)
    _ -> schema_dispatch.decoder_expr(ref)
  }
}

/// Resolve the synthetic list-decoder suffix for `<base>`. Returns
/// `_list_items` when a sibling component schema would map to the
/// same `<Base>List` Gleam type, `_list` otherwise. Detection runs in
/// Gleam-mapped namespace via `Context`'s precomputed set so dashed
/// or otherwise spelled siblings (e.g. `<base>-list`) are caught
/// alongside the literal `<base>List` form.
fn synthetic_list_suffix_for(base: String, ctx: Context) -> String {
  naming.synthetic_list_suffix(base, context.component_type_names(ctx))
}

/// Add a doc comment if description is present.
fn maybe_doc_comment(
  sb: se.StringBuilder,
  description: Option(String),
) -> se.StringBuilder {
  case description {
    Some(desc) -> sb |> se.doc_comment(desc)
    None -> sb
  }
}

/// Emit the decoder snippet for a constant field.
///
/// The wire value is required and fully determined at codegen time
/// (an inline `enum: [<single>]`). The decoder reads it as a string
/// and chains a `decode.then` that fails fast on any other value.
/// `_` discards the binding because the surrounding record has no
/// slot for the field. Failing on mismatch keeps the discriminator
/// contract honest — silently accepting `kind: "media"` where only
/// `kind: "text"` is legal would defeat the purpose of the enum.
fn emit_constant_field_decoder(
  sb: se.StringBuilder,
  prop_name: String,
  constant_value: String,
) -> se.StringBuilder {
  let escaped = codec_helpers.escape_for_string_literal(constant_value)
  sb
  |> se.indent(
    1,
    "use _ <- decode.field(\""
      <> prop_name
      <> "\", decode.then(decode.string, fn(constant_value) {",
  )
  |> se.indent(2, "case constant_value {")
  |> se.indent(3, "\"" <> escaped <> "\" -> decode.success(Nil)")
  |> se.indent(
    3,
    "other -> decode.failure(Nil, \"expected "
      <> prop_name
      <> "=\\\""
      <> escaped
      <> "\\\", got \\\"\" <> other <> \"\\\"\")",
  )
  |> se.indent(2, "}")
  |> se.indent(1, "}))")
}
