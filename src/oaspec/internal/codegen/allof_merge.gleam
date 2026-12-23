import gleam/bool
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/set.{type Set}
import oaspec/internal/codegen/context.{type Context}
import oaspec/internal/openapi/dedup
import oaspec/openapi.{
  type AdditionalProperties, type SchemaMetadata, type SchemaObject,
  type SchemaRef, AllOfSchema, AnyOfSchema, Forbidden, Inline, ObjectSchema,
  OneOfSchema, Reference, Typed, Unspecified, Untyped,
}

/// What an allOf stands for.
pub type Merged {
  Merged(
    metadata: SchemaMetadata,
    /// The object its members other than unions add up to.
    properties: dict.Dict(String, SchemaRef),
    required: List(String),
    additional_properties: AdditionalProperties,
    /// Its oneOf and anyOf members. The JSON object an allOf describes also
    /// has the properties of one of their variants, so the generated record
    /// holds the union in a field of its own, read from and written to the
    /// same JSON object.
    unions: List(Union),
    /// The unions left out because their variants declare no property.
    restrictions: List(String),
    /// The names of all union members, also of those that add no field.
    union_members: List(String),
  )
}

/// A oneOf or anyOf member of an allOf.
pub type Union {
  Union(
    /// The record field that holds it.
    field_name: String,
    /// The component schema.
    name: String,
  )
}

