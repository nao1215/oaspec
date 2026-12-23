import gleam/bool
import gleam/dict
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/set.{type Set}
import gleam/string
import oaspec/internal/codegen/allof_merge
import oaspec/internal/codegen/codec_helpers
import oaspec/internal/codegen/context.{
  type Context, type GeneratedFile, GeneratedFile,
}
import oaspec/internal/codegen/import_analysis
import oaspec/internal/codegen/schema_dispatch
import oaspec/internal/codegen/schema_utils
import oaspec/internal/openapi/schema
import oaspec/internal/util/naming
import oaspec/internal/util/string_extra as se
import oaspec/openapi.{
  type SchemaObject, type SchemaRef, AllOfSchema, ArraySchema, Inline,
  IntegerSchema, NumberSchema, ObjectSchema, Reference, StringSchema, Typed,
  Untyped,
}

type GuardFunction {
  GuardFunction(
    name: String,
    docs: List(String),
    param_decl: String,
    return_type: String,
    body: String,
  )
}

/// Check whether a named component schema has a composite validator.
/// Used by server/client generators to decide whether to emit guard calls.
pub fn schema_has_validator(name: String, ctx: Context) -> Bool {
  schema_has_validator_visiting(name, ctx, [])
}

/// Cycle-aware variant. `visiting` is the stack of schema names whose
/// `schema_has_validator` evaluation is currently in flight. When a
/// nested-record check would recurse back into one of them (e.g. a
/// recursive `Comment` schema whose `replies` is `array<Comment>`, or
/// mutually-recursive `User` ↔ `Link`), we short-circuit the loop by
/// returning `False` for that arm — the schema can still earn a
/// validator through other (non-cyclic) constraints.
fn schema_has_validator_visiting(
  name: String,
  ctx: Context,
  visiting: List(String),
) -> Bool {
  use <- bool.guard(when: list.contains(visiting, name), return: False)
  case context.spec(ctx).components {
    Some(components) ->
      case dict.get(components.schemas, name) {
        Ok(schema_ref) ->
          !is_internal_schema(schema_ref)
          && collect_guard_calls(name, schema_ref, ctx, [name, ..visiting])
          != []
        // An unknown schema name simply has no validator.
        Error(Nil) -> False
      }
    None -> False
  }
}

/// Whether a schema is an allOf helper no type is generated for.
fn is_internal_schema(schema_ref: SchemaRef) -> Bool {
  case schema_ref {
    Inline(schema_obj) -> schema.get_metadata(schema_obj).internal
    Reference(..) -> False
  }
}

/// Generate guard/validation functions from OpenAPI schemas that have constraints.
pub fn generate(ctx: Context) -> List(GeneratedFile) {
  let schemas = context.component_schemas(ctx)
  let field_validators =
    list.flat_map(schemas, fn(entry) {
      collect_guard_functions(entry.0, entry.1, ctx)
    })
    |> dedupe_guard_functions
  // The schemas that get a composite validator.
  let guarded =
    list.filter_map(schemas, fn(entry) {
      let #(name, schema_ref) = entry
      case collect_guard_calls(name, schema_ref, ctx, []) {
        [] -> Error(Nil)
        calls ->
          Ok(GuardedSchema(
            name:,
            gleam_type: composite_validator_type(name, schema_ref, ctx),
            is_record: is_record(schema_ref, ctx),
            calls:,
          ))
      }
    })
  let functions =
    list.append(
      field_validators,
      list.map(guarded, build_composite_guard_function),
    )
  case functions {
    [] -> []
    [_, ..] -> [
      GeneratedFile(
        path: "guards.gleam",
        content: render_module(guard_imports(schemas, guarded, ctx), functions),
        target: context.SharedTarget,
        write_mode: context.Overwrite,
      ),
    ]
  }
}

/// A component schema with at least one constraint to check.
type GuardedSchema {
  GuardedSchema(
    name: String,
    gleam_type: String,
    is_record: Bool,
    calls: List(GuardCall),
  )
}

fn is_record(schema_ref: SchemaRef, ctx: Context) -> Bool {
  case context.resolve_schema_ref(schema_ref, ctx) {
    Ok(ObjectSchema(..)) | Ok(AllOfSchema(..)) -> True
    _ -> False
  }
}

