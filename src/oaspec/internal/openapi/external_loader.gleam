//// Support for external `$ref` values that point at component definitions
//// in a sibling YAML/JSON file — `./other.yaml#/components/schemas/Foo`
//// style. Walks `components.schemas`, pulls referenced schemas from the
//// target file into the main spec, and rewrites the refs to local form.
////
//// Supported shapes:
////   - top-level component schema entries (`components.schemas.Foo: $ref: ...`)
////   - ObjectSchema property values (`properties.field: $ref: ...`)
////   - ArraySchema item values (`items: $ref: ...`)
////   - ObjectSchema additionalProperties values (`additionalProperties: $ref: ...`)
////   - composition branches (`oneOf`, `anyOf`, `allOf` variant refs)
////   - `components.parameters.*.schema: $ref: ...` (parameter schema only)
////   - `components.parameters.*.content.*.schema: $ref: ...`
////   - `components.request_bodies.*.content.*.schema: $ref: ...`
////   - `components.responses.*.content.*.schema: $ref: ...`
////   - operation-level `parameters[*].schema` / `parameters[*].content.*.schema`
////     on both `paths.<path>.parameters` and `paths.<path>.<method>.parameters`
////   - operation-level `requestBody.content.*.schema`
////   - operation-level `responses.<code>.content.*.schema`
////   - `components.headers.*.schema` and every `Response.headers.*.schema`
////     (both under `components.responses` and operation-level responses)
////   - refs inside `components.path_items.*` (reusable PathItem
////     definitions, walked via the same `rewrite_path_item` helper
////     used at the top level)
////   - refs inside `operation.callbacks.*.entries.*` PathItems (recursive)
////   - whole-object external refs for `components.parameters`,
////     `components.requestBodies`, `components.responses`, and
////     `components.pathItems` (e.g., `$ref: './other.yaml#/components/parameters/Foo'`)
////   - one level of alias chaining inside the same external file
////     (`LegacyX: $ref: "#/components/schemas/X"` in the external file).
////     Cross-file chains collapse naturally because parse_file runs
////     the resolver on every loaded file before handing it back, so a
////     target that is itself an external ref is already inline by the
////     time we look it up.
////
//// Out of scope:
////   - alias chains longer than one hop inside the same file
////   - HTTP/HTTPS URLs
////
//// Cyclic external refs (e.g., `A.yaml` → `B.yaml` → `A.yaml`) used
//// to loop forever, but are now detected: `parser.parse_file`
//// threads a visited-file stack through every recursive load and
//// emits a dedicated `invalid_value` diagnostic that shows the cycle
//// path instead of recursing indefinitely.
////
//// Name collisions — when an external ref would overwrite an existing local
//// schema, or when two external refs pull in the same fragment name from
//// different files — are surfaced as `Diagnostic` errors rather than
//// silently dropping one side.

import filepath
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import oaspec/internal/openapi/external_loader_planner as planner
import oaspec/openapi.{
  type Components, type Diagnostic, type OpenApiSpec, type SchemaRef,
  type Unresolved, Components, Inline, OpenApiSpec, Reference,
}

/// What every step of the walk needs: where relative refs start, how to
/// load a file, and the schema names an import must not overwrite.
type Loader {
  Loader(
    base_dir: String,
    parse_file: fn(String) -> Result(OpenApiSpec(Unresolved), Diagnostic),
    original_local_names: List(String),
  )
}

