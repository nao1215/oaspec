import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import oaspec/internal/openapi/diagnostic
import oaspec/internal/openapi/resolver
import oaspec/internal/openapi/schema
import oaspec/openapi.{
  type Callback, type Components, type Diagnostic, type OpenApiSpec,
  type Operation, type Parameter, type PathItem, type RefOr, type RequestBody,
  type Resolved, type Response, type Unresolved, Callback, Components,
  NoSourceLoc, Operation, PathItem, Ref, Value,
}

/// Resolve all RefOr aliases in the spec.
/// Call after parse and normalize, before capability_check and codegen.
/// Resolves both component-level aliases and inline $ref within operations.
pub fn resolve(
  spec: OpenApiSpec(Unresolved),
) -> Result(OpenApiSpec(Resolved), List(Diagnostic)) {
  resolve_internal(spec)
  |> result.map(coerce_stage)
  |> result.map_error(fn(diagnostic) { [diagnostic] })
}

/// Relabel the stage phantom type. `stage` has no runtime representation,
/// so this rebuilds the stage-typed records with the same contents.
fn coerce_stage(spec: OpenApiSpec(a)) -> OpenApiSpec(b) {
  openapi.OpenApiSpec(
    ..spec,
    paths: schema.map_ref_or_dict(spec.paths, restage_path_item),
    components: option.map(spec.components, restage_components),
    webhooks: schema.map_ref_or_dict(spec.webhooks, restage_path_item),
  )
}

fn restage_components(components: Components(a)) -> Components(b) {
  Components(
    ..components,
    parameters: schema.map_ref_or_dict(components.parameters, restage_parameter),
    request_bodies: schema.map_ref_or_dict(
      components.request_bodies,
      restage_request_body,
    ),
    responses: schema.map_ref_or_dict(components.responses, restage_response),
    path_items: schema.map_ref_or_dict(components.path_items, restage_path_item),
    callbacks: schema.map_ref_or_dict(components.callbacks, restage_callback),
  )
}

fn restage_path_item(item: PathItem(a)) -> PathItem(b) {
  PathItem(
    ..item,
    get: option.map(item.get, restage_operation),
    post: option.map(item.post, restage_operation),
    put: option.map(item.put, restage_operation),
    delete: option.map(item.delete, restage_operation),
    patch: option.map(item.patch, restage_operation),
    head: option.map(item.head, restage_operation),
    options: option.map(item.options, restage_operation),
    trace: option.map(item.trace, restage_operation),
    parameters: list.map(item.parameters, schema.map_ref_or(
      _,
      restage_parameter,
    )),
  )
}

fn restage_operation(operation: Operation(a)) -> Operation(b) {
  Operation(
    ..operation,
    parameters: list.map(operation.parameters, schema.map_ref_or(
      _,
      restage_parameter,
    )),
    request_body: option.map(operation.request_body, schema.map_ref_or(
      _,
      restage_request_body,
    )),
    responses: schema.map_ref_or_dict(operation.responses, restage_response),
    callbacks: schema.map_ref_or_dict(operation.callbacks, restage_callback),
  )
}

fn restage_callback(callback: Callback(a)) -> Callback(b) {
  Callback(entries: schema.map_ref_or_dict(callback.entries, restage_path_item))
}

fn restage_parameter(param: Parameter(a)) -> Parameter(b) {
  openapi.Parameter(..param, name: param.name)
}

fn restage_request_body(body: RequestBody(a)) -> RequestBody(b) {
  openapi.RequestBody(..body, required: body.required)
}

fn restage_response(response: Response(a)) -> Response(b) {
  openapi.Response(..response, description: response.description)
}