/// Determine which imports are needed based on constraint types present.
/// Constraint values (min/max) are baked as literals at generation time,
/// so gleam/int and gleam/float are only needed for a float `multipleOf`.
/// gleam/json is always imported because the ValidationFailure encoder
/// uses it.
fn guard_imports(
  schemas: List(#(String, SchemaRef)),
  guarded: List(GuardedSchema),
  ctx: Context,
) -> List(String) {
  let constraint_modules =
    list.fold(schemas, set.new(), fn(modules, entry) {
      collect_constraint_modules(modules, entry.1, ctx, set.new())
    })
  let calls = list.flat_map(guarded, fn(schema) { schema.calls })
  // Composite and CompositeList calls merge inner failures into the outer
  // accumulator with `list.append`/`list.reverse`/`list.fold`.
  let merges_failures = list.any(calls, fn(call) { call.kind != Direct })
  let list_needed = set.contains(constraint_modules, "gleam/list")
  // Optional fields are matched with `option.Some` / `option.None`. The
  // bare `Option` type is needed only when a composite signature actually
  // contains `Option(...)`; importing it otherwise trips "Unused imported
  // type" under `--warnings-as-errors`.
  let needs_option = list.any(calls, fn(call) { !call.is_required })
  let option_import = case
    list.any(guarded, fn(schema) {
      string.contains(schema.gleam_type, "Option(")
    })
  {
    True -> "gleam/option.{type Option}"
    False -> "gleam/option"
  }
  import_analysis.needed_modules([
    #(merges_failures && !list_needed, "gleam/list"),
    #(needs_option, option_import),
    #(
      list.any(guarded, fn(schema) { schema.is_record }),
      context.config(ctx).package <> "/types",
    ),
    #(set.contains(constraint_modules, "gleam/int"), "gleam/int"),
    #(set.contains(constraint_modules, "gleam/float"), "gleam/float"),
    #(set.contains(constraint_modules, "gleam/dict"), "gleam/dict.{type Dict}"),
    #(list_needed, "gleam/list"),
    #(set.contains(constraint_modules, "gleam/regexp"), "gleam/regexp"),
    #(set.contains(constraint_modules, "gleam/string"), "gleam/string"),
    #(True, "gleam/json"),
  ])
}

/// The modules the field validators of a schema call.
/// `seen` tracks visited $ref names to break circular references.
fn collect_constraint_modules(
  modules: Set(String),
  schema_ref: SchemaRef,
  ctx: Context,
  seen: Set(String),
) -> Set(String) {
  let #(is_repeated, seen) = case schema_ref {
    Reference(name:, ..) -> #(set.contains(seen, name), set.insert(seen, name))
    Inline(_) -> #(False, seen)
  }
  use <- bool.guard(is_repeated, modules)
  let insert_when = fn(modules, condition, module) {
    case condition {
      True -> set.insert(modules, module)
      False -> modules
    }
  }
  case context.resolve_schema_ref(schema_ref, ctx) {
    // Enum values land as a tagged union, which has no length or pattern
    // to check.
    Ok(StringSchema(enum_values: [], min_length:, max_length:, pattern:, ..)) ->
      modules
      |> insert_when(is_bounded(min_length, max_length), "gleam/string")
      |> insert_when(option.is_some(pattern), "gleam/regexp")
    // Integer and number bounds need no import of their own. A number
    // `multipleOf` check calls `float.truncate` and `int.to_float`.
    Ok(NumberSchema(multiple_of: Some(_), ..)) ->
      modules |> set.insert("gleam/int") |> set.insert("gleam/float")
    Ok(ArraySchema(min_items:, max_items:, unique_items:, ..)) ->
      insert_when(
        modules,
        is_bounded(min_items, max_items) || unique_items,
        "gleam/list",
      )
    Ok(ObjectSchema(properties:, min_properties:, max_properties:, ..)) ->
      dict.values(properties)
      |> list.fold(
        insert_when(
          modules,
          is_bounded(min_properties, max_properties),
          "gleam/dict",
        ),
        fn(modules, property) {
          collect_constraint_modules(modules, property, ctx, seen)
        },
      )
    Ok(AllOfSchema(schemas:, ..)) ->
      list.fold(schemas, modules, fn(modules, member) {
        collect_constraint_modules(modules, member, ctx, seen)
      })
    _ -> modules
  }
}

fn is_bounded(min: Option(a), max: Option(a)) -> Bool {
  option.is_some(min) || option.is_some(max)
}

/// Render the structured guard module to Gleam source.
fn render_module(
  imports: List(String),
  functions: List(GuardFunction),
) -> String {
  let sb =
    se.file_header(context.version)
    |> se.imports(imports)
    |> emit_validation_failure_type()

  list.fold(functions, sb, render_guard_function)
  |> se.to_string()
}