/// Schemas imported so far, by fragment name, with the file each one came
/// from. Threaded through every step so that collisions between any two
/// refs in the document are caught.
type Imports =
  Dict(String, #(String, SchemaRef))

/// Rewrites the external schema refs inside one value and records the
/// schemas they point at.
type Rewriter(value) =
  fn(Loader, value, Imports) -> Result(#(value, Imports), Diagnostic)

/// Load every `components.schemas` entry whose value is an external
/// filesystem ref, merge the referenced schema into the main spec, and
/// rewrite the entry to a local ref. `base_dir` is the directory of the
/// file this spec was loaded from (used to resolve relative paths).
///
/// If `base_dir` is None (spec loaded from string), external refs are
/// treated as unresolvable and passed through unchanged — downstream
/// validation still rejects them.
pub fn resolve_external_component_refs(
  spec: OpenApiSpec(Unresolved),
  base_dir: Option(String),
  parse_file: fn(String) -> Result(OpenApiSpec(Unresolved), Diagnostic),
) -> Result(OpenApiSpec(Unresolved), Diagnostic) {
  case spec.components, base_dir {
    Some(components), Some(base_dir) -> {
      let original_local_names =
        planner.local_schema_names(dict.to_list(components.schemas))
      let loader = Loader(base_dir:, parse_file:, original_local_names:)
      use #(schemas, top_imported) <- result.try(import_schema_entries(
        loader,
        components.schemas,
      ))
      use components <- result.try(load_whole_object_refs(loader, components))
      // Seed the tracker with every top-level import so a nested ref that
      // re-imports the same fragment from a different file is caught as a
      // cross-file collision.
      let imports =
        dict.map_values(top_imported, fn(_fragment_name, source_path) {
          #(source_path, already_merged())
        })
      use #(schemas, imports) <- result.try(rewrite_dict(
        loader,
        schemas,
        imports,
        rewrite_component_schema,
      ))
      use #(parameters, imports) <- result.try(rewrite_ref_or_dict(
        loader,
        components.parameters,
        imports,
        rewrite_parameter,
      ))
      use #(request_bodies, imports) <- result.try(rewrite_ref_or_dict(
        loader,
        components.request_bodies,
        imports,
        rewrite_request_body,
      ))
      use #(responses, imports) <- result.try(rewrite_ref_or_dict(
        loader,
        components.responses,
        imports,
        rewrite_response,
      ))
      use #(headers, imports) <- result.try(rewrite_dict(
        loader,
        components.headers,
        imports,
        rewrite_header,
      ))
      use #(path_items, imports) <- result.try(rewrite_ref_or_dict(
        loader,
        components.path_items,
        imports,
        rewrite_path_item,
      ))
      use #(paths, imports) <- result.try(rewrite_ref_or_dict(
        loader,
        spec.paths,
        imports,
        rewrite_path_item,
      ))
      let components =
        Components(
          ..components,
          schemas: merge_imports(schemas, imports),
          parameters:,
          request_bodies:,
          responses:,
          headers:,
          path_items:,
        )
      Ok(OpenApiSpec(..spec, paths:, components: Some(components)))
    }
    _, _ -> Ok(spec)
  }
}

/// Import every `components.schemas` entry that is itself an external ref.
/// The entry becomes a local ref and the target is added under its fragment
/// name, so a local lookup succeeds. Also returns the source file of each
/// imported fragment.
fn import_schema_entries(
  loader: Loader,
  schemas: Dict(String, SchemaRef),
) -> Result(#(Dict(String, SchemaRef), Dict(String, String)), Diagnostic) {
  use #(entries, imported) <- result.map(
    list.try_fold(dict.to_list(schemas), #([], dict.new()), fn(acc, entry) {
      let #(pending, imported) = acc
      let #(name, schema_ref) = entry
      case planner.extract_external_ref(schema_ref) {
        Some(#(relative_path, fragment_name)) -> {
          let resolved_path = filepath.join(loader.base_dir, relative_path)
          use _ <- result.try(planner.check_local_collision(
            name,
            fragment_name,
            resolved_path,
            loader.original_local_names,
          ))
          use _ <- result.try(planner.check_cross_file_collision(
            fragment_name,
            resolved_path,
            imported,
          ))
          use target <- result.map(load_schema(
            loader,
            resolved_path,
            fragment_name,
          ))
          #(
            [
              #(name, local_reference(fragment_name)),
              #(fragment_name, target),
              ..pending
            ],
            dict.insert(imported, fragment_name, resolved_path),
          )
        }
        None -> Ok(#([entry, ..pending], imported))
      }
    }),
  )
  // Later pairs win, so an entry named like its own fragment
  // (`Widget: $ref: './other.yaml#/.../Widget'`) keeps the target.
  #(dict.from_list(entries), imported)
}

