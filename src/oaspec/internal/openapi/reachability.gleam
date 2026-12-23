//// Component schema reachability pruning for the OpenAPI generation
//// pipeline.
////
//// `filter.apply` drops operations the user does not want, but it
//// leaves `spec.components.schemas` untouched on purpose so that
//// component pruning can be a separate, audit-able stage. Without that
//// prune the type / encoder / decoder / guard generators iterate over
//// every component the spec declares — a one-path filter against
//// GitHub's REST OpenAPI still emits megabytes of generated code.
////
//// `prune/1` walks every schema reachable from the surviving
//// operations (and from webhooks, which the include filter never
//// touches) and keeps only those entries in `components.schemas`. It
//// is intended to run after `hoist.hoist` (so synthetic schemas
//// hoisting introduces are considered).
////
//// The walker recurses through every schema reference path the
//// codebase models — `properties`, `items`, `additionalProperties`,
//// `allOf` / `oneOf` / `anyOf` — plus `discriminator.mapping` values,
//// which name component schemas by string and would otherwise be
//// invisible to a structural walk.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import oaspec/internal/openapi/operations
import oaspec/internal/openapi/schema
import oaspec/openapi.{
  type Discriminator, type MediaType, type OpenApiSpec, type Operation,
  type Parameter, type PathItem, type RefOr, type Resolved, type Response,
  type SchemaObject, type SchemaRef, AllOfSchema, AnyOfSchema, ArraySchema,
  BooleanSchema, Components, Forbidden, Inline, IntegerSchema, NumberSchema,
  ObjectSchema, OneOfSchema, OpenApiSpec, ParameterContent, ParameterSchema, Ref,
  Reference, StringSchema, Typed, Unspecified, Untyped, Value,
}

/// Prune unreachable component schemas from a Resolved spec.
///
/// Reachability is computed from operations surviving any earlier
/// `filter.apply` pass plus webhooks (which the include filter never
/// touches). When `spec.components` is `None`, the function is a no-op.
pub fn prune(spec: OpenApiSpec(Resolved)) -> OpenApiSpec(Resolved) {
  case spec.components {
    None -> spec
    Some(components) -> {
      let reached = walk(collect_seed_refs(spec), set.new(), components.schemas)
      let schemas =
        dict.filter(components.schemas, fn(name, _schema) {
          set.contains(reached, name)
        })
      OpenApiSpec(..spec, components: Some(Components(..components, schemas:)))
    }
  }
}

/// Gather every SchemaRef syntactically reachable from operations and
/// webhooks. Order does not matter — `walk/3` deduplicates via the
/// reached set.
fn collect_seed_refs(spec: OpenApiSpec(Resolved)) -> List(SchemaRef) {
  list.append(
    refs_from_values(spec.paths, refs_from_path_item),
    refs_from_values(spec.webhooks, refs_from_path_item),
  )
}

fn refs_from_values(
  entries: Dict(key, RefOr(a)),
  collect: fn(a) -> List(SchemaRef),
) -> List(SchemaRef) {
  list.flat_map(dict.values(entries), refs_from_ref_or(_, collect))
}

fn refs_from_ref_or(
  ref_or: RefOr(a),
  collect: fn(a) -> List(SchemaRef),
) -> List(SchemaRef) {
  case ref_or {
    Value(value) -> collect(value)
    Ref(_) -> []
  }
}

fn refs_from_path_item(item: PathItem(Resolved)) -> List(SchemaRef) {
  let operation_refs =
    operations.path_item_operations(item)
    |> list.flat_map(fn(entry) { refs_from_operation(entry.1) })
  list.append(refs_from_parameters(item.parameters), operation_refs)
}