fn render_guard_function(
  sb: se.StringBuilder,
  function: GuardFunction,
) -> se.StringBuilder {
  let sb =
    list.fold(function.docs, sb, fn(sb, doc) { sb |> se.line("/// " <> doc) })
  let sb =
    sb
    |> se.line(
      "pub fn "
      <> function.name
      <> "("
      <> function.param_decl
      <> ") -> "
      <> function.return_type
      <> " {",
    )
  let sb =
    function.body
    |> string.split(on: "\n")
    |> list.fold(sb, fn(sb, line) { sb |> se.line(line) })
  sb
  |> se.line("}")
  |> se.blank_line()
}

/// Collapse field validators whose bodies are identical (the case that
/// arises when an allOf parent's constrained property is flattened into
/// multiple children). The one whose name sorts first is kept; the others
/// become one-line stubs that forward to it. The composite validators
/// continue to call the per-field validators by the original names, so
/// call-site code is unchanged.
fn dedupe_guard_functions(
  functions: List(GuardFunction),
) -> List(GuardFunction) {
  let canonical_names =
    list.fold(functions, dict.new(), fn(names, function) {
      use existing <- dict.upsert(names, dedupe_key(function))
      case existing {
        Some(existing) ->
          case string.compare(function.name, existing) {
            order.Lt -> function.name
            order.Eq | order.Gt -> existing
          }
        None -> function.name
      }
    })
  list.map(functions, fn(function) {
    case dict.get(canonical_names, dedupe_key(function)) {
      Ok(canonical_name) if canonical_name != function.name ->
        GuardFunction(..function, body: "  " <> canonical_name <> "(value)")
      Ok(_) | Error(Nil) -> function
    }
  })
}

fn dedupe_key(function: GuardFunction) -> String {
  function.param_decl <> "->" <> function.return_type <> "{\n" <> function.body
}

/// The field validators of a component schema: one per constraint of the
/// schema itself or, for an object, of each of its properties.
fn collect_guard_functions(
  name: String,
  schema_ref: SchemaRef,
  ctx: Context,
) -> List(GuardFunction) {
  let name = case schema_ref {
    Inline(_) -> name
    Reference(name: target, ..) -> target
  }
  case context.resolve_schema_ref(schema_ref, ctx) {
    Ok(ObjectSchema(properties:, ..) as schema_obj) ->
      list.append(
        list.map(property_count_constraints(schema_obj), build_guard_function(
          name,
          "",
          _,
        )),
        schema_utils.sorted_entries(properties)
          |> list.flat_map(fn(entry) {
            let #(prop_name, prop_ref) = entry
            case context.resolve_schema_ref(prop_ref, ctx) {
              Ok(property) ->
                list.map(value_constraints(property), build_guard_function(
                  name,
                  prop_name,
                  _,
                ))
              // nolint: thrown_away_error -- the resolver reports the ref error separately
              Error(_) -> []
            }
          }),
      )
    Ok(AllOfSchema(metadata:, schemas:)) -> {
      let merged = allof_merge.object(allof_merge.merge(metadata, schemas, ctx))
      collect_guard_functions(name, Inline(merged), ctx)
    }
    Ok(schema_obj) ->
      list.map(value_constraints(schema_obj), build_guard_function(name, "", _))
    // nolint: thrown_away_error -- the resolver reports the ref error separately
    Error(_) -> []
  }
}

/// One constraint a value is checked against, and the source of its check.
type Constraint {
  Constraint(
    /// Last part of the validator's name.
    suffix: String,
    /// What the validator's doc comment says it validates.
    subject: String,
    gleam_type: String,
    /// The body of the validator, given the JSON property name to report.
    body: fn(String) -> List(String),
  )
}