/// Walk `components.parameters`, `request_bodies`, `responses`, and
/// `path_items`: for each `Ref(ref)` entry that is an external
/// component ref (e.g., `./other.yaml#/components/parameters/Foo`),
/// load the external file and replace the entry with `Value(loaded_object)`.
/// Runs before the schema refs inside those objects are rewritten.
fn load_whole_object_refs(
  loader: Loader,
  components: Components(Unresolved),
) -> Result(Components(Unresolved), Diagnostic) {
  use parameters <- result.try(load_ref_or_dict(
    loader,
    components.parameters,
    "/components/parameters/",
    planner.find_external_parameter,
  ))
  use request_bodies <- result.try(load_ref_or_dict(
    loader,
    components.request_bodies,
    "/components/requestBodies/",
    planner.find_external_request_body,
  ))
  use responses <- result.try(load_ref_or_dict(
    loader,
    components.responses,
    "/components/responses/",
    planner.find_external_response,
  ))
  use path_items <- result.map(load_ref_or_dict(
    loader,
    components.path_items,
    "/components/pathItems/",
    planner.find_external_path_item,
  ))
  Components(
    ..components,
    parameters:,
    request_bodies:,
    responses:,
    path_items:,
  )
}

/// Resolve every `Ref(ref)` whose fragment starts with `target_prefix` by
/// loading the external file and looking up the named object via `finder`.
fn load_ref_or_dict(
  loader: Loader,
  entries: Dict(String, openapi.RefOr(a)),
  target_prefix: String,
  finder: fn(OpenApiSpec(Unresolved), String, String) -> Result(a, Diagnostic),
) -> Result(Dict(String, openapi.RefOr(a)), Diagnostic) {
  list.try_fold(dict.to_list(entries), entries, fn(loaded, entry) {
    let #(name, ref_or_value) = entry
    case ref_or_value {
      openapi.Ref(ref) ->
        case planner.extract_external_component_ref(ref) {
          Some(#(file_path, prefix, object_name)) if prefix == target_prefix -> {
            let resolved_path = filepath.join(loader.base_dir, file_path)
            use spec <- result.try(loader.parse_file(resolved_path))
            use target <- result.map(finder(spec, object_name, resolved_path))
            dict.insert(loaded, name, openapi.Value(target))
          }
          _ -> Ok(loaded)
        }
      openapi.Value(_) -> Ok(loaded)
    }
  })
}

/// Placeholder target for top-level imports, whose schema is already in
/// `components.schemas`. `Reference("", "")` is never emitted as a real
/// value: `merge_imports` only takes `Inline(_)` targets.
fn already_merged() -> SchemaRef {
  Reference(ref: "", name: "")
}

/// Add every imported schema whose slot is still free.
fn merge_imports(
  schemas: Dict(String, SchemaRef),
  imports: Imports,
) -> Dict(String, SchemaRef) {
  dict.fold(imports, schemas, fn(merged, fragment_name, import_) {
    case dict.has_key(merged, fragment_name), import_.1 {
      False, Inline(_) as target -> dict.insert(merged, fragment_name, target)
      False, Reference(..) | True, _ -> merged
    }
  })
}

/// Apply `rewrite` to every value of a dict.
fn rewrite_dict(
  loader: Loader,
  entries: Dict(key, value),
  imports: Imports,
  rewrite: Rewriter(value),
) -> Result(#(Dict(key, value), Imports), Diagnostic) {
  list.try_fold(dict.to_list(entries), #(entries, imports), fn(acc, entry) {
    let #(rewritten, imports) = acc
    let #(key, value) = entry
    use #(value, imports) <- result.map(rewrite(loader, value, imports))
    #(dict.insert(rewritten, key, value), imports)
  })
}

/// Apply `rewrite` to every inline value of a dict. `Ref` entries pointing
/// at another object pass through unchanged.
fn rewrite_ref_or_dict(
  loader: Loader,
  entries: Dict(key, openapi.RefOr(value)),
  imports: Imports,
  rewrite: Rewriter(value),
) -> Result(#(Dict(key, openapi.RefOr(value)), Imports), Diagnostic) {
  use loader, ref_or_value, imports <- rewrite_dict(loader, entries, imports)
  rewrite_ref_or(loader, ref_or_value, imports, rewrite)
}