fn refs_from_operation(operation: Operation(Resolved)) -> List(SchemaRef) {
  let body_refs = case operation.request_body {
    Some(body) ->
      refs_from_ref_or(body, fn(body) { refs_from_content(body.content) })
    None -> []
  }
  list.flatten([
    refs_from_parameters(operation.parameters),
    body_refs,
    refs_from_values(operation.responses, refs_from_response),
    refs_from_values(operation.callbacks, fn(callback) {
      refs_from_values(callback.entries, refs_from_path_item)
    }),
  ])
}

fn refs_from_parameters(
  parameters: List(RefOr(Parameter(Resolved))),
) -> List(SchemaRef) {
  use ref_or <- list.flat_map(parameters)
  use parameter <- refs_from_ref_or(ref_or)
  case parameter.payload {
    ParameterSchema(schema_ref) -> [schema_ref]
    ParameterContent(content) -> refs_from_content(content)
  }
}

fn refs_from_response(response: Response(Resolved)) -> List(SchemaRef) {
  let header_refs =
    dict.values(response.headers)
    |> list.filter_map(fn(header) { option.to_result(header.schema, Nil) })
  list.append(refs_from_content(response.content), header_refs)
}

fn refs_from_content(content: Dict(String, MediaType)) -> List(SchemaRef) {
  dict.values(content)
  |> list.filter_map(fn(media_type) { option.to_result(media_type.schema, Nil) })
}

/// BFS walk: pop refs from the worklist, mark each named component
/// reachable, and follow inline structure into nested refs. Avoids
/// infinite recursion via the `reached` set.
fn walk(
  worklist: List(SchemaRef),
  reached: Set(String),
  schemas: Dict(String, SchemaRef),
) -> Set(String) {
  case worklist {
    [] -> reached
    [Inline(schema_obj), ..rest] ->
      refs_from_schema_object(schema_obj)
      |> list.append(rest)
      |> walk(reached, schemas)
    [Reference(name:, ..), ..rest] -> {
      use <- bool.lazy_guard(set.contains(reached, name), fn() {
        walk(rest, reached, schemas)
      })
      let reached = set.insert(reached, name)
      case dict.get(schemas, name) {
        Ok(target) -> walk([target, ..rest], reached, schemas)
        // The reference names a schema not present in
        // `components.schemas`. resolve.gleam normally fails
        // earlier on dangling refs, but discriminator mappings
        // can also produce names that point at synthetic
        // hoisted entries; keep the worklist moving without
        // surfacing a fake error here.
        Error(Nil) -> walk(rest, reached, schemas)
      }
    }
  }
}

/// Return every SchemaRef that `schema` syntactically references.
/// `discriminator.mapping` values are translated into `Reference`s via
/// `schema.make_reference` so the worklist can follow them.
fn refs_from_schema_object(schema: SchemaObject) -> List(SchemaRef) {
  case schema {
    ObjectSchema(properties:, additional_properties:, ..) -> {
      let properties = dict.values(properties)
      case additional_properties {
        Typed(schema_ref) -> [schema_ref, ..properties]
        Forbidden | Untyped | Unspecified -> properties
      }
    }
    ArraySchema(items:, ..) -> [items]
    AllOfSchema(schemas:, ..) -> schemas
    OneOfSchema(schemas:, discriminator:, ..)
    | AnyOfSchema(schemas:, discriminator:, ..) ->
      list.append(schemas, discriminator_mapping_refs(discriminator))
    StringSchema(..)
    | IntegerSchema(..)
    | NumberSchema(..)
    | BooleanSchema(..) -> []
  }
}

/// Translate a discriminator's mapping (schema name strings) into
/// SchemaRefs so the worklist can follow them. Mapping values are
/// allowed to be either `#/components/schemas/Name` or bare `Name`;
/// `schema.make_reference/1` handles both forms.
fn discriminator_mapping_refs(
  discriminator: Option(Discriminator),
) -> List(SchemaRef) {
  case discriminator {
    Some(d) ->
      dict.values(d.mapping)
      |> list.map(schema.make_reference)
    None -> []
  }
}