/// Internal resolve that preserves the input stage parameter.
fn resolve_internal(
  spec: OpenApiSpec(stage),
) -> Result(OpenApiSpec(stage), Diagnostic) {
  // Even without components, paths/webhooks may contain inline $ref
  // that must be resolved (or reported as errors).
  let components = option.lazy_unwrap(spec.components, schema.empty_components)
  use parameters <- result.try(resolve_component_dict(
    components.parameters,
    "components.parameters",
  ))
  use request_bodies <- result.try(resolve_component_dict(
    components.request_bodies,
    "components.requestBodies",
  ))
  use responses <- result.try(resolve_component_dict(
    components.responses,
    "components.responses",
  ))
  use security_schemes <- result.try(resolve_component_dict(
    components.security_schemes,
    "components.securitySchemes",
  ))
  use path_items <- result.try(resolve_component_dict(
    components.path_items,
    "components.pathItems",
  ))
  let components =
    Components(
      ..components,
      parameters:,
      request_bodies:,
      responses:,
      security_schemes:,
      path_items:,
    )
  use paths <- result.try(resolve_inline_paths(spec.paths, components))
  use webhooks <- result.map(resolve_inline_paths(spec.webhooks, components))
  openapi.OpenApiSpec(
    ..spec,
    components: option.map(spec.components, fn(_) { components }),
    paths:,
    webhooks:,
  )
}

/// Resolve all aliases in a component dict.
/// After resolution, all entries are Value.
fn resolve_component_dict(
  entries: Dict(String, RefOr(a)),
  context: String,
) -> Result(Dict(String, RefOr(a)), Diagnostic) {
  dict.to_list(entries)
  |> list.try_fold(entries, fn(acc, entry) {
    let #(name, value) = entry
    case value {
      Value(_) -> Ok(acc)
      Ref(ref) -> {
        use resolved <- result.try(resolve_alias(
          entries,
          ref,
          context <> "." <> name,
          set.new(),
        ))
        Ok(dict.insert(acc, name, Value(resolved)))
      }
    }
  })
}

/// Follow a $ref chain to find the concrete value.
fn resolve_alias(
  entries: Dict(String, RefOr(a)),
  ref: String,
  context: String,
  seen: set.Set(String),
) -> Result(a, Diagnostic) {
  use <- bool.guard(
    set.contains(seen, ref),
    Error(diagnostic.resolve_error(
      path: context,
      detail: "Circular component alias detected: " <> ref,
      hint: Some(
        "Check that component $ref chains don't form a cycle. Each $ref must eventually point to a concrete definition.",
      ),
      loc: NoSourceLoc,
    )),
  )
  let new_seen = set.insert(seen, ref)
  let ref_name = resolver.ref_to_name(ref)
  case dict.get(entries, ref_name) {
    Ok(Value(value)) -> Ok(value)
    Ok(Ref(next_ref)) -> resolve_alias(entries, next_ref, context, new_seen)
    Error(_) ->
      Error(diagnostic.resolve_error(
        path: context,
        detail: "Unresolved component alias: "
          <> ref
          <> " — target '"
          <> ref_name
          <> "' not found.",
        hint: Some(
          "Verify the target component exists and the $ref path is spelled correctly.",
        ),
        loc: NoSourceLoc,
      ))
  }
}

/// Validate that a $ref string points to the expected component kind.
/// Returns Ok(name) if valid, Error(diagnostic) if wrong kind or external.
fn validate_ref_kind(
  ref_str: String,
  expected_prefix: String,
  context_path: String,
) -> Result(String, Diagnostic) {
  use <- bool.guard(
    string.starts_with(ref_str, expected_prefix),
    Ok(resolver.ref_to_name(ref_str)),
  )
  Error(diagnostic.resolve_error(
    path: context_path,
    detail: "$ref '"
      <> ref_str
      <> "' points to wrong component kind; expected prefix '"
      <> expected_prefix
      <> "'",
    hint: Some(
      "Use the correct $ref prefix for the component type (e.g., #/components/schemas/ for schemas).",
    ),
    loc: NoSourceLoc,
  ))
}

// ============================================================================
// Inline ref resolution: resolve Ref(...) within paths, operations, etc.
// ============================================================================

