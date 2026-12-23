import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import oaspec/internal/openapi/schema
import oaspec/internal/openapi/spec
import oaspec/internal/util/http
import oaspec/internal/util/naming
import oaspec/openapi.{
  type OpenApiSpec, type OriginKind, type PathItem, type RefOr,
  type SchemaObject, type SchemaRef, AllOfSchema, AnyOfSchema, ArraySchema,
  BooleanSchema, Components, HoistedAdditionalProperties, HoistedAllOfPart,
  HoistedAnyOfVariant, HoistedArrayItem, HoistedOneOfVariant, HoistedParameter,
  HoistedProperty, HoistedRequestBody, HoistedResponse, Inline, IntegerSchema,
  NumberSchema, ObjectSchema, OneOfSchema, OpenApiSpec, PathItem, Ref, Reference,
  StringSchema, Typed, Value,
}

/// Accumulated state during the hoisting traversal.
type HoistState {
  HoistState(
    /// New schemas to add to components.schemas
    new_schemas: Dict(String, SchemaRef),
    /// Set of all existing schema names (original + new) for raw collision checks
    existing_names: Dict(String, Nil),
    /// Set of all generated type names after case normalization
    existing_type_names: Dict(String, Nil),
  )
}

/// Hoist inline complex schemas into components.schemas, replacing them with $ref.
/// This is a pre-processing pass that runs after parsing and before validation.
/// The function is idempotent: running it twice produces the same result.
pub fn hoist(spec: OpenApiSpec(stage)) -> OpenApiSpec(stage) {
  let existing_schemas = case spec.components {
    Some(components) -> components.schemas
    None -> dict.new()
  }
  let existing_names =
    dict.keys(existing_schemas)
    |> list.map(fn(k) { #(k, Nil) })
    |> dict.from_list()
  let existing_type_names =
    dict.keys(existing_schemas)
    |> list.map(fn(k) { #(naming.schema_to_type_name(k), Nil) })
    |> dict.from_list()

  let state =
    HoistState(
      new_schemas: dict.new(),
      existing_names: existing_names,
      existing_type_names: existing_type_names,
    )

  // 1. Hoist within existing component schemas (nested inline objects)
  let #(hoisted_component_schemas, state) =
    hoist_component_schemas(existing_schemas, state)

  // 2. Hoist within all paths/operations
  let #(hoisted_paths, state) = hoist_paths(spec.paths, state)

  // 3. Merge all new schemas into components
  let final_schemas = dict.merge(hoisted_component_schemas, state.new_schemas)
  let components = case spec.components {
    Some(c) -> Some(Components(..c, schemas: final_schemas))
    None ->
      case dict.is_empty(state.new_schemas) {
        True -> None
        False ->
          Some(Components(..schema.empty_components(), schemas: final_schemas))
      }
  }

  OpenApiSpec(..spec, paths: hoisted_paths, components: components)
}

/// Determine if a SchemaObject is complex and should be hoisted.
fn needs_hoisting(schema_obj: SchemaObject) -> Bool {
  case schema_obj {
    ObjectSchema(..) -> True
    AllOfSchema(..) -> True
    OneOfSchema(..) -> True
    AnyOfSchema(..) -> True
    ArraySchema(items: Inline(inner), ..) -> needs_hoisting(inner)
    _ -> False
  }
}

/// Generate a unique schema name, handling collisions by appending 2, 3, etc.
fn make_unique_name(
  base_name: String,
  state: HoistState,
) -> #(String, HoistState) {
  case claim_name(base_name, state) {
    Ok(state) -> #(base_name, state)
    Error(Nil) -> find_unique_name(base_name, 2, state)
  }
}

/// Try incrementing suffixes until a unique name is found.
fn find_unique_name(
  base_name: String,
  suffix: Int,
  state: HoistState,
) -> #(String, HoistState) {
  let candidate = base_name <> int.to_string(suffix)
  case claim_name(candidate, state) {
    Ok(state) -> #(candidate, state)
    Error(Nil) -> find_unique_name(base_name, suffix + 1, state)
  }
}

/// Reserve a schema name, unless it or its generated type name is taken.
fn claim_name(name: String, state: HoistState) -> Result(HoistState, Nil) {
  let type_name = naming.schema_to_type_name(name)
  let taken =
    dict.has_key(state.existing_names, name)
    || dict.has_key(state.existing_type_names, type_name)
  case taken {
    True -> Error(Nil)
    False ->
      Ok(
        HoistState(
          ..state,
          existing_names: dict.insert(state.existing_names, name, Nil),
          existing_type_names: dict.insert(
            state.existing_type_names,
            type_name,
            Nil,
          ),
        ),
      )
  }
}

/// Hoist a single SchemaRef if it is inline and complex.
/// Returns the (possibly replaced) SchemaRef and updated state.
/// The `origin` argument records where the hoisted schema came from so
/// downstream tooling can distinguish synthetic schemas from user-authored
/// components.
fn hoist_schema_ref(
  schema_ref: SchemaRef,
  name_prefix: String,
  name_suffix: String,
  origin: OriginKind,
  state: HoistState,
) -> #(SchemaRef, HoistState) {
  case schema_ref {
    Reference(..) -> #(schema_ref, state)
    Inline(schema_obj) ->
      case needs_hoisting(schema_obj) {
        False -> #(schema_ref, state)
        True ->
          hoist_schema_ref_always(
            schema_ref,
            name_prefix,
            name_suffix,
            origin,
            state,
          )
      }
  }
}

/// Hoist a single SchemaRef unconditionally if it is inline.
/// Used for oneOf/anyOf variants where codegen requires all variants to be $ref.
fn hoist_schema_ref_always(
  schema_ref: SchemaRef,
  name_prefix: String,
  name_suffix: String,
  origin: OriginKind,
  state: HoistState,
) -> #(SchemaRef, HoistState) {
  case schema_ref {
    Reference(..) -> #(schema_ref, state)
    Inline(schema_obj) -> {
      let base_name =
        naming.to_pascal_case(name_prefix) <> naming.to_pascal_case(name_suffix)
      // Nested schemas go first (depth-first), so they claim their names
      // before the schema that contains them.
      let #(hoisted_obj, state) =
        hoist_within_schema(schema_obj, base_name, state)
      let #(unique_name, state) = make_unique_name(base_name, state)
      #(
        schema.make_reference("#/components/schemas/" <> unique_name),
        put_new_schema(
          state,
          unique_name,
          schema.set_provenance(hoisted_obj, origin),
        ),
      )
    }
  }
}

