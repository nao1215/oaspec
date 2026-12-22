import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{None, Some}
import oaspec/internal/openapi/schema
import oaspec/openapi.{
  type Callback, type Components, type Header, type MediaType, type OpenApiSpec,
  type Operation, type Parameter, type PathItem, type RefOr, type RequestBody,
  type Response, type SchemaMetadata, type SchemaObject, type SchemaRef,
  AllOfSchema, AnyOfSchema, ArraySchema, BooleanSchema, Callback, Components,
  Forbidden, Header, Inline, IntegerSchema, MediaType, NumberSchema,
  ObjectSchema, OneOfSchema, OpenApiSpec, Operation, Parameter, ParameterContent,
  ParameterSchema, PathItem, Reference, RequestBody, Response, SchemaMetadata,
  StringSchema, Typed,
}

/// Normalize an OpenApiSpec after parsing.
/// Converts OAS 3.1 patterns to 3.0-compatible representations:
/// - raw_type with multiple types becomes oneOf
/// - const_value becomes a single-value enum
pub fn normalize(spec: OpenApiSpec(stage)) -> OpenApiSpec(stage) {
  OpenApiSpec(
    ..spec,
    components: option.map(spec.components, normalize_components),
    paths: schema.map_ref_or_dict(spec.paths, normalize_path_item),
    webhooks: schema.map_ref_or_dict(spec.webhooks, normalize_path_item),
  )
}

fn normalize_components(components: Components(stage)) -> Components(stage) {
  Components(
    ..components,
    schemas: dict.map_values(components.schemas, fn(_name, schema_ref) {
      normalize_schema_ref(schema_ref)
    }),
    parameters: schema.map_ref_or_dict(
      components.parameters,
      normalize_parameter,
    ),
    request_bodies: schema.map_ref_or_dict(
      components.request_bodies,
      normalize_request_body,
    ),
    responses: schema.map_ref_or_dict(components.responses, normalize_response),
    path_items: schema.map_ref_or_dict(
      components.path_items,
      normalize_path_item,
    ),
    headers: normalize_headers(components.headers),
  )
}

fn normalize_path_item(item: PathItem(stage)) -> PathItem(stage) {
  PathItem(
    ..item,
    get: option.map(item.get, normalize_operation),
    post: option.map(item.post, normalize_operation),
    put: option.map(item.put, normalize_operation),
    delete: option.map(item.delete, normalize_operation),
    patch: option.map(item.patch, normalize_operation),
    head: option.map(item.head, normalize_operation),
    options: option.map(item.options, normalize_operation),
    trace: option.map(item.trace, normalize_operation),
    parameters: normalize_parameters(item.parameters),
  )
}

fn normalize_operation(operation: Operation(stage)) -> Operation(stage) {
  Operation(
    ..operation,
    parameters: normalize_parameters(operation.parameters),
    request_body: option.map(operation.request_body, schema.map_ref_or(
      _,
      normalize_request_body,
    )),
    responses: schema.map_ref_or_dict(operation.responses, normalize_response),
    callbacks: schema.map_ref_or_dict(operation.callbacks, normalize_callback),
  )
}

fn normalize_callback(callback: Callback(stage)) -> Callback(stage) {
  Callback(entries: schema.map_ref_or_dict(
    callback.entries,
    normalize_path_item,
  ))
}

fn normalize_parameters(
  parameters: List(RefOr(Parameter(stage))),
) -> List(RefOr(Parameter(stage))) {
  list.map(parameters, schema.map_ref_or(_, normalize_parameter))
}

fn normalize_parameter(parameter: Parameter(stage)) -> Parameter(stage) {
  let payload = case parameter.payload {
    ParameterSchema(schema_ref) ->
      ParameterSchema(normalize_schema_ref(schema_ref))
    ParameterContent(content) -> ParameterContent(normalize_content(content))
  }
  Parameter(..parameter, payload:)
}

fn normalize_request_body(body: RequestBody(stage)) -> RequestBody(stage) {
  RequestBody(..body, content: normalize_content(body.content))
}

fn normalize_response(response: Response(stage)) -> Response(stage) {
  Response(
    ..response,
    content: normalize_content(response.content),
    headers: normalize_headers(response.headers),
  )
}

fn normalize_content(
  content: Dict(String, MediaType),
) -> Dict(String, MediaType) {
  use _name, media_type <- dict.map_values(content)
  MediaType(
    ..media_type,
    schema: option.map(media_type.schema, normalize_schema_ref),
  )
}

fn normalize_headers(headers: Dict(String, Header)) -> Dict(String, Header) {
  use _name, header <- dict.map_values(headers)
  Header(..header, schema: option.map(header.schema, normalize_schema_ref))
}

fn normalize_schema_ref(ref: SchemaRef) -> SchemaRef {
  case ref {
    Inline(s) -> Inline(normalize_schema(s))
    Reference(..) -> ref
  }
}