/// Resolve inline refs in a paths dict by looking up components.
fn resolve_inline_paths(
  paths: Dict(String, RefOr(PathItem(stage))),
  components: Components(stage),
) -> Result(Dict(String, RefOr(PathItem(stage))), Diagnostic) {
  use path, ref_or <- try_map_values(paths)
  resolve_ref_or_path_item(ref_or, path, components)
}

/// Resolve a path item, first looking it up in components.pathItems when it
/// is a $ref.
fn resolve_ref_or_path_item(
  ref_or: RefOr(PathItem(stage)),
  path: String,
  components: Components(stage),
) -> Result(RefOr(PathItem(stage)), Diagnostic) {
  use path_item <- result.try(case ref_or {
    Value(path_item) -> Ok(path_item)
    Ref(ref) -> {
      use name <- result.try(validate_ref_kind(
        ref,
        "#/components/pathItems/",
        "paths." <> path,
      ))
      case dict.get(components.path_items, name) {
        Ok(Value(path_item)) -> Ok(path_item)
        Ok(Ref(_)) | Error(Nil) ->
          Error(diagnostic.resolve_error(
            path: "paths." <> path,
            detail: "Unresolved $ref: "
              <> ref
              <> " — target not found in components",
            hint: Some(
              "Verify the referenced component exists and the $ref path is spelled correctly.",
            ),
            loc: NoSourceLoc,
          ))
      }
    }
  })
  resolve_inline_path_item(path_item, path, components)
  |> result.map(Value)
}

/// Resolve inline refs within a path item.
fn resolve_inline_path_item(
  path_item: PathItem(stage),
  path: String,
  components: Components(stage),
) -> Result(PathItem(stage), Diagnostic) {
  let resolve_method = try_map_option(_, resolve_inline_operation(
    _,
    path,
    components,
  ))
  use get <- result.try(resolve_method(path_item.get))
  use post <- result.try(resolve_method(path_item.post))
  use put <- result.try(resolve_method(path_item.put))
  use delete <- result.try(resolve_method(path_item.delete))
  use patch <- result.try(resolve_method(path_item.patch))
  use head <- result.try(resolve_method(path_item.head))
  use options <- result.try(resolve_method(path_item.options))
  use trace <- result.try(resolve_method(path_item.trace))
  use parameters <- result.map(resolve_parameters(
    path_item.parameters,
    path,
    components,
  ))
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
    parameters:,
  )
}

/// Resolve inline refs within an operation.
fn resolve_inline_operation(
  operation: Operation(stage),
  path: String,
  components: Components(stage),
) -> Result(Operation(stage), Diagnostic) {
  use parameters <- result.try(resolve_parameters(
    operation.parameters,
    path,
    components,
  ))
  use request_body <- result.try(
    try_map_option(operation.request_body, resolve_component_ref(
      _,
      path,
      components.request_bodies,
      "requestBodies",
      "request body",
    )),
  )
  use responses <- result.try(
    try_map_values(operation.responses, fn(_code, ref_or) {
      resolve_component_ref(
        ref_or,
        path,
        components.responses,
        "responses",
        "response",
      )
    }),
  )
  use callbacks <- result.map(
    try_map_values(operation.callbacks, fn(_name, ref_or) {
      resolve_callback_ref(ref_or, path, components)
    }),
  )
  Operation(..operation, parameters:, request_body:, responses:, callbacks:)
}

fn resolve_parameters(
  parameters: List(RefOr(Parameter(stage))),
  path: String,
  components: Components(stage),
) -> Result(List(RefOr(Parameter(stage))), Diagnostic) {
  list.try_map(parameters, resolve_component_ref(
    _,
    path,
    components.parameters,
    "parameters",
    "parameter",
  ))
}