fn rewrite_ref_or(
  loader: Loader,
  ref_or_value: openapi.RefOr(value),
  imports: Imports,
  rewrite: Rewriter(value),
) -> Result(#(openapi.RefOr(value), Imports), Diagnostic) {
  case ref_or_value {
    openapi.Value(value) -> {
      use #(value, imports) <- result.map(rewrite(loader, value, imports))
      #(openapi.Value(value), imports)
    }
    openapi.Ref(_) -> Ok(#(ref_or_value, imports))
  }
}

fn rewrite_optional(
  loader: Loader,
  optional: Option(value),
  imports: Imports,
  rewrite: Rewriter(value),
) -> Result(#(Option(value), Imports), Diagnostic) {
  case optional {
    Some(value) -> {
      use #(value, imports) <- result.map(rewrite(loader, value, imports))
      #(Some(value), imports)
    }
    None -> Ok(#(None, imports))
  }
}

fn rewrite_list(
  loader: Loader,
  items: List(value),
  imports: Imports,
  rewrite: Rewriter(value),
) -> Result(#(List(value), Imports), Diagnostic) {
  use #(rewritten, imports) <- result.map(
    list.try_fold(items, #([], imports), fn(acc, item) {
      let #(rewritten, imports) = acc
      use #(item, imports) <- result.map(rewrite(loader, item, imports))
      #([item, ..rewritten], imports)
    }),
  )
  #(list.reverse(rewritten), imports)
}

/// Rewrite the refs one level inside a `components.schemas` entry: object
/// properties and `additionalProperties`, array items, and composition
/// branches.
///
/// Collisions are surfaced rather than silently resolved:
///   - if the nested fragment name matches a schema that was originally
///     authored inline in the main spec, error (silent-shadowing guard);
///   - if two refs pull the same fragment name from different source files
///     (whether nested or top-level), error;
///   - same-file re-imports remain idempotent.
fn rewrite_component_schema(
  loader: Loader,
  schema_ref: SchemaRef,
  imports: Imports,
) -> Result(#(SchemaRef, Imports), Diagnostic) {
  case schema_ref {
    Inline(
      openapi.ObjectSchema(properties:, additional_properties:, ..) as object,
    ) -> {
      use #(properties, imports) <- result.try(rewrite_dict(
        loader,
        properties,
        imports,
        rewrite_schema_ref,
      ))
      use #(additional_properties, imports) <- result.map(
        rewrite_additional_properties(loader, additional_properties, imports),
      )
      #(
        Inline(
          openapi.ObjectSchema(..object, properties:, additional_properties:),
        ),
        imports,
      )
    }
    Inline(openapi.ArraySchema(items:, ..) as array) -> {
      use #(items, imports) <- result.map(rewrite_schema_ref(
        loader,
        items,
        imports,
      ))
      #(Inline(openapi.ArraySchema(..array, items:)), imports)
    }
    Inline(openapi.AllOfSchema(metadata:, schemas:)) -> {
      use #(schemas, imports) <- result.map(rewrite_list(
        loader,
        schemas,
        imports,
        rewrite_schema_ref,
      ))
      #(Inline(openapi.AllOfSchema(metadata:, schemas:)), imports)
    }
    Inline(openapi.OneOfSchema(schemas:, ..) as one_of) -> {
      use #(schemas, imports) <- result.map(rewrite_list(
        loader,
        schemas,
        imports,
        rewrite_schema_ref,
      ))
      #(Inline(openapi.OneOfSchema(..one_of, schemas:)), imports)
    }
    Inline(openapi.AnyOfSchema(schemas:, ..) as any_of) -> {
      use #(schemas, imports) <- result.map(rewrite_list(
        loader,
        schemas,
        imports,
        rewrite_schema_ref,
      ))
      #(Inline(openapi.AnyOfSchema(..any_of, schemas:)), imports)
    }
    Inline(openapi.StringSchema(..))
    | Inline(openapi.IntegerSchema(..))
    | Inline(openapi.NumberSchema(..))
    | Inline(openapi.BooleanSchema(..))
    | Reference(..) -> Ok(#(schema_ref, imports))
  }
}

