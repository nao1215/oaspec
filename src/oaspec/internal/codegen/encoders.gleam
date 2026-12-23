//// JSON encoder generation.
////
//// Split out of `decoders.gleam` so each module owns one direction of
//// the codec pipeline — decoders produces `decode.gleam`, encoders
//// produces `encode.gleam`. The helpers both share live in
//// `codec_helpers.gleam`.

import gleam/bool
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import oaspec/internal/codegen/allof_merge.{type Merged, Merged}
import oaspec/internal/codegen/allof_union
import oaspec/internal/codegen/codec_helpers
import oaspec/internal/codegen/context.{
  type Context, type GeneratedFile, GeneratedFile,
}
import oaspec/internal/codegen/import_analysis
import oaspec/internal/codegen/ir_build
import oaspec/internal/codegen/runtime_snippets
import oaspec/internal/codegen/schema_dispatch
import oaspec/internal/codegen/schema_utils
import oaspec/internal/openapi/dedup
import oaspec/internal/util/naming
import oaspec/internal/util/string_extra as se
import oaspec/openapi.{
  type SchemaRef, AllOfSchema, AnyOfSchema, ArraySchema, BooleanSchema,
  Forbidden, Inline, IntegerSchema, NumberSchema, ObjectSchema, OneOfSchema,
  Reference, StringSchema, Typed, Unspecified, Untyped,
}

/// Generate the `encode.gleam` module for the resolved spec.
pub fn generate(ctx: Context) -> List(GeneratedFile) {
  [
    GeneratedFile(
      path: "encode.gleam",
      content: generate_encoders(ctx, context.operations(ctx)),
      target: context.SharedTarget,
      write_mode: context.Overwrite,
    ),
  ]
}

/// Generate JSON encoders for all component schemas and anonymous types.
fn generate_encoders(
  ctx: Context,
  operations: List(context.AnalyzedOperation),
) -> String {
  let schemas = context.component_schemas(ctx)
  let written_into_objects = allof_union.written_into_objects(schemas, ctx)
  // The imports of a document with a union inside an allOf count what an
  // allOf merges to. In the others an allOf is not looked into; see
  // `test/generated_import_gaps.txt`.
  let has_union_member =
    list.any(schemas, fn(entry) { allof_union.has_union_member(entry.1, ctx) })
  let encoded_schemas = case has_union_member {
    True ->
      list.map(schemas, fn(entry) {
        case allof_union.merged(entry.1, ctx) {
          Ok(merged) -> #(entry.0, Inline(allof_merge.object(merged)))
          Error(Nil) -> entry
        }
      })
    False -> schemas
  }

  // Untyped additionalProperties are encoded with the encode_dynamic helper.
  let needs_dynamic =
    list.any(encoded_schemas, fn(entry) {
      case entry.1 {
        Inline(ObjectSchema(additional_properties: Untyped, ..)) -> True
        _ -> False
      }
    })
  let header =
    se.file_header(context.version)
    |> se.imports(encoder_imports(
      encoded_schemas,
      needs_dynamic,
      written_into_objects,
      has_union_member,
      ctx,
    ))

  // First pass: generate inline enum encoders
  let sb =
    list.fold(schemas, header, fn(sb, entry) {
      generate_inline_enum_encoders(sb, entry.0, entry.1, ctx)
    })

  // Second pass: generate main type encoders
  let sb =
    list.fold(schemas, sb, fn(sb, entry) {
      generate_encoder(sb, entry.0, entry.1, written_into_objects, ctx)
    })

  // Generate encoders for anonymous inline schemas from operations. Only
  // requestBody schemas need them (for client body encoding).
  let sb =
    list.fold(operations, sb, fn(sb, operation) {
      case schema_utils.inline_request_body_schema(operation.operation, ctx) {
        Some(schema_obj) -> {
          let name =
            naming.to_snake_case(operation.operation_id) <> "_request_body"
          generate_encoder(
            sb,
            name,
            Inline(schema_obj),
            written_into_objects,
            ctx,
          )
        }
        None -> sb
      }
    })

  // The fallback `_ -> json.null()` arm of encode_dynamic covers unsupported
  // dynamic classifications (List, Dict, Tuple, etc.). Emitting the type name
  // as a string would silently corrupt payloads; null at least fails loud
  // when the receiving end doesn't tolerate it.
  let sb = case needs_dynamic {
    True ->
      sb
      |> se.doc_comment(
        "Encode a Dynamic value to JSON by inspecting its runtime type.",
      )
      |> se.raw(runtime_snippets.encode_dynamic)
    False -> sb
  }

  se.to_string(sb)
}

