//// oneOf and anyOf members of an allOf.
////
//// `allOf: [Base, {oneOf: [A, B]}]` describes one JSON object with the
//// properties of `Base` and of either `A` or `B`. The generated record of
//// the allOf holds the union in a field of its own; its decoder runs the
//// union's decoder on the same JSON object, and its encoder writes the
//// properties of both into one. This module answers what the encoder and
//// the validator need to know for that: which components are written into
//// another one's object, and with which keys.

import gleam/bool
import gleam/dict
import gleam/list
import gleam/result
import gleam/set.{type Set}
import gleam/string
import oaspec/internal/codegen/allof_merge.{type Merged, type Union, Merged}
import oaspec/internal/codegen/context.{type Context}
import oaspec/internal/openapi/schema
import oaspec/openapi.{
  type SchemaObject, type SchemaRef, AllOfSchema, AnyOfSchema, Forbidden, Inline,
  ObjectSchema, OneOfSchema, Reference, Typed, Unspecified, Untyped,
}

/// The keys a component reads from and writes to a JSON object.
pub type Keys {
  Keys(
    declared: Set(String),
    /// Whether additionalProperties adds keys that are not declared.
    is_open: Bool,
  )
}

/// What is wrong with a union for the object its allOf describes.
pub type Problem {
  /// A variant is not an object, so no value satisfies both.
  NotAnObject(union: String, variant: String)
  /// The variants declare no property, so the union is left out.
  NotChecked(union: String)
  /// The variant allows no undeclared key, and does not declare these
  /// properties of the allOf.
  ClosedVariant(variant: String, properties: List(String))
}

/// The merged form of an inline allOf; Error for any other schema.
pub fn merged(schema_ref: SchemaRef, ctx: Context) -> Result(Merged, Nil) {
  case schema_ref {
    Inline(AllOfSchema(metadata:, schemas:)) ->
      Ok(allof_merge.merge(metadata, schemas, ctx))
    _ -> Error(Nil)
  }
}

/// Whether the schema is an allOf with a oneOf or anyOf member.
pub fn has_union_member(schema_ref: SchemaRef, ctx: Context) -> Bool {
  merged(schema_ref, ctx)
  |> result.map(fn(merged) { merged.union_members != [] })
  |> result.unwrap(False)
}