fn put_new_schema(
  state: HoistState,
  name: String,
  schema_obj: SchemaObject,
) -> HoistState {
  HoistState(
    ..state,
    new_schemas: dict.insert(state.new_schemas, name, Inline(schema_obj)),
  )
}

/// Recursively hoist within a SchemaObject's children.
fn hoist_within_schema(
  schema_obj: SchemaObject,
  name_prefix: String,
  state: HoistState,
) -> #(SchemaObject, HoistState) {
  case schema_obj {
    ObjectSchema(properties:, additional_properties:, ..) as obj -> {
      // Hoist each property
      let #(new_props, state) =
        map_fold_values(properties, state, fn(name, property, state) {
          let origin = HoistedProperty(parent: name_prefix, property: name)
          hoist_schema_ref(property, name_prefix, name, origin, state)
        })

      // Hoist additional_properties if present
      let #(new_ap, state) = case additional_properties {
        Typed(ap_ref) -> {
          let #(hoisted, state) =
            hoist_schema_ref(
              ap_ref,
              name_prefix,
              "Value",
              HoistedAdditionalProperties(parent: name_prefix),
              state,
            )
          #(Typed(hoisted), state)
        }
        other -> #(other, state)
      }

      let result =
        ObjectSchema(
          ..obj,
          properties: new_props,
          additional_properties: new_ap,
        )
      #(result, state)
    }

    ArraySchema(items:, ..) as arr -> {
      let #(hoisted_items, state) =
        hoist_schema_ref(
          items,
          name_prefix,
          "Item",
          HoistedArrayItem(parent: name_prefix),
          state,
        )
      #(ArraySchema(..arr, items: hoisted_items), state)
    }

    OneOfSchema(schemas:, ..) as one_of -> {
      let #(schemas, state) =
        hoist_variants(schemas, name_prefix, HoistedOneOfVariant, state)
      #(OneOfSchema(..one_of, schemas:), state)
    }

    AnyOfSchema(schemas:, ..) as any_of -> {
      let #(schemas, state) =
        hoist_variants(schemas, name_prefix, HoistedAnyOfVariant, state)
      #(AnyOfSchema(..any_of, schemas:), state)
    }

    AllOfSchema(schemas:, ..) as all_of -> {
      let #(schemas, state) = {
        use part, index, state <- index_map_fold(schemas, state)
        let #(hoisted, state) =
          hoist_schema_ref(
            part,
            name_prefix,
            "Part" <> int.to_string(index),
            HoistedAllOfPart(parent: name_prefix, index:),
            state,
          )
        #(hoisted, mark_internal(hoisted, state))
      }
      #(AllOfSchema(..all_of, schemas:), state)
    }

    StringSchema(..)
    | IntegerSchema(..)
    | NumberSchema(..)
    | BooleanSchema(..) -> #(schema_obj, state)
  }
}