/// The constraints on a string, number or array value, in the order they are
/// checked.
fn value_constraints(schema_obj: SchemaObject) -> List(Constraint) {
  case schema_obj {
    // Enums emit a tagged-union type, not a `String` field, so a
    // length / pattern guard would not type-check. The enum's own
    // decoder already constrains the value to the spec's variants,
    // which is the strictest check available.
    StringSchema(enum_values: [], min_length:, max_length:, pattern:, ..) -> {
      let bound = fn(operator, keyword, phrase) {
        fn(limit) {
          let unit = case limit {
            1 -> " character"
            _ -> " characters"
          }
          Bound(
            operator:,
            limit: int.to_string(limit),
            keyword:,
            message: phrase <> int.to_string(limit) <> unit,
          )
        }
      }
      list.append(
        range_constraint(
          "length",
          "string length",
          "String",
          Measured("len", "string.length"),
          option.map(min_length, bound("<", "minLength", "must be at least ")),
          option.map(max_length, bound(">", "maxLength", "must be at most ")),
        ),
        case pattern {
          Some(pattern) -> [pattern_constraint(pattern)]
          None -> []
        },
      )
    }

    IntegerSchema(
      minimum:,
      maximum:,
      exclusive_minimum:,
      exclusive_maximum:,
      multiple_of:,
      ..,
    ) ->
      list.append(
        number_constraints(
          "integer",
          "Int",
          "",
          option.map(minimum, int.to_string),
          option.map(maximum, int.to_string),
          option.map(exclusive_minimum, int.to_string),
          option.map(exclusive_maximum, int.to_string),
        ),
        case multiple_of {
          Some(divisor) -> [integer_multiple_constraint(int.to_string(divisor))]
          None -> []
        },
      )

    NumberSchema(
      minimum:,
      maximum:,
      exclusive_minimum:,
      exclusive_maximum:,
      multiple_of:,
      ..,
    ) ->
      list.append(
        number_constraints(
          "float",
          "Float",
          ".",
          option.map(minimum, float.to_string),
          option.map(maximum, float.to_string),
          option.map(exclusive_minimum, float.to_string),
          option.map(exclusive_maximum, float.to_string),
        ),
        case multiple_of {
          Some(divisor) -> [float_multiple_constraint(float.to_string(divisor))]
          None -> []
        },
      )

    ArraySchema(min_items:, max_items:, unique_items:, ..) ->
      list.append(
        range_constraint(
          "length",
          "list length",
          "List(a)",
          Measured("len", "list.length"),
          option.map(min_items, count_bound(
            _,
            "<",
            "minItems",
            "at least",
            "items",
          )),
          option.map(max_items, count_bound(
            _,
            ">",
            "maxItems",
            "at most",
            "items",
          )),
        ),
        case unique_items {
          True -> [unique_items_constraint()]
          False -> []
        },
      )

    _ -> []
  }
}

/// The `minProperties` / `maxProperties` constraint of an object.
///
/// Its validator takes `Dict(k, v)`, which only matches schemas whose
/// generated type carries an `additional_properties` field. A closed record
/// (`Forbidden` / `Unspecified`) has no Dict view, and with a fixed set of
/// declared properties the count is determined at codegen time anyway.
fn property_count_constraints(schema_obj: SchemaObject) -> List(Constraint) {
  case schema_obj {
    ObjectSchema(
      min_properties: min,
      max_properties: max,
      additional_properties: Typed(_),
      ..,
    )
    | ObjectSchema(
        min_properties: min,
        max_properties: max,
        additional_properties: Untyped,
        ..,
      ) ->
      range_constraint(
        "properties",
        "property count",
        "Dict(k, v)",
        Measured("count", "dict.size"),
        option.map(min, count_bound(
          _,
          "<",
          "minProperties",
          "at least",
          "properties",
        )),
        option.map(max, count_bound(
          _,
          ">",
          "maxProperties",
          "at most",
          "properties",
        )),
      )
    _ -> []
  }
}

/// What a range check compares with its limits.
type Subject {
  Value
  /// The result of `function(value)`, bound to `variable` first.
  Measured(variable: String, function: String)
}

/// One end of a range. The check fails when `<subject> <operator> <limit>`
/// holds, so an inclusive minimum uses `<` and an exclusive one `<=`.
type Bound {
  Bound(operator: String, limit: String, keyword: String, message: String)
}

fn count_bound(
  limit: Int,
  operator: String,
  keyword: String,
  direction: String,
  noun: String,
) -> Bound {
  let limit = int.to_string(limit)
  Bound(
    operator:,
    limit:,
    keyword:,
    message: "must have " <> direction <> " " <> limit <> " " <> noun,
  )
}

/// The range constraints of an integer or a number. `dot` turns the integer
/// comparison operators into the float ones.
fn number_constraints(
  kind: String,
  gleam_type: String,
  dot: String,
  minimum: Option(String),
  maximum: Option(String),
  exclusive_minimum: Option(String),
  exclusive_maximum: Option(String),
) -> List(Constraint) {
  let bound = fn(operator, keyword, phrase) {
    fn(limit) {
      Bound(
        operator: operator <> dot,
        limit:,
        keyword:,
        message: phrase <> limit,
      )
    }
  }
  list.append(
    range_constraint(
      "range",
      kind <> " range",
      gleam_type,
      Value,
      option.map(minimum, bound("<", "minimum", "must be at least ")),
      option.map(maximum, bound(">", "maximum", "must be at most ")),
    ),
    range_constraint(
      "exclusive_range",
      kind <> " exclusive range",
      gleam_type,
      Value,
      option.map(
        exclusive_minimum,
        bound("<=", "exclusiveMinimum", "must be greater than "),
      ),
      option.map(
        exclusive_maximum,
        bound(">=", "exclusiveMaximum", "must be less than "),
      ),
    ),
  )
}