fn encoder_imports(
  schemas: List(#(String, SchemaRef)),
  needs_dynamic: Bool,
  written_into_objects: Set(String),
  has_union_member: Bool,
  ctx: Context,
) -> List(String) {
  let needs_dict =
    list.any(schemas, fn(entry) {
      case entry.1 {
        Inline(ObjectSchema(additional_properties: Typed(_), ..))
        | Inline(ObjectSchema(additional_properties: Untyped, ..)) -> True
        _ -> False
      }
    })
  let imports = case needs_dict, needs_dynamic {
    True, True -> [
      "gleam/dict",
      "gleam/dynamic",
      "gleam/dynamic/decode",
      "gleam/json",
      "gleam/list",
    ]
    True, False -> ["gleam/dict", "gleam/json", "gleam/list"]
    False, _ -> ["gleam/json"]
  }
  // Object schemas with at least one omittable property emit
  // `case value.<f> { option.None -> [] option.Some(x) -> ... }`
  // wrapped in `list.flatten([...])`. Both the option module and the list
  // module need to be imported for those modules to resolve.
  let has_omittable_property =
    list.any(schemas, fn(entry) {
      case entry.1 {
        Inline(ObjectSchema(properties:, required:, ..)) ->
          dict.to_list(properties)
          |> list.any(fn(property) {
            is_omittable(property.0, property.1, required, ctx)
          })
        _ -> False
      }
    })
  let imports = case has_omittable_property {
    True ->
      imports
      |> ensure_import("gleam/list")
      |> ensure_import(codec_helpers.option_import(schemas))
    False -> imports
  }
  let any_component = fn(check) {
    list.any(context.component_schemas(ctx), fn(entry) {
      check(entry.0, entry.1)
    })
  }
  let imports =
    [
      // The properties of a union are joined to those of the allOf.
      #(!set.is_empty(written_into_objects), "gleam/list"),
      #(
        any_component(fn(name, schema_ref) {
          case schema_ref {
            Inline(AnyOfSchema(schemas:, ..)) ->
              set.contains(written_into_objects, name)
              && allof_union.variants_repeat(schemas, ctx)
            _ ->
              allof_union.merged(schema_ref, ctx)
              |> result.map(allof_union.parts_repeat(_, ctx))
              |> result.unwrap(False)
          }
        }),
        "gleam/dict",
      ),
      // An anyOf is a record of options.
      #(
        has_union_member
          && any_component(fn(_, schema_ref) {
          case schema_ref {
            Inline(AnyOfSchema(..)) -> True
            _ -> False
          }
        }),
        codec_helpers.option_import(schemas),
      ),
    ]
    |> import_analysis.needed_modules
    |> list.fold(imports, ensure_import)
  case codec_helpers.needs_types(schemas) {
    True -> list.append(imports, [context.config(ctx).package <> "/types"])
    False -> imports
  }
}

/// A property that is in `properties` but not in `required`
/// and is not `nullable: true` MUST be omitted entirely from the JSON
/// object when its `Option` field is `None` — emitting `"<key>": null`
/// is schema-invalid (only `nullable: true` allows null on the wire).
fn is_omittable(
  prop_name: String,
  prop_ref: SchemaRef,
  required: List(String),
  ctx: Context,
) -> Bool {
  !list.contains(required, prop_name)
  && !schema_utils.schema_ref_is_nullable(prop_ref, ctx)
}