fn normalize_schema(schema_obj: SchemaObject) -> SchemaObject {
  // 1. const_value -> single-value enum (string const only).
  // Non-string const (bool, int, float, object, array, null) cannot be
  // represented as a Gleam enum, so flag it as unsupported rather than
  // emit a bare `pub type BoolConst = Bool` that loses the restriction.
  let schema_obj = case schema_obj {
    StringSchema(metadata: meta, ..) ->
      case meta.const_value {
        Some(openapi.JsonString(str_val)) ->
          StringSchema(
            ..schema_obj,
            enum_values: [str_val],
            metadata: SchemaMetadata(..meta, const_value: None),
          )
        _ -> schema_obj
      }
    _ ->
      case schema.get_metadata(schema_obj).const_value {
        Some(_) -> mark_unsupported(schema_obj, "const (non-string)")
        None -> schema_obj
      }
  }

  // 2. raw_type with multiple types -> oneOf. If the primary schema
  // carried type-specific constraints (pattern, minLength, minimum,
  // enum, etc.) the `make_typed_schema` rewrite would silently drop
  // them when it builds bare variants, so flag it instead.
  let schema_obj = case schema.get_metadata(schema_obj).raw_type {
    Some([_, _, ..] as types) -> {
      let meta = schema.get_metadata(schema_obj)
      case has_type_specific_constraints(schema_obj) {
        True ->
          mark_unsupported(
            schema_obj,
            "type: [T1, T2] with type-specific constraints",
          )
        False ->
          OneOfSchema(
            metadata: SchemaMetadata(..meta, raw_type: None),
            schemas: list.map(types, fn(type_name) {
              Inline(make_typed_schema(
                type_name,
                SchemaMetadata(
                  ..schema.default_metadata(),
                  nullable: meta.nullable,
                ),
              ))
            }),
            discriminator: None,
          )
      }
    }
    Some([_]) | Some([]) | None -> schema_obj
  }

  // 3. Recurse into sub-schemas
  normalize_schema_children(schema_obj)
}

/// Add `keyword` to the schema's `unsupported_keywords` list so the
/// downstream capability_check rejects the schema with a targeted error
/// instead of silently dropping the constraint.
fn mark_unsupported(schema_obj: SchemaObject, keyword: String) -> SchemaObject {
  let meta = schema.get_metadata(schema_obj)
  let new_meta =
    SchemaMetadata(..meta, unsupported_keywords: [
      keyword,
      ..meta.unsupported_keywords
    ])
  schema.set_metadata(schema_obj, new_meta)
}

/// Does this primitive-typed schema carry any constraint that the
/// multi-type `oneOf` rewrite would drop? Only type-specific constraints
/// count — generic metadata like `nullable` or `description` is already
/// preserved by the rewrite.
fn has_type_specific_constraints(schema_obj: SchemaObject) -> Bool {
  case schema_obj {
    StringSchema(metadata:, ..) ->
      schema_obj != make_typed_schema("string", metadata)
    IntegerSchema(metadata:, ..) ->
      schema_obj != make_typed_schema("integer", metadata)
    NumberSchema(metadata:, ..) ->
      schema_obj != make_typed_schema("number", metadata)
    BooleanSchema(..)
    | ArraySchema(..)
    | ObjectSchema(..)
    | AllOfSchema(..)
    | OneOfSchema(..)
    | AnyOfSchema(..) -> False
  }
}

fn make_typed_schema(
  type_str: String,
  metadata: SchemaMetadata,
) -> SchemaObject {
  case type_str {
    "string" ->
      StringSchema(
        metadata: metadata,
        format: None,
        enum_values: [],
        min_length: None,
        max_length: None,
        pattern: None,
      )
    "integer" ->
      IntegerSchema(
        metadata: metadata,
        format: None,
        minimum: None,
        maximum: None,
        exclusive_minimum: None,
        exclusive_maximum: None,
        multiple_of: None,
      )
    "number" ->
      NumberSchema(
        metadata: metadata,
        format: None,
        minimum: None,
        maximum: None,
        exclusive_minimum: None,
        exclusive_maximum: None,
        multiple_of: None,
      )
    "boolean" -> BooleanSchema(metadata: metadata)
    _ ->
      ObjectSchema(
        metadata: metadata,
        properties: dict.new(),
        required: [],
        additional_properties: Forbidden,
        min_properties: None,
        max_properties: None,
      )
  }
}

fn normalize_schema_children(schema_obj: SchemaObject) -> SchemaObject {
  case schema_obj {
    ObjectSchema(properties:, additional_properties:, ..) ->
      ObjectSchema(
        ..schema_obj,
        properties: dict.map_values(properties, fn(_name, property) {
          normalize_schema_ref(property)
        }),
        additional_properties: case additional_properties {
          Typed(schema_ref) -> Typed(normalize_schema_ref(schema_ref))
          Forbidden | openapi.Untyped | openapi.Unspecified ->
            additional_properties
        },
      )
    ArraySchema(items:, ..) ->
      ArraySchema(..schema_obj, items: normalize_schema_ref(items))
    AllOfSchema(schemas:, ..) ->
      AllOfSchema(
        ..schema_obj,
        schemas: list.map(schemas, normalize_schema_ref),
      )
    OneOfSchema(schemas:, ..) ->
      OneOfSchema(
        ..schema_obj,
        schemas: list.map(schemas, normalize_schema_ref),
      )
    AnyOfSchema(schemas:, ..) ->
      AnyOfSchema(
        ..schema_obj,
        schemas: list.map(schemas, normalize_schema_ref),
      )
    StringSchema(..)
    | IntegerSchema(..)
    | NumberSchema(..)
    | BooleanSchema(..) -> schema_obj
  }
}