fn range_constraint(
  suffix: String,
  subject: String,
  gleam_type: String,
  compared: Subject,
  min: Option(Bound),
  max: Option(Bound),
) -> List(Constraint) {
  let bounds = option.values([min, max])
  use <- bool.guard(bounds == [], [])
  let #(prelude, variable) = case compared {
    Value -> #([], "value")
    Measured(variable:, function:) -> #(
      ["  let " <> variable <> " = " <> function <> "(value)"],
      variable,
    )
  }
  [
    Constraint(suffix:, subject:, gleam_type:, body: fn(field) {
      list.append(prelude, range_check_lines(variable, field, bounds, "  "))
    }),
  ]
}

fn range_check_lines(
  variable: String,
  field: String,
  bounds: List(Bound),
  indent: String,
) -> List(String) {
  case bounds {
    [] -> []
    [bound, ..rest] -> {
      let condition = variable <> " " <> bound.operator <> " " <> bound.limit
      let failure =
        validation_failure_literal(field, bound.keyword, bound.message)
      let otherwise = case rest {
        [] -> [indent <> "  False -> Ok(value)"]
        [_, ..] -> [
          indent <> "  False ->",
          ..range_check_lines(variable, field, rest, indent <> "    ")
        ]
      }
      list.flatten([
        [
          indent <> "case " <> condition <> " {",
          indent <> "  True -> " <> failure,
        ],
        otherwise,
        [indent <> "}"],
      ])
    }
  }
}

fn pattern_constraint(pattern: String) -> Constraint {
  Constraint(
    suffix: "pattern",
    subject: "string pattern",
    gleam_type: "String",
    body: fn(field) {
      let mismatch =
        validation_failure_literal(
          field,
          "pattern",
          "must match pattern: " <> pattern,
        )
      let invalid_pattern =
        validation_failure_dynamic(
          field,
          "invalidPattern",
          gleam_string_literal("invalid pattern: " <> pattern <> ": ")
            <> " <> error",
        )
      [
        "  case regexp.from_string(" <> gleam_string_literal(pattern) <> ") {",
        "    Ok(re) -> case regexp.check(re, value) {",
        "      True -> Ok(value)",
        "      False -> " <> mismatch,
        "    }",
        "    Error(regexp.CompileError(error:, ..)) -> " <> invalid_pattern,
        "  }",
      ]
    },
  )
}

fn integer_multiple_constraint(divisor: String) -> Constraint {
  Constraint(
    suffix: "multiple_of",
    subject: "integer multipleOf",
    gleam_type: "Int",
    body: fn(field) {
      [
        "  case value % " <> divisor <> " == 0 {",
        "    False -> " <> not_a_multiple(field, divisor),
        "    True -> Ok(value)",
        "  }",
      ]
    },
  )
}

fn float_multiple_constraint(divisor: String) -> Constraint {
  Constraint(
    suffix: "multiple_of",
    subject: "float multipleOf",
    gleam_type: "Float",
    // The remainder is computed as a truncation-toward-zero modulo.
    body: fn(field) {
      [
        "  let remainder = value -. int.to_float(float.truncate(value /. "
          <> divisor
          <> ")) *. "
          <> divisor,
        "  case remainder == 0.0 || remainder == -0.0 {",
        "    False -> " <> not_a_multiple(field, divisor),
        "    True -> Ok(value)",
        "  }",
      ]
    },
  )
}

fn not_a_multiple(field: String, divisor: String) -> String {
  validation_failure_literal(
    field,
    "multipleOf",
    "must be a multiple of " <> divisor,
  )
}

fn unique_items_constraint() -> Constraint {
  Constraint(
    suffix: "unique",
    subject: "unique items",
    gleam_type: "List(a)",
    body: fn(field) {
      [
        "  case list.length(value) == list.length(list.unique(value)) {",
        "    True -> Ok(value)",
        "    False -> "
          <> validation_failure_literal(
          field,
          "uniqueItems",
          "items must be unique",
        ),
        "  }",
      ]
    },
  )
}