/// Generate inline enum encoders found in object / allOf properties,
/// recursively. Stripe (and similar large specs) declare inline enums
/// at depths well past the original one-level walk: e.g.
/// `post_billing_portal_sessions_request.flow_data.retention.type`
/// is an inline `enum: [...]` 3 levels under the request body. The
/// client emitter resolves these to
/// `encode.encode_<parent>_<...>_<prop>_to_string` helpers, so each
/// nested level needs its own emitter call here.
fn generate_inline_enum_encoders(
  sb: se.StringBuilder,
  parent_name: String,
  schema_ref: SchemaRef,
  ctx: Context,
) -> se.StringBuilder {
  let #(properties, required) = codec_helpers.object_properties(schema_ref, ctx)
  use sb, #(name, property) <- list.fold(properties, sb)
  case
    schema_utils.constant_property_value(property, name, required),
    property
  {
    None, Inline(StringSchema(enum_values: [_, ..], ..)) -> {
      let enum_name = ir_build.inline_enum_type_name_for(parent_name, name, ctx)
      generate_encoder(sb, enum_name, property, set.new(), ctx)
    }
    // Recurse into nested object / allOf properties so their
    // inline enums are emitted with the matching nested-path
    // helper names.
    None, Inline(ObjectSchema(..)) | None, Inline(AllOfSchema(..)) -> {
      let nested_parent = parent_name <> "_" <> naming.to_snake_case(name)
      generate_inline_enum_encoders(sb, nested_parent, property, ctx)
    }
    _, _ -> sb
  }
}

/// The pattern binding and the value a discriminated `oneOf` variant
/// encodes. When the variant record carries the discriminator property
/// as a plain, non-nullable string, the union sets it to the variant's
/// discriminator value, so encoding `ShapeSquare(Square(kind: "square",
/// ..))` sends the mapped `"sq"` that the decoder dispatches on instead
/// of whatever the caller put in the field. A constant property is not
/// in the record and is already written as its constant. A variant that
/// is an alias of another schema is encoded as it is.
fn discriminated_inner(
  disc: openapi.Discriminator,
  name: String,
  ref: String,
  ctx: Context,
) -> #(String, String) {
  let unchanged = #("inner", "inner")
  let value = schema_utils.discriminator_value(disc, ref, name)
  let own_schema =
    context.component_schemas(ctx)
    |> list.key_find(name)
  case own_schema {
    Ok(Inline(ObjectSchema(properties:, required:, ..))) -> {
      // The record's fields, named as the type generator names them:
      // constant properties are left out before deduplicating.
      let props =
        schema_utils.sorted_entries(properties)
        |> list.filter(fn(entry) {
          schema_utils.constant_property_value(entry.1, entry.0, required)
          == None
        })
      let field_names =
        dedup.dedup_property_names(list.map(props, fn(e) { e.0 }))
      let fields = list.zip(props, field_names)
      case list.find(fields, fn(entry) { entry.0.0 == disc.property_name }) {
        Ok(#(
          #(prop_name, Inline(StringSchema(enum_values: [], ..)) as prop),
          field_name,
        )) ->
          case schema_utils.schema_ref_is_nullable(prop, ctx) {
            True -> unchanged
            False -> {
              let literal =
                "\"" <> codec_helpers.escape_for_string_literal(value) <> "\""
              let field_value = case list.contains(required, prop_name) {
                True -> literal
                False -> "option.Some(" <> literal <> ")"
              }
              let constructor = "types." <> naming.schema_to_type_name(name)
              case fields {
                // The discriminator is the only field: build the record
                // instead of a record update that changes every field.
                [_] -> #(
                  "_",
                  constructor <> "(" <> field_name <> ": " <> field_value <> ")",
                )
                _ -> #(
                  "inner",
                  constructor
                    <> "(..inner, "
                    <> field_name
                    <> ": "
                    <> field_value
                    <> ")",
                )
              }
            }
          }
        _ -> unchanged
      }
    }
    _ -> unchanged
  }
}