/// Hoist the target of a `Typed(SchemaRef)` whose ref is external.
fn rewrite_additional_properties(
  loader: Loader,
  additional: openapi.AdditionalProperties,
  imports: Imports,
) -> Result(#(openapi.AdditionalProperties, Imports), Diagnostic) {
  case additional {
    openapi.Typed(schema_ref) -> {
      use #(schema_ref, imports) <- result.map(rewrite_schema_ref(
        loader,
        schema_ref,
        imports,
      ))
      #(openapi.Typed(schema_ref), imports)
    }
    openapi.Forbidden | openapi.Untyped | openapi.Unspecified ->
      Ok(#(additional, imports))
  }
}

/// Rewrite the path-level `parameters` and every populated method slot of a
/// `PathItem`. Used for `paths`, `components.path_items` and callbacks.
fn rewrite_path_item(
  loader: Loader,
  path_item: openapi.PathItem(Unresolved),
  imports: Imports,
) -> Result(#(openapi.PathItem(Unresolved), Imports), Diagnostic) {
  let rewrite_method = fn(operation, imports) {
    rewrite_optional(loader, operation, imports, rewrite_operation)
  }
  use #(parameters, imports) <- result.try(rewrite_parameters(
    loader,
    path_item.parameters,
    imports,
  ))
  use #(get, imports) <- result.try(rewrite_method(path_item.get, imports))
  use #(post, imports) <- result.try(rewrite_method(path_item.post, imports))
  use #(put, imports) <- result.try(rewrite_method(path_item.put, imports))
  use #(delete, imports) <- result.try(rewrite_method(path_item.delete, imports))
  use #(patch, imports) <- result.try(rewrite_method(path_item.patch, imports))
  use #(head, imports) <- result.try(rewrite_method(path_item.head, imports))
  use #(options, imports) <- result.try(rewrite_method(
    path_item.options,
    imports,
  ))
  use #(trace, imports) <- result.map(rewrite_method(path_item.trace, imports))
  #(
    openapi.PathItem(
      ..path_item,
      parameters:,
      get:,
      post:,
      put:,
      delete:,
      patch:,
      head:,
      options:,
      trace:,
    ),
    imports,
  )
}

fn rewrite_operation(
  loader: Loader,
  operation: openapi.Operation(Unresolved),
  imports: Imports,
) -> Result(#(openapi.Operation(Unresolved), Imports), Diagnostic) {
  use #(parameters, imports) <- result.try(rewrite_parameters(
    loader,
    operation.parameters,
    imports,
  ))
  use #(request_body, imports) <- result.try(
    rewrite_optional(
      loader,
      operation.request_body,
      imports,
      fn(loader, body, imports) {
        rewrite_ref_or(loader, body, imports, rewrite_request_body)
      },
    ),
  )
  use #(responses, imports) <- result.try(rewrite_ref_or_dict(
    loader,
    operation.responses,
    imports,
    rewrite_response,
  ))
  use #(callbacks, imports) <- result.map(rewrite_ref_or_dict(
    loader,
    operation.callbacks,
    imports,
    rewrite_callback,
  ))
  #(
    openapi.Operation(
      ..operation,
      callbacks:,
      parameters:,
      request_body:,
      responses:,
    ),
    imports,
  )
}

fn rewrite_callback(
  loader: Loader,
  callback: openapi.Callback(Unresolved),
  imports: Imports,
) -> Result(#(openapi.Callback(Unresolved), Imports), Diagnostic) {
  use #(entries, imports) <- result.map(rewrite_ref_or_dict(
    loader,
    callback.entries,
    imports,
    rewrite_path_item,
  ))
  #(openapi.Callback(entries:), imports)
}

fn rewrite_parameters(
  loader: Loader,
  parameters: List(openapi.RefOr(openapi.Parameter(Unresolved))),
  imports: Imports,
) -> Result(
  #(List(openapi.RefOr(openapi.Parameter(Unresolved))), Imports),
  Diagnostic,
) {
  use loader, parameter, imports <- rewrite_list(loader, parameters, imports)
  rewrite_ref_or(loader, parameter, imports, rewrite_parameter)
}