fn hoist_variants(
  variants: List(SchemaRef),
  name_prefix: String,
  to_origin: fn(String, Int) -> OriginKind,
  state: HoistState,
) -> #(List(SchemaRef), HoistState) {
  use variant, index, state <- index_map_fold(variants, state)
  hoist_schema_ref_always(
    variant,
    name_prefix,
    "Variant" <> int.to_string(index),
    to_origin(name_prefix, index),
    state,
  )
}

/// Mark a hoisted allOf part as internal so it does not appear in the
/// public generated API (types, decoders, encoders): its properties are
/// merged into the allOf. A union is not merged, the generated record has a
/// field of its type, so it stays public.
fn mark_internal(schema_ref: SchemaRef, state: HoistState) -> HoistState {
  case schema_ref {
    Reference(name:, ..) ->
      case dict.get(state.new_schemas, name) {
        Ok(Inline(OneOfSchema(..))) | Ok(Inline(AnyOfSchema(..))) -> state
        Ok(Inline(schema_obj)) ->
          put_new_schema(state, name, schema.set_internal(schema_obj))
        Ok(Reference(..)) | Error(Nil) -> state
      }
    Inline(_) -> state
  }
}

fn index_map_fold(
  items: List(a),
  state: HoistState,
  transform: fn(a, Int, HoistState) -> #(b, HoistState),
) -> #(List(b), HoistState) {
  let #(transformed, state) =
    list.index_fold(items, #([], state), fn(acc, item, index) {
      let #(transformed, state) = acc
      let #(item, state) = transform(item, index, state)
      #([item, ..transformed], state)
    })
  #(list.reverse(transformed), state)
}

fn map_fold_values(
  entries: Dict(key, a),
  state: HoistState,
  transform: fn(key, a, HoistState) -> #(a, HoistState),
) -> #(Dict(key, a), HoistState) {
  dict.to_list(entries)
  |> list.fold(#(entries, state), fn(acc, entry) {
    let #(transformed, state) = acc
    let #(key, value) = entry
    let #(value, state) = transform(key, value, state)
    #(dict.insert(transformed, key, value), state)
  })
}

/// Hoist schemas within component schemas.
fn hoist_component_schemas(
  schemas: Dict(String, SchemaRef),
  state: HoistState,
) -> #(Dict(String, SchemaRef), HoistState) {
  use name, schema_ref, state <- map_fold_values(schemas, state)
  case schema_ref {
    Inline(schema_obj) -> {
      let #(hoisted, state) = hoist_within_schema(schema_obj, name, state)
      #(Inline(hoisted), state)
    }
    Reference(..) -> #(schema_ref, state)
  }
}

/// Walk all paths and operations, hoisting inline schemas.
fn hoist_paths(
  paths: Dict(String, RefOr(PathItem(stage))),
  state: HoistState,
) -> #(Dict(String, RefOr(PathItem(stage))), HoistState) {
  use path, ref_or_path_item, state <- map_fold_values(paths, state)
  case ref_or_path_item {
    Ref(_) -> #(ref_or_path_item, state)
    Value(path_item) -> {
      let #(hoisted, state) = hoist_path_item(path_item, path, state)
      #(Value(hoisted), state)
    }
  }
}

/// Hoist schemas within a single PathItem.
fn hoist_path_item(
  path_item: PathItem(stage),
  path: String,
  state: HoistState,
) -> #(PathItem(stage), HoistState) {
  let #(get, state) = hoist_maybe_operation(path_item.get, "get", path, state)
  let #(post, state) =
    hoist_maybe_operation(path_item.post, "post", path, state)
  let #(put, state) = hoist_maybe_operation(path_item.put, "put", path, state)
  let #(delete, state) =
    hoist_maybe_operation(path_item.delete, "delete", path, state)
  let #(patch, state) =
    hoist_maybe_operation(path_item.patch, "patch", path, state)
  let #(head, state) =
    hoist_maybe_operation(path_item.head, "head", path, state)
  let #(options, state) =
    hoist_maybe_operation(path_item.options, "options", path, state)
  let #(trace, state) =
    hoist_maybe_operation(path_item.trace, "trace", path, state)

  let result =
    PathItem(
      ..path_item,
      get:,
      post:,
      put:,
      delete:,
      patch:,
      head:,
      options:,
      trace:,
    )
  #(result, state)
}