/// State of merging allOf sub-schemas.
type MergedAllOf {
  MergedAllOf(
    properties: dict.Dict(String, SchemaRef),
    required: List(String),
    additional_properties: AdditionalProperties,
    /// The label and the component name of each union, last one first.
    unions: List(#(String, String)),
    restrictions: List(String),
    union_members: List(String),
  )
}

/// Merge allOf sub-schemas: properties, required, and additionalProperties.
/// Primitive and array sub-schemas are included as a synthetic "value"
/// property to preserve their constraints.
///
/// A member that is a `$ref` to another allOf schema is merged member by
/// member, since `allOf` of an `allOf` is the conjunction of all of
/// them. Each `$ref` is merged at most once: a schema whose allOf lists
/// itself (`RecursiveObject: allOf: [$ref: RecursiveObject, ...]`, an
/// oapi-codegen fixture) adds nothing by referencing itself, and
/// treating it as a synthetic field nested the schema in itself without
/// end, so `generate` never finished.
pub fn merge(
  metadata: SchemaMetadata,
  schemas: List(SchemaRef),
  ctx: Context,
) -> Merged {
  let MergedAllOf(
    properties:,
    required:,
    additional_properties:,
    unions:,
    restrictions:,
    union_members:,
  ) =
    merge_members(
      schemas,
      ctx,
      set.new(),
      [],
      MergedAllOf(
        properties: dict.new(),
        required: [],
        additional_properties: Unspecified,
        unions: [],
        restrictions: [],
        union_members: [],
      ),
    )
  let unions = list.reverse(unions)
  // Naming every property runs regular expressions, and only a union needs it.
  let field_names = case unions {
    [] -> []
    [_, ..] -> union_field_names(unions, dict.keys(properties))
  }
  Merged(
    metadata:,
    properties:,
    required:,
    additional_properties:,
    unions: list.map2(field_names, unions, fn(field_name, union) {
      Union(field_name:, name: union.1)
    }),
    restrictions: list.reverse(restrictions),
    union_members:,
  )
}

fn union_field_names(
  unions: List(#(String, String)),
  property_names: List(String),
) -> List(String) {
  // The fields of the properties keep their names, so the unions go last.
  list.map(unions, fn(union) { union.0 })
  |> list.append(property_names, _)
  |> dedup.dedup_property_names
  |> list.drop(list.length(property_names))
  |> list.map(dedup.avoid_module_alias)
}

/// An object schema in the form of a merged allOf.
pub fn from_object(
  metadata: SchemaMetadata,
  properties: dict.Dict(String, SchemaRef),
  required: List(String),
  additional_properties: AdditionalProperties,
) -> Merged {
  Merged(
    metadata:,
    properties:,
    required:,
    additional_properties:,
    unions: [],
    restrictions: [],
    union_members: [],
  )
}

/// The object schema of a merged allOf, without its unions.
pub fn object(merged: Merged) -> SchemaObject {
  let Merged(metadata:, properties:, required:, additional_properties:, ..) =
    merged
  ObjectSchema(
    metadata:,
    properties:,
    required:,
    additional_properties:,
    min_properties: None,
    max_properties: None,
  )
}

fn merge_members(
  schemas: List(SchemaRef),
  ctx: Context,
  visited: Set(String),
  enclosing: List(List(SchemaRef)),
  initial: MergedAllOf,
) -> MergedAllOf {
  let enclosing = [schemas, ..enclosing]
  list.index_fold(schemas, initial, fn(acc, s_ref, idx) {
    case s_ref {
      Reference(ref:, name:) ->
        case set.contains(visited, ref) {
          True -> acc
          False ->
            case context.resolve_schema_ref(s_ref, ctx) {
              Ok(AllOfSchema(schemas: members, ..)) ->
                merge_members(
                  members,
                  ctx,
                  set.insert(visited, ref),
                  enclosing,
                  acc,
                )
              Ok(OneOfSchema(metadata:, schemas:, ..)) ->
                merge_union(
                  acc,
                  metadata,
                  "one_of",
                  name,
                  schemas,
                  enclosing,
                  ctx,
                )
              Ok(AnyOfSchema(metadata:, schemas:, ..)) ->
                merge_union(
                  acc,
                  metadata,
                  "any_of",
                  name,
                  schemas,
                  enclosing,
                  ctx,
                )
              resolved -> merge_one(acc, resolved, idx)
            }
        }
      _ -> merge_one(acc, context.resolve_schema_ref(s_ref, ctx), idx)
    }
  })
}

/// Add a union, labelled with its keyword when it was written inline and
/// with the component's name otherwise. A union whose variants declare no
/// property (`anyOf: [{required: [a]}, {required: [b]}]`) only restricts the
/// other members, so there is nothing to hold in a field.
///
/// A union with the allOf itself as a variant adds nothing either. That is
/// how documents write inheritance: `Pet: {oneOf: [Cat, Dog]}` and
/// `Cat: {allOf: [Pet, {properties: ...}]}`.
fn merge_union(
  acc: MergedAllOf,
  metadata: SchemaMetadata,
  keyword: String,
  name: String,
  variants: List(SchemaRef),
  enclosing: List(List(SchemaRef)),
  ctx: Context,
) -> MergedAllOf {
  let acc = MergedAllOf(..acc, union_members: [name, ..acc.union_members])
  let is_known = list.any(acc.unions, fn(union) { union.1 == name })
  use <- bool.guard(
    is_known || leads_to(variants, enclosing, set.new(), ctx),
    acc,
  )
  use <- bool.guard(
    only_restricts(variants, ctx),
    MergedAllOf(..acc, restrictions: [name, ..acc.restrictions]),
  )
  let label = case metadata.provenance {
    openapi.HoistedAllOfPart(..) -> keyword
    _ -> name
  }
  MergedAllOf(..acc, unions: [#(label, name), ..acc.unions])
}

/// Whether a variant is, or is a union with, an allOf that has one of these
/// member lists. Following each `$ref` once is enough to find it.
fn leads_to(
  variants: List(SchemaRef),
  enclosing: List(List(SchemaRef)),
  visited: Set(String),
  ctx: Context,
) -> Bool {
  use variant <- list.any(variants)
  case variant {
    Reference(ref:, ..) -> {
      use <- bool.guard(set.contains(visited, ref), False)
      let visited = set.insert(visited, ref)
      case context.resolve_schema_ref(variant, ctx) {
        Ok(AllOfSchema(schemas:, ..)) ->
          list.contains(enclosing, schemas)
          || leads_to(schemas, enclosing, visited, ctx)
        Ok(OneOfSchema(schemas:, ..)) | Ok(AnyOfSchema(schemas:, ..)) ->
          leads_to(schemas, enclosing, visited, ctx)
        _ -> False
      }
    }
    Inline(_) -> False
  }
}

/// Whether no variant declares a property.
fn only_restricts(variants: List(SchemaRef), ctx: Context) -> Bool {
  use variant <- list.all(variants)
  case context.resolve_schema_ref(variant, ctx) {
    Ok(ObjectSchema(properties:, additional_properties: Unspecified, ..)) ->
      dict.is_empty(properties)
    _ -> False
  }
}

fn merge_one(
  acc: MergedAllOf,
  resolved: Result(openapi.SchemaObject, e),
  idx: Int,
) -> MergedAllOf {
  case resolved {
    Ok(ObjectSchema(properties:, required:, additional_properties:, ..)) -> {
      let merged_ap = case additional_properties, acc.additional_properties {
        // Strongest declaration wins: Typed > Untyped > Forbidden >
        // Unspecified. Forbidden beats Unspecified because explicit
        // false is a real constraint while absent AP just means "no
        // surface in generated types"; merging the two should keep
        // the constraint.
        Typed(x), _ -> Typed(x)
        _, Typed(x) -> Typed(x)
        Untyped, _ -> Untyped
        _, Untyped -> Untyped
        Forbidden, _ -> Forbidden
        _, Forbidden -> Forbidden
        Unspecified, Unspecified -> Unspecified
      }
      MergedAllOf(
        ..acc,
        properties: dict.merge(acc.properties, properties),
        required: list.append(acc.required, required),
        additional_properties: merged_ap,
      )
    }
    // Primitive and array sub-schemas: add as a synthetic "value" field
    Ok(schema_obj) -> {
      let field_name = case idx {
        0 -> "value"
        n -> "value_" <> int.to_string(n)
      }
      MergedAllOf(
        ..acc,
        properties: dict.insert(acc.properties, field_name, Inline(schema_obj)),
        required: [field_name, ..acc.required],
      )
    }
    _ -> acc
  }
}