fn rewrite_parameter(
  loader: Loader,
  parameter: openapi.Parameter(Unresolved),
  imports: Imports,
) -> Result(#(openapi.Parameter(Unresolved), Imports), Diagnostic) {
  use #(payload, imports) <- result.map(case parameter.payload {
    openapi.ParameterSchema(schema_ref) -> {
      use #(schema_ref, imports) <- result.map(rewrite_schema_ref(
        loader,
        schema_ref,
        imports,
      ))
      #(openapi.ParameterSchema(schema_ref), imports)
    }
    openapi.ParameterContent(content) -> {
      use #(content, imports) <- result.map(rewrite_content(
        loader,
        content,
        imports,
      ))
      #(openapi.ParameterContent(content), imports)
    }
  })
  #(openapi.Parameter(..parameter, payload:), imports)
}

fn rewrite_request_body(
  loader: Loader,
  body: openapi.RequestBody(Unresolved),
  imports: Imports,
) -> Result(#(openapi.RequestBody(Unresolved), Imports), Diagnostic) {
  use #(content, imports) <- result.map(rewrite_content(
    loader,
    body.content,
    imports,
  ))
  #(openapi.RequestBody(..body, content:), imports)
}

fn rewrite_response(
  loader: Loader,
  response: openapi.Response(Unresolved),
  imports: Imports,
) -> Result(#(openapi.Response(Unresolved), Imports), Diagnostic) {
  use #(content, imports) <- result.try(rewrite_content(
    loader,
    response.content,
    imports,
  ))
  use #(headers, imports) <- result.map(rewrite_dict(
    loader,
    response.headers,
    imports,
    rewrite_header,
  ))
  #(openapi.Response(..response, content:, headers:), imports)
}

fn rewrite_header(
  loader: Loader,
  header: openapi.Header,
  imports: Imports,
) -> Result(#(openapi.Header, Imports), Diagnostic) {
  use #(schema, imports) <- result.map(rewrite_optional(
    loader,
    header.schema,
    imports,
    rewrite_schema_ref,
  ))
  #(openapi.Header(..header, schema:), imports)
}

/// Rewrite the schema of every media type in a `content` map.
fn rewrite_content(
  loader: Loader,
  content: Dict(String, openapi.MediaType),
  imports: Imports,
) -> Result(#(Dict(String, openapi.MediaType), Imports), Diagnostic) {
  use loader, media_type, imports <- rewrite_dict(loader, content, imports)
  use #(schema, imports) <- result.map(rewrite_optional(
    loader,
    media_type.schema,
    imports,
    rewrite_schema_ref,
  ))
  #(openapi.MediaType(..media_type, schema:), imports)
}

/// Core external-ref hoisting step. If `schema_ref` is a relative-file
/// external ref, the referenced schema is staged for merging and the ref is
/// rewritten to a local `#/components/schemas/<fragment>` ref. Otherwise the
/// ref passes through unchanged.
fn rewrite_schema_ref(
  loader: Loader,
  schema_ref: SchemaRef,
  imports: Imports,
) -> Result(#(SchemaRef, Imports), Diagnostic) {
  case planner.extract_external_ref(schema_ref) {
    Some(#(relative_path, fragment_name)) -> {
      let resolved_path = filepath.join(loader.base_dir, relative_path)
      use _ <- result.try(planner.check_nested_local_collision(
        fragment_name,
        resolved_path,
        loader.original_local_names,
      ))
      use _ <- result.try(planner.check_nested_cross_file_collision(
        fragment_name,
        resolved_path,
        imports,
      ))
      use target <- result.map(load_schema(loader, resolved_path, fragment_name))
      #(
        local_reference(fragment_name),
        dict.insert(imports, fragment_name, #(resolved_path, target)),
      )
    }
    None -> Ok(#(schema_ref, imports))
  }
}

fn load_schema(
  loader: Loader,
  resolved_path: String,
  fragment_name: String,
) -> Result(SchemaRef, Diagnostic) {
  use spec <- result.try(loader.parse_file(resolved_path))
  planner.find_external_schema(spec, fragment_name, resolved_path)
}

fn local_reference(fragment_name: String) -> SchemaRef {
  Reference(ref: "#/components/schemas/" <> fragment_name, name: fragment_name)
}