/// Generate an encoder function for a schema.
/// Each type gets two functions:
///   encode_x_json(value) -> json.Json  (for composition in objects)
///   encode_x(value) -> String          (for standalone use)
fn generate_encoder(
  sb: se.StringBuilder,
  name: String,
  schema_ref: SchemaRef,
  written_into_objects: Set(String),
  ctx: Context,
) -> se.StringBuilder {
  let type_name = naming.schema_to_type_name(name)
  let fn_name = "encode_" <> naming.to_snake_case(name)
  let is_written_into_object = set.contains(written_into_objects, name)

  case schema_ref {
    Inline(ObjectSchema(
      metadata:,
      properties:,
      required:,
      additional_properties:,
      ..,
    )) ->
      generate_object_encoder(
        sb,
        name,
        fn_name,
        allof_merge.from_object(
          metadata,
          properties,
          required,
          additional_properties,
        ),
        is_written_into_object,
        ctx,
      )

    Inline(StringSchema(enum_values: [_, ..] as enum_values, ..)) ->
      generate_enum_encoder(sb, type_name, fn_name, enum_values, ctx)

    Inline(AllOfSchema(metadata:, schemas:)) -> {
      let merged = allof_merge.merge(metadata, schemas, ctx)
      case allof_union.wrapped(merged), is_written_into_object {
        Ok(union), False ->
          generate_simple_encoder(
            sb,
            fn_name,
            schema_dispatch.component_type(name),
            "encode_"
              <> naming.to_snake_case(union.name)
              <> "_json(value."
              <> union.field_name
              <> ")",
          )
        _, _ ->
          generate_object_encoder(
            sb,
            name,
            fn_name,
            merged,
            is_written_into_object,
            ctx,
          )
      }
    }

    Inline(OneOfSchema(schemas:, discriminator:, ..)) -> {
      require_references(name, "oneOf", schemas)
      generate_oneof_encoder(
        sb,
        type_name,
        fn_name,
        schemas,
        discriminator,
        is_written_into_object,
        ctx,
      )
    }

    Inline(AnyOfSchema(schemas:, ..)) -> {
      require_references(name, "anyOf", schemas)
      let sb = generate_anyof_encoder(sb, type_name, fn_name, schemas)
      case is_written_into_object {
        True -> generate_anyof_properties(sb, type_name, fn_name, schemas, ctx)
        False -> sb
      }
    }

    Inline(StringSchema(metadata:, enum_values: [], ..) as schema_obj)
    | Inline(IntegerSchema(metadata:, ..) as schema_obj)
    | Inline(NumberSchema(metadata:, ..) as schema_obj)
    | Inline(BooleanSchema(metadata:) as schema_obj) ->
      generate_simple_encoder(
        sb,
        fn_name,
        schema_dispatch.schema_type(schema_obj),
        case metadata.nullable {
          True ->
            "json.nullable(value, "
            <> schema_dispatch.json_encoder_fn(schema_ref)
            <> ")"
          False -> schema_dispatch.json_encoder_expr(schema_ref, "value")
        },
      )

    Inline(ArraySchema(metadata:, items:, ..)) -> {
      // A top-level nullable array schema gets its type
      // alias rendered as `Option(List(T))`, so the encoder must accept
      // `Option(List(T))` and use `json.nullable(value, ...)` instead
      // of the bare `json.array(...)`.
      let list_type =
        "List(" <> codec_helpers.qualified_schema_ref_type(items) <> ")"
      // Items dispatch through `json_encoder_fn_for_array_items` so the
      // parent schema name is never spliced into an inline-enum
      // encoder reference (the IR collapses array items of inline
      // string-enums to `List(String)`).
      let array_expr =
        "json.array(value, "
        <> json_encoder_fn_for_array_items(items, name, "", ctx)
        <> ")"
      case metadata.nullable {
        True ->
          generate_simple_encoder(
            sb,
            fn_name,
            "Option(" <> list_type <> ")",
            "json.nullable(value, fn(value) { " <> array_expr <> " })",
          )
        False -> generate_simple_encoder(sb, fn_name, list_type, array_expr)
      }
    }

    Reference(..) -> sb
  }
}

/// Encoders exist only for unions of component schemas. The validator
/// rejects the rest, so reaching the panic is a generator bug.
fn require_references(
  name: String,
  keyword: String,
  schemas: List(SchemaRef),
) -> Nil {
  use <- bool.guard(schema_utils.all_references(schemas), Nil)
  panic as {
    "oaspec: "
    <> keyword
    <> " schema '"
    <> name
    <> "' contains inline variant(s) which are not supported for encoder generation. "
    <> "Move all "
    <> keyword
    <> " variants to components/schemas and use $ref instead."
  }
}

/// Open the `<fn_name>_json` function, which returns `json.Json`.
fn open_json_encoder(
  sb: se.StringBuilder,
  fn_name: String,
  parameter: String,
  gleam_type: String,
) -> se.StringBuilder {
  sb
  |> se.line(
    "pub fn "
    <> fn_name
    <> "_json("
    <> parameter
    <> ": "
    <> gleam_type
    <> ") -> json.Json {",
  )
}