/// Resolve a `RefOr(Callback)`: top-level `$ref` entries are walked
/// through `components.callbacks` — aliases (`Foo -> Ref(Bar)`) are
/// allowed up to a small bound, but the chain must eventually land on
/// a concrete `Value(Callback)`. Cycles, dangling targets, and
/// non-callback refs become a single `invalid_value` diagnostic.
fn resolve_callback_ref(
  ref_or: RefOr(Callback(stage)),
  path: String,
  components: Components(stage),
) -> Result(RefOr(Callback(stage)), Diagnostic) {
  case ref_or {
    Ref(ref) ->
      follow_callback_ref_chain(ref, path, components, [])
      |> result.replace(ref_or)
    Value(callback) -> {
      use entries <- result.map(
        try_map_values(callback.entries, fn(_url, ref_or) {
          resolve_ref_or_path_item(ref_or, path, components)
        }),
      )
      Value(Callback(entries:))
    }
  }
}

/// Walk a callback `$ref` chain until it lands on `Value(Callback)`,
/// refusing cycles and nonsensical targets. `seen` is the list of ref
/// strings we have already visited on this chain.
fn follow_callback_ref_chain(
  ref_str: String,
  path: String,
  components: Components(stage),
  seen: List(String),
) -> Result(Nil, Diagnostic) {
  use <- bool.guard(
    list.contains(seen, ref_str),
    Error(diagnostic.invalid_value(
      path: "paths." <> path <> ".callbacks",
      detail: "Callback $ref chain is cyclic; visited: "
        <> string.join(list.reverse([ref_str, ..seen]), " -> ")
        <> ".",
      loc: openapi.NoSourceLoc,
    )),
  )
  use ref_name <- result.try(validate_ref_kind(
    ref_str,
    "#/components/callbacks/",
    "paths." <> path,
  ))
  case dict.get(components.callbacks, ref_name) {
    Ok(Value(_)) -> Ok(Nil)
    Ok(Ref(next_ref)) ->
      follow_callback_ref_chain(next_ref, path, components, [ref_str, ..seen])
    Error(_) ->
      Error(diagnostic.invalid_value(
        path: "paths." <> path <> ".callbacks",
        detail: "Callback $ref '"
          <> ref_str
          <> "' does not resolve to an entry in components.callbacks.",
        loc: openapi.NoSourceLoc,
      ))
  }
}

/// Replace a `$ref` with the entry of `components.<section>` it names.
fn resolve_component_ref(
  ref_or: RefOr(a),
  path: String,
  entries: Dict(String, RefOr(a)),
  section: String,
  kind: String,
) -> Result(RefOr(a), Diagnostic) {
  case ref_or {
    Value(_) -> Ok(ref_or)
    Ref(ref) -> {
      use name <- result.try(validate_ref_kind(
        ref,
        "#/components/" <> section <> "/",
        "paths." <> path,
      ))
      case dict.get(entries, name) {
        Ok(Value(_) as value) -> Ok(value)
        Ok(Ref(_)) | Error(Nil) ->
          Error(diagnostic.resolve_error(
            path: "paths." <> path,
            detail: "Unresolved $ref: "
              <> ref
              <> " — target not found in components."
              <> section,
            hint: Some(
              "Verify the "
              <> kind
              <> " exists in components."
              <> section
              <> ".",
            ),
            loc: NoSourceLoc,
          ))
      }
    }
  }
}

/// Map over an Option value with a fallible function.
fn try_map_option(
  optional: Option(a),
  transform: fn(a) -> Result(b, error),
) -> Result(Option(b), error) {
  case optional {
    Some(value) -> result.map(transform(value), Some)
    None -> Ok(None)
  }
}

/// Map over dict values with a fallible function, stopping at the first
/// error.
fn try_map_values(
  entries: Dict(key, a),
  transform: fn(key, a) -> Result(b, error),
) -> Result(Dict(key, b), error) {
  dict.to_list(entries)
  |> list.try_fold(dict.new(), fn(mapped, entry) {
    let #(key, value) = entry
    use new_value <- result.map(transform(key, value))
    dict.insert(mapped, key, new_value)
  })
}