/// Build the validator of one constraint. `prop_name` is empty when the
/// constraint is on the schema itself.
fn build_guard_function(
  schema_name: String,
  prop_name: String,
  constraint: Constraint,
) -> GuardFunction {
  let field_label = case prop_name {
    "" -> ""
    _ -> "." <> prop_name
  }
  GuardFunction(
    name: guard_function_name(schema_name, prop_name, constraint.suffix),
    docs: [
      "Validate "
      <> constraint.subject
      <> " for "
      <> schema_name
      <> field_label
      <> ".",
    ],
    param_decl: "value: " <> constraint.gleam_type,
    return_type: "Result(" <> constraint.gleam_type <> ", ValidationFailure)",
    body: string.join(constraint.body(prop_name), "\n"),
  )
}

/// Build the guard function name from schema name, property name, and constraint type.
fn guard_function_name(
  schema_name: String,
  prop_name: String,
  constraint: String,
) -> String {
  let base = naming.to_snake_case(schema_name)
  case prop_name {
    // The `_root_` infix separates a schema-level validator on a
    // hoisted inline-array component schema from the parent's
    // field-level validator with the same constraint kind. Without
    // it, when a hoisted child's snake-case name equals
    // `<parent>_<field>`, both validators collide on the same
    // `pub fn` name.
    "" -> "validate_" <> base <> "_root_" <> constraint
    _ ->
      "validate_"
      <> base
      <> "_"
      <> naming.to_snake_case(prop_name)
      <> "_"
      <> constraint
  }
}

/// Render a runtime string literal for generated Gleam source.
fn gleam_string_literal(value: String) -> String {
  let escaped =
    value
    |> string.replace("\\", "\\\\")
    |> string.replace("\"", "\\\"")
    |> string.replace("\n", "\\n")
    |> string.replace("\r", "\\r")
    |> string.replace("\t", "\\t")
  "\"" <> escaped <> "\""
}

/// Emit the `ValidationFailure` type and its JSON encoder. Always
/// generated when guards.gleam is generated (i.e. whenever any schema
/// has constraints), so that routers and clients can rely on the
/// structured shape.
fn emit_validation_failure_type(sb: se.StringBuilder) -> se.StringBuilder {
  sb
  |> se.doc_comment("A single field-level validation failure.")
  |> se.doc_comment(
    "Composite validators return `List(ValidationFailure)` so callers can build structured 422 bodies and clients can branch per-field instead of parsing prose messages. `field` is the JSON property name (empty for top-level constraints), `code` is a JSON Schema keyword like `minLength` / `maximum` / `pattern`, and `message` is human-readable.",
  )
  |> se.line("pub type ValidationFailure {")
  |> se.indent(
    1,
    "ValidationFailure(field: String, code: String, message: String)",
  )
  |> se.line("}")
  |> se.blank_line()
  |> se.doc_comment(
    "Encode a `ValidationFailure` as JSON for emitting 422 response bodies.",
  )
  |> se.line(
    "pub fn validation_failure_to_json(failure: ValidationFailure) -> json.Json {",
  )
  |> se.indent(1, "json.object([")
  |> se.indent(2, "#(\"field\", json.string(failure.field)),")
  |> se.indent(2, "#(\"code\", json.string(failure.code)),")
  |> se.indent(2, "#(\"message\", json.string(failure.message)),")
  |> se.indent(1, "])")
  |> se.line("}")
  |> se.blank_line()
}

/// Build a Gleam source expression that constructs a
/// `Error(ValidationFailure(...))` with the given field / code / message.
fn validation_failure_literal(
  field: String,
  code: String,
  message: String,
) -> String {
  validation_failure_dynamic(field, code, gleam_string_literal(message))
}

/// Like `validation_failure_literal` but the `message` is an arbitrary
/// Gleam source expression evaluated at runtime (e.g. a string-concat
/// pulling the regex compile error). Caller is responsible for the
/// expression already being valid Gleam source.
fn validation_failure_dynamic(
  field: String,
  code: String,
  message_expr: String,
) -> String {
  "Error(ValidationFailure(field: "
  <> gleam_string_literal(field)
  <> ", code: "
  <> gleam_string_literal(code)
  <> ", message: "
  <> message_expr
  <> "))"
}

fn build_composite_guard_function(schema: GuardedSchema) -> GuardFunction {
  GuardFunction(
    name: "validate_" <> naming.to_snake_case(schema.name),
    docs: [
      "Validate all constraints for "
        <> naming.schema_to_type_name(schema.name)
        <> ".",
      "Auto-calls all field validators and collects failures.",
    ],
    param_decl: "value: " <> schema.gleam_type,
    return_type: "Result(" <> schema.gleam_type <> ", List(ValidationFailure))",
    body: string.join(
      list.flatten([
        ["  let errors = []"],
        list.flat_map(schema.calls, guard_call_lines),
        [
          "  case errors {",
          "    [] -> Ok(value)",
          "    _ -> Error(errors)",
          "  }",
        ],
      ]),
      "\n",
    ),
  )
}