/// Close the `<fn_name>_json` function and add the `<fn_name>` one, which
/// returns the JSON text.
fn close_json_encoder(
  sb: se.StringBuilder,
  fn_name: String,
  gleam_type: String,
) -> se.StringBuilder {
  sb
  |> se.line("}")
  |> se.blank_line()
  |> se.line(
    "pub fn " <> fn_name <> "(value: " <> gleam_type <> ") -> String {",
  )
  |> se.indent(1, fn_name <> "_json(value) |> json.to_string()")
  |> se.line("}")
  |> se.blank_line()
}

/// Open the function that returns the properties a value adds to the JSON
/// object of an allOf.
fn open_properties_encoder(
  sb: se.StringBuilder,
  fn_name: String,
  parameter: String,
  gleam_type: String,
) -> se.StringBuilder {
  sb
  |> se.line(
    "fn "
    <> fn_name
    <> "_json_properties("
    <> parameter
    <> ": "
    <> gleam_type
    <> ") -> List(#(String, json.Json)) {",
  )
}

/// A call of the function that `open_properties_encoder` opens.
fn properties_call(name: String, value: String) -> String {
  "encode_" <> naming.to_snake_case(name) <> "_json_properties(" <> value <> ")"
}

/// Keeps the last of several pairs with the same key.
const drop_repeated_keys = " |> dict.from_list |> dict.to_list"

fn generate_object_encoder(
  sb: se.StringBuilder,
  name: String,
  fn_name: String,
  object: Merged,
  is_written_into_object: Bool,
  ctx: Context,
) -> se.StringBuilder {
  let Merged(properties:, required:, additional_properties:, unions:, ..) =
    object
  let gleam_type = schema_dispatch.component_type(name)
  // When additional_properties is Typed or Untyped we emit a `base_props`
  // list and merge in dict entries; Forbidden and Unspecified
  // both go through `json.object([...])` directly with no merge.
  let encode_additional_property = case additional_properties {
    Typed(value_ref) ->
      Some(schema_ref_to_json_encoder_fn(
        value_ref,
        name,
        "additional_properties",
        ctx,
      ))
    // Untyped values (Dynamic) are re-encoded using
    // dynamic type inspection to preserve round-trip fidelity.
    Untyped -> Some("encode_dynamic")
    Forbidden | Unspecified -> None
  }

  let all_properties = schema_utils.sorted_entries(properties)
  let field_names =
    dedup.dedup_property_names(list.map(all_properties, fn(entry) { entry.0 }))
  // Filter out readOnly properties -- they should not be sent to the server
  let fields =
    list.zip(all_properties, field_names)
    |> list.filter(fn(field) {
      !schema_utils.schema_ref_is_read_only(field.0.1, ctx)
    })
  let has_omittable =
    list.any(fields, fn(field) {
      let #(#(prop_name, prop_ref), _) = field
      is_omittable(prop_name, prop_ref, required, ctx)
    })

  // The body never reads `value` when it has no additional_properties or
  // union to merge and every field (if any) is a constant (`required` +
  // single-value enum), whose wire literal is emitted directly. The `_json`
  // variant then takes `_value:`. The String variant still pipes through
  // `_json(value)` and keeps its own `value:` binding.
  let all_constant =
    list.all(fields, fn(field) {
      let #(#(prop_name, prop_ref), _) = field
      schema_utils.constant_property_value(prop_ref, prop_name, required)
      != None
    })
  let parameter = case encode_additional_property, unions, all_constant {
    None, [], True -> "_value"
    _, _, _ -> "value"
  }

  // When a property is omittable the encoder switches from a static
  // `[<pairs>]` literal to `list.flatten([<lists>])`, so each omittable
  // property can contribute either an empty list (None) or a singleton
  // pair list (Some).
  // A union contributes a list as well.
  let in_lists = has_omittable || unions != []
  let #(open_list, close_list) = case in_lists {
    True -> #("list.flatten([", "])")
    False -> #("[", "]")
  }
  let #(open_object, close_object) = case is_written_into_object {
    True -> #("", "")
    False -> #("json.object(", ")")
  }
  let close_object = case allof_union.parts_repeat(object, ctx) {
    True -> drop_repeated_keys <> close_object
    False -> close_object
  }
  let sb = case is_written_into_object {
    True -> open_properties_encoder(sb, fn_name, parameter, gleam_type)
    False -> open_json_encoder(sb, fn_name, parameter, gleam_type)
  }
  let sb =
    se.indent(sb, 1, case encode_additional_property {
      Some(_) -> "let base_props = " <> open_list
      None -> open_object <> open_list
    })
  let last_index = list.length(fields) + list.length(unions) - 1
  let sb =
    list.index_fold(fields, sb, fn(sb, field, index) {
      let #(#(prop_name, prop_ref), field_name) = field
      let separator = case index == last_index {
        True -> ""
        False -> ","
      }
      emit_field_encoder(
        sb,
        name,
        prop_name,
        prop_ref,
        field_name,
        required,
        in_lists,
        separator,
        ctx,
      )
    })
  let sb =
    list.fold(unions, sb, fn(sb, union) {
      let properties = properties_call(union.name, "value." <> union.field_name)
      let properties = case allof_union.copied_properties(object, union, ctx) {
        [] -> properties
        [_, ..] as names ->
          "list.filter("
          <> properties
          <> ", fn(property) { !list.contains([\""
          <> string.join(names, "\", \"")
          <> "\"], property.0) })"
      }
      se.indent(sb, 2, properties <> ",")
    })
  let sb = case encode_additional_property {
    Some(encode_value) ->
      sb
      |> se.indent(1, close_list)
      |> se.indent(1, "let extra_props =")
      |> se.indent(2, "dict.to_list(value.additional_properties)")
      |> se.indent(2, "|> list.map(fn(entry) {")
      |> se.indent(3, "let #(k, v) = entry")
      |> se.indent(3, "#(k, " <> encode_value <> "(v))")
      |> se.indent(2, "})")
      |> se.indent(
        1,
        open_object <> "list.append(base_props, extra_props)" <> close_object,
      )
    None -> sb |> se.indent(1, close_list <> close_object)
  }
  case is_written_into_object {
    True ->
      sb
      |> se.line("}")
      |> se.blank_line()
      |> open_json_encoder(fn_name, "value", gleam_type)
      |> se.indent(1, "json.object(" <> properties_call(name, "value") <> ")")
    False -> sb
  }
  |> close_json_encoder(fn_name, gleam_type)
}