/// The only union of an allOf that has nothing else in it, such as
/// `allOf: [{$ref: Shape}]` with a description next to it. The value is that
/// of the union, which then need not be an object.
pub fn wrapped(merged: Merged) -> Result(Union, Nil) {
  case merged {
    Merged(properties:, additional_properties: Unspecified, unions: [union], ..) ->
      case dict.is_empty(properties) {
        True -> Ok(union)
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// The components whose properties are written into the object of an allOf.
pub fn written_into_objects(
  schemas: List(#(String, SchemaRef)),
  ctx: Context,
) -> Set(String) {
  use names, entry <- list.fold(schemas, set.new())
  case merged(entry.1, ctx) {
    Ok(merged) ->
      case wrapped(merged) {
        Ok(_) -> names
        Error(Nil) ->
          list.fold(merged.unions, names, fn(names, union) {
            reach(names, union.name, ctx)
          })
      }
    Error(Nil) -> names
  }
}

/// `seen` with the component and every one whose value is read from the same
/// JSON object.
fn reach(seen: Set(String), name: String, ctx: Context) -> Set(String) {
  use <- bool.guard(set.contains(seen, name), seen)
  let next = case component(name, ctx) {
    Ok(OneOfSchema(schemas:, ..)) | Ok(AnyOfSchema(schemas:, ..)) ->
      list.filter_map(schemas, reference_name)
    Ok(AllOfSchema(metadata:, schemas:)) ->
      list.map(allof_merge.merge(metadata, schemas, ctx).unions, fn(union) {
        union.name
      })
    _ -> []
  }
  list.fold(next, set.insert(seen, name), fn(seen, name) {
    reach(seen, name, ctx)
  })
}

fn component(name: String, ctx: Context) -> Result(SchemaObject, Nil) {
  schema.make_reference("#/components/schemas/" <> name)
  |> context.resolve_schema_ref(ctx)
  |> result.replace_error(Nil)
}

/// The keys of a component, with those of its variants and unions.
pub fn keys(name: String, ctx: Context) -> Keys {
  let empty = Keys(declared: set.new(), is_open: False)
  use keys, name <- set.fold(reach(set.new(), name, ctx), empty)
  let own = case component(name, ctx) {
    Ok(AllOfSchema(metadata:, schemas:)) ->
      object_keys(allof_merge.object(allof_merge.merge(metadata, schemas, ctx)))
    Ok(schema_obj) -> object_keys(schema_obj)
    Error(Nil) -> empty
  }
  Keys(
    declared: set.union(keys.declared, own.declared),
    is_open: keys.is_open || own.is_open,
  )
}

/// The keys of an object schema; none for any other.
fn object_keys(schema_obj: SchemaObject) -> Keys {
  case schema_obj {
    ObjectSchema(properties:, additional_properties:, ..) ->
      Keys(
        declared: set.from_list(dict.keys(properties)),
        is_open: case additional_properties {
          Typed(_) | Untyped -> True
          Forbidden | Unspecified -> False
        },
      )
    _ -> Keys(declared: set.new(), is_open: False)
  }
}

/// Whether the object of an allOf can get the same key from two of its parts,
/// for example a discriminator that the base object declares as well.
pub fn parts_repeat(merged: Merged, ctx: Context) -> Bool {
  let own = object_keys(allof_merge.object(merged))
  let unions = list.map(merged.unions, fn(union) { keys(union.name, ctx) })
  may_repeat(unions)
  || list.any(unions, fn(union) {
    !set.is_disjoint(own.declared, union.declared)
    || own.is_open
    && union.is_open
  })
}

/// Whether two variants of an anyOf can write the same key.
pub fn variants_repeat(variants: List(SchemaRef), ctx: Context) -> Bool {
  list.filter_map(variants, reference_name)
  |> list.map(keys(_, ctx))
  |> may_repeat
}

fn reference_name(schema_ref: SchemaRef) -> Result(String, Nil) {
  case schema_ref {
    Reference(name:, ..) -> Ok(name)
    Inline(_) -> Error(Nil)
  }
}

/// The properties of the allOf itself that `union` would write again when it
/// keeps undeclared keys: its additionalProperties hold them too.
pub fn copied_properties(
  merged: Merged,
  union: Union,
  ctx: Context,
) -> List(String) {
  let Keys(declared:, is_open:) = keys(union.name, ctx)
  use <- bool.guard(!is_open, [])
  dict.keys(merged.properties)
  |> list.filter(fn(name) { !set.contains(declared, name) })
  |> list.sort(string.compare)
}

/// Whether two of these components can write the same key. An open one can
/// write any key.
fn may_repeat(parts: List(Keys)) -> Bool {
  use #(left, right) <- list.any(list.combination_pairs(parts))
  left.is_open
  || right.is_open
  || !set.is_disjoint(left.declared, right.declared)
}

/// The problems with the unions of an allOf.
pub fn problems(merged: Merged, ctx: Context) -> List(Problem) {
  let is_wrapper = result.is_ok(wrapped(merged))
  list.flat_map(merged.unions, fn(union) {
    use <- bool.guard(is_wrapper, [])
    set.to_list(reach(set.new(), union.name, ctx))
    |> list.sort(string.compare)
    |> list.filter_map(variant_problem(union, _, merged, ctx))
  })
  |> list.append(list.map(merged.restrictions, NotChecked))
}

fn variant_problem(
  union: Union,
  variant: String,
  merged: Merged,
  ctx: Context,
) -> Result(Problem, Nil) {
  case component(variant, ctx) {
    Ok(ObjectSchema(properties:, additional_properties: Forbidden, ..)) ->
      case dict.keys(dict.drop(merged.properties, dict.keys(properties))) {
        [] -> Error(Nil)
        undeclared ->
          Ok(ClosedVariant(variant, list.sort(undeclared, string.compare)))
      }
    Ok(ObjectSchema(..))
    | Ok(AllOfSchema(..))
    | Ok(OneOfSchema(..))
    | Ok(AnyOfSchema(..)) -> Error(Nil)
    // An unresolved `$ref` has a diagnostic of its own.
    Error(Nil) -> Error(Nil)
    Ok(_) -> Ok(NotAnObject(union.name, variant))
  }
}