/// The statement that runs one validator and adds its failures to `errors`.
fn guard_call_lines(call: GuardCall) -> List(String) {
  let indent_rest = fn(lines, prefix, indent) {
    case lines {
      [] -> []
      [first, ..rest] -> [
        prefix <> first,
        ..list.map(rest, fn(line) { indent <> line })
      ]
    }
  }
  use <- bool.guard(
    call.is_required,
    indent_rest(run_guard(call, call.accessor), "  let errors = ", "  "),
  )
  let variable = case call.kind {
    Direct | Composite -> "v"
    CompositeList -> "items"
  }
  // A field whose static type is `Option(Option(T))` (optional +
  // nullable-via-alias) is a no-op for both `None` (absent) and
  // `Some(None)` (explicit null) — the constraint only applies when a value
  // is actually present.
  let #(present, absent) = case call.extra_unwrap {
    True -> #("option.Some(option.Some(" <> variable <> "))", "_")
    False -> #("option.Some(" <> variable <> ")", "option.None")
  }
  list.flatten([
    ["  let errors = case " <> call.accessor <> " {"],
    indent_rest(run_guard(call, variable), "    " <> present <> " -> ", "    "),
    ["    " <> absent <> " -> errors", "  }"],
  ])
}

/// The expression that checks `value`: `errors` with any failure added.
fn run_guard(call: GuardCall, value: String) -> List(String) {
  case call.kind {
    Direct -> [
      "case " <> call.guard_fn <> "(" <> value <> ") {",
      "  Ok(_) -> errors",
      "  Error(failure) -> [failure, ..errors]",
      "}",
    ]
    // Nested-record validators return
    // `Result(_, List(ValidationFailure))`; merge their failure
    // list into the outer accumulator.
    Composite -> [
      "case " <> call.guard_fn <> "(" <> value <> ") {",
      "  Ok(_) -> errors",
      "  Error(failures) -> list.append(list.reverse(failures), errors)",
      "}",
    ]
    // Lists of validatable records are folded so
    // every element runs through the inner composite validator.
    CompositeList -> [
      "list.fold(" <> value <> ", errors, fn(errs, item) {",
      "  case " <> call.guard_fn <> "(item) {",
      "    Ok(_) -> errs",
      "    Error(failures) -> list.append(list.reverse(failures), errs)",
      "  }",
      "})",
    ]
  }
}

/// Determine the Gleam type for the composite validator parameter.
/// Non-object / non-allOf schemas (top-level arrays, primitives) go
/// through `schema_type_qualified` so any inner `$ref` items come
/// back with the `types.` prefix; this module imports `types` as a
/// separate qualifier and bare names would resolve as "Unknown type".
fn composite_validator_type(
  name: String,
  schema_ref: SchemaRef,
  ctx: Context,
) -> String {
  let schema = context.resolve_schema_ref(schema_ref, ctx)
  case schema {
    Ok(ObjectSchema(..)) | Ok(AllOfSchema(..)) ->
      "types." <> naming.schema_to_type_name(name)
    Ok(s) -> schema_dispatch.schema_type_qualified(s)
    _ -> "types." <> naming.schema_to_type_name(name)
  }
}

/// Shape of a generated guard invocation.
///
/// - `Direct`: the validator returns `Result(T, ValidationFailure)` —
///   the historical leaf case (range / pattern / length / unique).
/// - `Composite`: the validator returns
///   `Result(T, List(ValidationFailure))` — the per-schema aggregator
///   for a nested record.
/// - `CompositeList`: the field is `List(T)` and each item must be
///   recursively validated against its composite validator.
type GuardCallKind {
  Direct
  Composite
  CompositeList
}

/// A guard call with metadata about whether the field is optional and
/// what shape its validator returns.
///
/// `extra_unwrap` is True when the accessor's runtime type is
/// `Option(Option(T))` — i.e. the field is not in `required` AND
/// references a `nullable: true` primitive (whose alias is itself
/// `Option(T)`). The composite validator must peel both `Option`
/// layers before calling the per-constraint validator.
type GuardCall {
  GuardCall(
    guard_fn: String,
    accessor: String,
    is_required: Bool,
    kind: GuardCallKind,
    extra_unwrap: Bool,
  )
}