/// Emit one element of the encoder's property list: a key/value pair, or
/// a list of pairs when `in_lists` is set.
fn emit_field_encoder(
  sb: se.StringBuilder,
  parent_name: String,
  prop_name: String,
  prop_ref: SchemaRef,
  field_name: String,
  required: List(String),
  in_lists: Bool,
  separator: String,
  ctx: Context,
) -> se.StringBuilder {
  let pair = fn(encoder) { "#(\"" <> prop_name <> "\", " <> encoder <> ")" }
  case is_omittable(prop_name, prop_ref, required, ctx) {
    // Omit the key when the value is None.
    True ->
      sb
      |> se.indent(2, "case value." <> field_name <> " {")
      |> se.indent(3, "option.None -> []")
      |> se.indent(
        3,
        "option.Some(x) -> ["
          <> pair(schema_ref_to_json_encoder(
          "x",
          prop_ref,
          parent_name,
          prop_name,
          ctx,
        ))
          <> "]",
      )
      |> se.indent(2, "}" <> separator)
    False -> {
      let encoder = case
        schema_utils.constant_property_value(prop_ref, prop_name, required),
        schema_utils.schema_ref_is_nullable(prop_ref, ctx)
      {
        // A required inline single-value string-enum
        // property is elided from the generated record; the wire
        // value is fixed at codegen time. Inline `json.string(...)`
        // here so the encoder never tries to read a field that does
        // not exist on the Gleam record.
        Some(constant_value), _ ->
          "json.string(\""
          <> codec_helpers.escape_for_string_literal(constant_value)
          <> "\")"
        // Nullable properties have Gleam type
        // Option(T) and must use json.nullable, not the bare encoder.
        None, True ->
          "json.nullable(value."
          <> field_name
          <> ", "
          <> schema_ref_to_json_encoder_fn(
            prop_ref,
            parent_name,
            prop_name,
            ctx,
          )
          <> ")"
        None, False ->
          schema_ref_to_json_encoder(
            "value." <> field_name,
            prop_ref,
            parent_name,
            prop_name,
            ctx,
          )
      }
      se.indent(sb, 2, case in_lists {
        True -> "[" <> pair(encoder) <> "]" <> separator
        False -> pair(encoder) <> separator
      })
    }
  }
}