/// Hoist schemas in an optional operation.
fn hoist_maybe_operation(
  maybe_op: Option(openapi.Operation(stage)),
  method: String,
  path: String,
  state: HoistState,
) -> #(Option(openapi.Operation(stage)), HoistState) {
  case maybe_op {
    None -> #(None, state)
    Some(operation) -> {
      let op_id = spec.operation_id(operation, method, path)
      let #(hoisted_op, state) = hoist_operation(operation, op_id, state)
      #(Some(hoisted_op), state)
    }
  }
}

/// Hoist schemas within a single Operation.
fn hoist_operation(
  operation: openapi.Operation(stage),
  op_id: String,
  state: HoistState,
) -> #(openapi.Operation(stage), HoistState) {
  // Hoist parameter schemas (complex object/array params)
  let #(parameters, state) =
    hoist_parameters(operation.parameters, op_id, state)

  // Hoist request body schemas
  let #(request_body, state) = case operation.request_body {
    None -> #(None, state)
    Some(Ref(r)) -> #(Some(Ref(r)), state)
    Some(Value(rb)) -> {
      let #(hoisted_rb, state) = hoist_request_body(rb, op_id, state)
      #(Some(Value(hoisted_rb)), state)
    }
  }

  // Hoist response schemas
  let #(responses, state) = hoist_responses(operation.responses, op_id, state)

  let result =
    openapi.Operation(..operation, parameters:, request_body:, responses:)
  #(result, state)
}

/// Hoist complex schemas within operation parameters.
fn hoist_parameters(
  params: List(RefOr(openapi.Parameter(stage))),
  op_id: String,
  state: HoistState,
) -> #(List(RefOr(openapi.Parameter(stage))), HoistState) {
  use ref_or_parameter, _index, state <- index_map_fold(params, state)
  case ref_or_parameter {
    Value(
      openapi.Parameter(payload: openapi.ParameterSchema(schema_ref), ..) as parameter,
    ) -> {
      let #(hoisted, state) =
        hoist_schema_ref(
          schema_ref,
          op_id,
          "Param" <> naming.to_pascal_case(parameter.name),
          HoistedParameter(operation_id: op_id, name: parameter.name),
          state,
        )
      #(
        Value(
          openapi.Parameter(
            ..parameter,
            payload: openapi.ParameterSchema(hoisted),
          ),
        ),
        state,
      )
    }
    Value(openapi.Parameter(payload: openapi.ParameterContent(_), ..))
    | Ref(_) -> #(ref_or_parameter, state)
  }
}

/// Hoist schemas within a RequestBody.
fn hoist_request_body(
  rb: openapi.RequestBody(stage),
  op_id: String,
  state: HoistState,
) -> #(openapi.RequestBody(stage), HoistState) {
  let #(content, state) =
    hoist_content(
      rb.content,
      op_id,
      "Request",
      HoistedRequestBody(operation_id: op_id),
      state,
    )
  #(openapi.RequestBody(..rb, content:), state)
}

/// Hoist schemas within response definitions.
fn hoist_responses(
  responses: Dict(openapi.HttpStatusCode, RefOr(openapi.Response(stage))),
  op_id: String,
  state: HoistState,
) -> #(Dict(openapi.HttpStatusCode, RefOr(openapi.Response(stage))), HoistState) {
  use status_code, ref_or_response, state <- map_fold_values(responses, state)
  case ref_or_response {
    Ref(_) -> #(ref_or_response, state)
    Value(response) -> {
      let status = http.status_code_suffix(status_code)
      let #(content, state) =
        hoist_content(
          response.content,
          op_id,
          "Response" <> status,
          HoistedResponse(operation_id: op_id, status:),
          state,
        )
      #(Value(openapi.Response(..response, content:)), state)
    }
  }
}

fn hoist_content(
  content: Dict(String, openapi.MediaType),
  op_id: String,
  name_suffix: String,
  origin: OriginKind,
  state: HoistState,
) -> #(Dict(String, openapi.MediaType), HoistState) {
  use _name, media_type, state <- map_fold_values(content, state)
  case media_type.schema {
    Some(schema_ref) -> {
      let #(hoisted, state) =
        hoist_schema_ref(schema_ref, op_id, name_suffix, origin, state)
      #(openapi.MediaType(..media_type, schema: Some(hoisted)), state)
    }
    None -> #(media_type, state)
  }
}