/// Collect all guard function calls for a schema's constrained fields.
fn collect_guard_calls(
  name: String,
  schema_ref: SchemaRef,
  ctx: Context,
  visiting: List(String),
) -> List(GuardCall) {
  let direct_call = fn(accessor, is_required, constraint: Constraint) {
    GuardCall(
      guard_fn: guard_function_name(name, "", constraint.suffix),
      accessor:,
      is_required:,
      kind: Direct,
      extra_unwrap: False,
    )
  }
  case context.resolve_schema_ref(schema_ref, ctx) {
    Ok(ObjectSchema(properties:, required:, ..) as schema_obj) ->
      list.append(
        schema_utils.sorted_entries(properties)
          |> list.flat_map(fn(entry) {
            let #(prop_name, prop_ref) = entry
            // A `required: true` AND `nullable: true` field still
            // renders as `Option(<T>)` in the generated record (every
            // nullable field is wrapped). Treat it like an optional
            // field so the dispatch lands on the unwrap arm.
            let is_required =
              list.contains(required, prop_name)
              && !schema_utils.schema_ref_is_nullable(prop_ref, ctx)
            collect_field_guard_calls(
              name,
              prop_name,
              prop_ref,
              is_required,
              ctx,
              visiting,
            )
          }),
        property_count_constraints(schema_obj)
          |> list.map(direct_call("value.additional_properties", True, _)),
      )
    Ok(AllOfSchema(metadata:, schemas:)) -> {
      let merged = allof_merge.object(allof_merge.merge(metadata, schemas, ctx))
      collect_guard_calls(name, Inline(merged), ctx, visiting)
    }
    // A top-level `nullable: true` schema renders the composite's
    // `value` parameter as `Option(<T>)`, so the inner constraint
    // validators must be reached via the `Some(v) -> validator(v)`
    // unwrap arm.
    Ok(schema_obj) -> {
      let is_required = !schema.is_nullable(schema_obj)
      list.map(value_constraints(schema_obj), direct_call(
        "value",
        is_required,
        _,
      ))
    }
    // nolint: thrown_away_error -- the resolver reports the ref error separately
    Error(_) -> []
  }
}

/// Collect guard calls for a single field.
///
/// `visiting` is propagated from `collect_guard_calls` so the
/// nested-record (`Composite` / `CompositeList`) branches can break
/// schema-graph cycles when deciding whether to emit a recursive call.
fn collect_field_guard_calls(
  schema_name: String,
  prop_name: String,
  prop_ref: SchemaRef,
  is_required: Bool,
  ctx: Context,
  visiting: List(String),
) -> List(GuardCall) {
  // Unresolved `$ref`s surface through the resolver elsewhere.
  case context.resolve_schema_ref(prop_ref, ctx) {
    // nolint: thrown_away_error -- see above
    Error(_) -> []
    Ok(property) -> {
      // The double-Option shape arises only when the field is not in
      // `required` AND the referenced schema's type alias itself unwraps
      // to `Option(...)` (nullable primitive / array — alias is
      // `pub type X = Option(<inner>)`). Nullable objects / unions keep a
      // record / union alias and only pick up the outer wrap.
      let extra_unwrap = case prop_ref {
        Reference(..) ->
          !is_required && codec_helpers.has_bare_option_type(Inline(property))
        Inline(_) -> False
      }
      let call = fn(guard_fn, kind) {
        GuardCall(
          guard_fn:,
          accessor: "value." <> naming.to_snake_case(prop_name),
          is_required:,
          kind:,
          extra_unwrap:,
        )
      }
      let composite_call = fn(target, kind) {
        case target {
          Reference(name:, ..) ->
            case schema_has_validator_visiting(name, ctx, visiting) {
              True -> [call("validate_" <> naming.to_snake_case(name), kind)]
              False -> []
            }
          Inline(_) -> []
        }
      }
      let direct_calls =
        list.map(value_constraints(property), fn(constraint) {
          call(
            guard_function_name(schema_name, prop_name, constraint.suffix),
            Direct,
          )
        })
      let nested_calls = case property {
        // When the array's items are a `$ref` to a schema
        // that has its own composite validator, fold over the list and
        // run the inner validator on every element. Without this, an
        // out-of-range element in `Poll.options` (where each option has
        // a constrained `weight`) silently passes the outer
        // `validate_poll`.
        ArraySchema(items:, ..) -> composite_call(items, CompositeList)
        // A property whose schema is a `$ref` to a record
        // type with its own composite validator should propagate that
        // record's failures into the outer aggregator, so out-of-range
        // nested fields do not slip past `validate_<outer>`.
        ObjectSchema(..) -> composite_call(prop_ref, Composite)
        _ -> []
      }
      list.append(direct_calls, nested_calls)
    }
  }
}