fn generate_enum_encoder(
  sb: se.StringBuilder,
  type_name: String,
  fn_name: String,
  enum_values: List(String),
  ctx: Context,
) -> se.StringBuilder {
  let gleam_type = "types." <> type_name
  let variants =
    list.zip(
      ir_build.enum_variant_names(type_name, enum_values, ctx),
      enum_values,
    )
  let emit_variants = fn(sb) {
    use sb, #(variant, value) <- list.fold(variants, sb)
    se.indent(sb, 2, "types." <> variant <> " -> \"" <> value <> "\"")
  }
  sb
  |> open_json_encoder(fn_name, "value", gleam_type)
  |> se.indent(1, "let str = case value {")
  |> emit_variants
  |> se.indent(1, "}")
  |> se.indent(1, "json.string(str)")
  |> close_json_encoder(fn_name, gleam_type)
  // Plain string version for URL/header serialization (no JSON quotes)
  |> se.line(
    "pub fn "
    <> fn_name
    <> "_to_string(value: "
    <> gleam_type
    <> ") -> String {",
  )
  |> se.indent(1, "case value {")
  |> emit_variants
  |> se.indent(1, "}")
  |> se.line("}")
  |> se.blank_line()
}

/// oneOf encoder: pattern match on tagged union variants
fn generate_oneof_encoder(
  sb: se.StringBuilder,
  type_name: String,
  fn_name: String,
  schemas: List(SchemaRef),
  discriminator: Option(openapi.Discriminator),
  is_written_into_object: Bool,
  ctx: Context,
) -> se.StringBuilder {
  let gleam_type = "types." <> type_name
  let emit_case = fn(
    sb,
    encode_variant: fn(SchemaRef, String, String) -> String,
  ) {
    let sb = se.indent(sb, 1, "case value {")
    list.fold(schemas, sb, fn(sb, schema_ref) {
      case schema_ref {
        Reference(name:, ref:) -> {
          let #(binding, inner) = case discriminator {
            Some(discriminator) ->
              discriminated_inner(discriminator, name, ref, ctx)
            None -> #("inner", "inner")
          }
          se.indent(
            sb,
            2,
            gleam_type
              <> naming.schema_to_type_name(name)
              <> "("
              <> binding
              <> ") -> "
              <> encode_variant(schema_ref, name, inner),
          )
        }
        Inline(_) -> sb
      }
    })
    |> se.indent(1, "}")
  }
  let sb =
    sb
    |> open_json_encoder(fn_name, "value", gleam_type)
    |> emit_case(fn(schema_ref, _name, inner) {
      schema_dispatch.json_encoder_expr(schema_ref, inner)
    })
    |> close_json_encoder(fn_name, gleam_type)
  use <- bool.guard(!is_written_into_object, sb)
  sb
  |> open_properties_encoder(fn_name, "value", gleam_type)
  |> emit_case(fn(_schema_ref, name, inner) { properties_call(name, inner) })
  |> se.line("}")
  |> se.blank_line()
}

/// The properties of an anyOf inside an allOf: those of every variant that
/// is present.
fn generate_anyof_properties(
  sb: se.StringBuilder,
  type_name: String,
  fn_name: String,
  schemas: List(SchemaRef),
  ctx: Context,
) -> se.StringBuilder {
  let sb =
    sb
    |> open_properties_encoder(fn_name, "value", "types." <> type_name)
    |> se.indent(1, "list.flatten([")
  list.fold(schemas, sb, fn(sb, schema_ref) {
    case schema_ref {
      Reference(name:, ..) ->
        sb
        |> se.indent(2, "case value." <> naming.to_snake_case(name) <> " {")
        |> se.indent(3, "option.Some(v) -> " <> properties_call(name, "v"))
        |> se.indent(3, "option.None -> []")
        |> se.indent(2, "},")
      Inline(_) -> sb
    }
  })
  |> se.indent(1, case allof_union.variants_repeat(schemas, ctx) {
    True -> "])" <> drop_repeated_keys
    False -> "])"
  })
  |> se.line("}")
  |> se.blank_line()
}

/// anyOf encoder: encode the first non-None field from the record
fn generate_anyof_encoder(
  sb: se.StringBuilder,
  type_name: String,
  fn_name: String,
  schemas: List(SchemaRef),
) -> se.StringBuilder {
  let gleam_type = "types." <> type_name
  let sb = open_json_encoder(sb, fn_name, "value", gleam_type)
  let sb =
    list.fold(schemas, sb, fn(sb, schema_ref) {
      case schema_ref {
        Reference(name:, ..) ->
          sb
          |> se.indent(1, "case value." <> naming.to_snake_case(name) <> " {")
          |> se.indent(
            2,
            "option.Some(v) -> "
              <> schema_dispatch.json_encoder_expr(schema_ref, "v"),
          )
          |> se.indent(2, "option.None ->")
        Inline(_) -> sb
      }
    })
    |> se.indent(list.length(schemas) + 1, "json.null()")
  // Close all the case expressions
  list.fold(schemas, sb, fn(sb, _) { se.indent(sb, 1, "}") })
  |> close_json_encoder(fn_name, gleam_type)
}

/// Generate an encoder whose body is the single expression `json_expr`.
/// Used for primitive types and arrays.
fn generate_simple_encoder(
  sb: se.StringBuilder,
  fn_name: String,
  gleam_type: String,
  json_expr: String,
) -> se.StringBuilder {
  sb
  |> open_json_encoder(fn_name, "value", gleam_type)
  |> se.indent(1, json_expr)
  |> close_json_encoder(fn_name, gleam_type)
}

/// Convert a SchemaRef to a json.Json encoder expression.
/// Returns an expression that produces json.Json (not String). `ctx`
/// is threaded so inline-enum encoder names can be disambiguated
/// against existing component schema names.
fn schema_ref_to_json_encoder(
  value_expr: String,
  ref: SchemaRef,
  parent_name: String,
  prop_name: String,
  ctx: Context,
) -> String {
  case ref {
    Inline(StringSchema(enum_values: [_, ..], ..)) ->
      schema_ref_to_json_encoder_fn(ref, parent_name, prop_name, ctx)
      <> "("
      <> value_expr
      <> ")"
    Inline(ArraySchema(items:, ..)) -> {
      // Array items skip the inline-enum encoder dispatch — the IR
      // collapses item types to bare primitives, so the encoder must
      // match.
      let inner_fn =
        json_encoder_fn_for_array_items(items, parent_name, prop_name, ctx)
      "json.array(" <> value_expr <> ", " <> inner_fn <> ")"
    }
    _ -> schema_dispatch.json_encoder_expr(ref, value_expr)
  }
}

/// Convert a SchemaRef to a json.Json encoder function reference.
/// Used for json.nullable(value, <fn>) and json.array(list, <fn>).
fn schema_ref_to_json_encoder_fn(
  ref: SchemaRef,
  parent_name: String,
  prop_name: String,
  ctx: Context,
) -> String {
  case ref {
    Inline(StringSchema(enum_values:, ..)) if enum_values != [] -> {
      "encode_"
      <> naming.to_snake_case(ir_build.inline_enum_type_name_for(
        parent_name,
        prop_name,
        ctx,
      ))
      <> "_json"
    }
    Inline(ArraySchema(items:, ..)) -> {
      let inner =
        json_encoder_fn_for_array_items(items, parent_name, prop_name, ctx)
      "fn(items) { json.array(items, " <> inner <> ") }"
    }
    _ -> schema_dispatch.json_encoder_fn(ref)
  }
}

/// Encoder-fn shape for array items. Falls back to the plain
/// primitive / Reference dispatch and recurses only on nested arrays
/// — matching the field-type collapse the IR does on inline enum
/// items.
fn json_encoder_fn_for_array_items(
  ref: SchemaRef,
  parent_name: String,
  prop_name: String,
  ctx: Context,
) -> String {
  case ref {
    Inline(ArraySchema(..)) ->
      schema_ref_to_json_encoder_fn(ref, parent_name, prop_name, ctx)
    _ -> schema_dispatch.json_encoder_fn(ref)
  }
}

/// Append `name` to `imports` if it isn't already there. Used by the
/// import builder to keep the list deterministic when more than one
/// codepath wants the same module (optional-non-nullable encoding needs
/// `gleam/option` and `gleam/list` even when additionalProperties
/// handling already pulled them in).
fn ensure_import(imports: List(String), name: String) -> List(String) {
  use <- bool.guard(list.contains(imports, name), imports)
  list.append(imports, [name])
}
