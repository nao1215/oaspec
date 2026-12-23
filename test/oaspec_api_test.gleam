//// The library entry points in the root `oaspec` module.

import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import oaspec
import oaspec/config
import oaspec/openapi
import simplifile

const yaml_spec =
  "openapi: 3.0.3
info:
  title: Pets
  version: '1'
paths:
  /pets:
    get:
      operationId: listPets
      responses:
        '200':
          description: ok
"

const json_spec =
  "{\"openapi\": \"3.0.3\", \"info\": {\"title\": \"Pets\", \"version\": \"1\"}, \"paths\": {}}"

fn config_for(dir: String, mode: config.GenerateMode) -> config.Config {
  config.Config(
    input: "unused.yaml",
    output_server: dir <> "/api",
    output_client: dir <> "/api_client",
    package: "api",
    mode:,
    validate: True,
    include: config.Include(tags: [], paths: []),
    handler_layout: config.SingleFile,
  )
}

pub fn parse_string_reads_yaml_test() {
  let assert Ok(spec) = oaspec.parse_string(yaml_spec)
  assert spec.info.title == "Pets"
}

pub fn parse_string_reads_json_test() {
  let assert Ok(spec) = oaspec.parse_string(json_spec)
  assert spec.openapi == "3.0.3"
}

pub fn parse_string_reports_missing_field_test() {
  let assert Error(diagnostic) =
    oaspec.parse_string("openapi: 3.0.3\npaths: {}\n")
  assert diagnostic.code == "missing_field"
}

pub fn diagnostic_to_string_matches_documented_example_test() {
  let diagnostic =
    openapi.Diagnostic(
      code: "missing_field",
      phase: openapi.PhaseParse,
      severity: openapi.SeverityError,
      target: openapi.TargetBoth,
      pointer: "info",
      source_loc: openapi.SourceLoc(line: 3, column: 3),
      message: "Missing required field: title",
      hint: None,
    )
  assert openapi.diagnostic_to_string(diagnostic)
    == "[Parse] Error at info: Missing required field: title (line 3, column 3)"
}

pub fn parse_file_reports_unreadable_file_test() {
  let assert Error(diagnostic) = oaspec.parse_file("test/fixtures/no_such.yaml")
  assert diagnostic.code == "file_error"
}

pub fn resolve_rejects_dangling_ref_test() {
  let assert Ok(spec) =
    oaspec.parse_string(
      "openapi: 3.0.3
info: {title: Pets, version: '1'}
paths: {}
components:
  schemas:
    Pet:
      $ref: '#/components/schemas/Missing'
",
    )
  let assert Error(_) = oaspec.resolve(spec)
}

pub fn resolve_accepts_valid_spec_test() {
  let assert Ok(spec) = oaspec.parse_string(yaml_spec)
  let assert Ok(resolved) = oaspec.resolve(spec)
  assert resolved.info.title == "Pets"
}

pub fn generate_places_files_under_output_dirs_test() {
  let assert Ok(spec) = oaspec.parse_string(yaml_spec)
  let assert Ok(generated) =
    oaspec.generate(spec, config_for("./test_output/api_test", config.Both))
  let paths = list.map(generated.files, fn(file) { file.path })
  assert list.contains(paths, "./test_output/api_test/api/types.gleam")
  assert list.contains(paths, "./test_output/api_test/api_client/client.gleam")
  let assert Ok(handlers) =
    list.find(generated.files, fn(file) {
      string.ends_with(file.path, "/handlers.gleam")
    })
  assert handlers.write_mode == oaspec.SkipIfExists
}

pub fn validate_returns_warnings_test() {
  let assert Ok(spec) = oaspec.parse_string(yaml_spec)
  let assert Ok(warnings) =
    oaspec.validate(spec, config_for("./test_output/api_test", config.Client))
  assert warnings == []
}

pub fn write_writes_files_and_keeps_user_files_test() {
  let dir = "./test_output/api_write_test"
  let _ignored_delete = simplifile.delete(dir)
  let assert Ok(spec) = oaspec.parse_string(yaml_spec)
  let assert Ok(generated) =
    oaspec.generate(spec, config_for(dir, config.Server))
  let assert Ok(written) = oaspec.write(generated)
  assert list.length(written) == list.length(generated.files)
  let handlers = dir <> "/api/handlers.gleam"
  let assert Ok(Nil) = simplifile.write(handlers, "// mine\n")
  let assert Ok(rewritten) = oaspec.write(generated)
  assert !list.contains(rewritten, handlers)
  assert simplifile.read(handlers) == Ok("// mine\n")
  let _ignored_delete = simplifile.delete(dir)
}

pub fn parse_string_refuses_input_over_the_size_cap_test() {
  let content = "openapi: 3.0.3\n# " <> string.repeat("x", 16 * 1024 * 1024)
  let assert Error(diagnostic) = oaspec.parse_string(content)
  assert diagnostic.code == "parse_limit_exceeded"
}

pub fn parse_file_refuses_input_over_the_size_cap_test() {
  let path = "./test_output/api_limit_test.yaml"
  let assert Ok(Nil) = simplifile.create_directory_all("./test_output")
  let assert Ok(Nil) =
    simplifile.write(
      path,
      "openapi: 3.0.3\n# " <> string.repeat("x", 16 * 1024 * 1024),
    )
  let result = oaspec.parse_file(path)
  let _ignored_delete = simplifile.delete(path)
  let assert Error(diagnostic) = result
  assert diagnostic.code == "parse_limit_exceeded"
}

pub fn generate_rejects_output_dir_that_does_not_match_package_test() {
  let assert Ok(spec) = oaspec.parse_string(yaml_spec)
  let cfg =
    config.Config(
      ..config_for("./test_output/api_test", config.Server),
      output_server: "./test_output/api_test/server",
    )
  let assert Error(oaspec.InvalidConfig(config.InvalidValue(
    field: "output.server",
    ..,
  ))) = oaspec.generate(spec, cfg)
  let assert Error(oaspec.InvalidConfig(_)) = oaspec.validate(spec, cfg)
}

pub fn generate_rejects_misplaced_src_directory_test() {
  let assert Ok(spec) = oaspec.parse_string(yaml_spec)
  let cfg =
    config.Config(
      ..config_for("./test_output/api_test", config.Server),
      output_server: "./src/gen/api",
    )
  let assert Error(oaspec.InvalidConfig(config.InvalidValue(
    field: "output.server",
    ..,
  ))) = oaspec.generate(spec, cfg)
}

/// The warnings and errors `oaspec.validate` reports for a document with
/// `rest` after its version, for a server and a client.
fn messages(version: String, rest: String) -> List(String) {
  let assert Ok(spec) =
    oaspec.parse_string(
      "openapi: " <> version <> "\ninfo: {title: Pets, version: '1'}\n" <> rest,
    )
  let diagnostics = case oaspec.validate(spec, config_for("gen", config.Both)) {
    Ok(warnings) -> warnings
    Error(error) -> {
      let assert oaspec.InvalidSpec(errors) = error
      errors
    }
  }
  list.map(diagnostics, fn(diagnostic) { diagnostic.message })
}

fn mentions(messages: List(String), text: String) -> Bool {
  list.any(messages, string.contains(_, text))
}

pub fn unused_components_are_warned_about_only_when_present_test() {
  let sections = [
    #("Component headers", "headers: {X-A: {schema: {type: string}}}"),
    #("Component examples", "examples: {One: {value: 1}}"),
    #("Component links", "links: {Next: {operationId: listPets}}"),
  ]
  use #(warning, section) <- list.each(sections)
  let found = messages("3.0.3", "paths: {}\ncomponents: {" <> section <> "}\n")
  assert mentions(found, warning)
  assert list.filter(sections, fn(other) { mentions(found, other.0) })
    == [#(warning, section)]
}

pub fn single_response_media_type_is_not_warned_about_test() {
  let paths = fn(content) {
    "paths: {/pets: {get: {operationId: listPets, responses: {'200': {description: ok, content: {"
    <> content
    <> "}}}}}}\n"
  }
  let json = "application/json: {schema: {type: string}}"
  assert messages("3.0.3", paths(json)) == []
  assert mentions(
    messages("3.0.3", paths(json <> ", text/plain: {schema: {type: string}}")),
    "Multiple response content types",
  )
}

pub fn unsupported_keyword_error_explains_that_keyword_test() {
  let found =
    messages(
      "3.1.0",
      "paths: {}\ncomponents: {schemas: {Pet: {type: object, not: {type: string}}}}\n",
    )
  assert mentions(found, "See: Negation not supported")
}

pub fn type_list_is_rejected_only_with_a_constraint_test() {
  let schema = fn(fields) {
    messages(
      "3.1.0",
      "paths: {}\ncomponents: {schemas: {Value: {" <> fields <> "}}}\n",
    )
  }
  let rejection = "type-specific constraints"
  use types <- list.each([
    "[string, integer]", "[integer, string]", "[number, string]",
    "[boolean, string]", "[object, string]",
  ])
  assert !mentions(schema("type: " <> types), rejection)
  assert mentions(schema("type: [integer, string], minimum: 1"), rejection)
}

pub fn deprecated_is_false_unless_given_test() {
  let flags = fn(fields) {
    let assert Ok(spec) =
      oaspec.parse_string(
        "openapi: 3.0.3\ninfo: {title: Pets, version: '1'}\npaths: {/pets: {get: {"
        <> fields
        <> "operationId: listPets, parameters: [{"
        <> fields
        <> "name: page, in: query, schema: {type: integer}}], responses: {'200': {description: ok}}}}}\n",
      )
    let assert Ok(openapi.Value(path)) = dict.get(spec.paths, "/pets")
    let assert Some(operation) = path.get
    let assert [openapi.Value(parameter)] = operation.parameters
    #(operation.deprecated, parameter.deprecated)
  }
  assert flags("") == #(False, False)
  assert flags("deprecated: true, ") == #(True, True)
}

pub fn only_the_client_directory_may_end_in_client_test() {
  let generate = fn(server, client) {
    let assert Ok(spec) = oaspec.parse_string(yaml_spec)
    let config =
      config.Config(
        ..config_for("gen", config.Both),
        output_server: "gen/" <> server,
        output_client: "gen/" <> client,
      )
    oaspec.generate(spec, config) |> result.is_ok
  }
  assert generate("api", "api_client")
  assert !generate("api_client", "api")
}

pub fn form_field_with_a_dangling_ref_is_reported_for_client_and_server_test() {
  // Not as a shape that only the server cannot handle.
  let found =
    messages(
      "3.0.3",
      "paths: {/pets: {post: {operationId: addPet, requestBody: {required: true, content: {application/x-www-form-urlencoded: {schema: {type: object, properties: {name: {$ref: '#/components/schemas/Gone'}}}}}}, responses: {'200': {description: ok}}}}}\n",
    )
  assert mentions(found, "Unresolved schema reference")
  assert mentions(found, "does not yet know how to serialise")
  assert !mentions(found, "server request bodies only support")
}

/// The messages for a document with these component schemas.
fn schema_messages(schemas: List(String)) -> List(String) {
  messages(
    "3.0.3",
    "paths: {}\ncomponents:\n  schemas:\n"
      <> string.concat(list.map(schemas, fn(line) { "    " <> line <> "\n" })),
  )
}

const pet = "Pet: {type: object, properties: {name: {type: string}}}"

pub fn scalar_variant_in_an_object_allof_is_an_error_test() {
  let union =
    "Label: {oneOf: [{type: string}, {$ref: '#/components/schemas/Pet'}]}"
  assert schema_messages([
      pet,
      union,
      "Tagged: {allOf: [{type: object, properties: {tag: {type: string}}}, {$ref: '#/components/schemas/Label'}]}",
    ])
    == [
      "'Label' is a oneOf or anyOf in an allOf that describes an object, but its variant 'LabelVariant0' is not an object. No value can satisfy both.",
    ]
  // An allOf with nothing else in it is the union itself.
  assert schema_messages([
      pet,
      union,
      "Wrapped: {description: A label, allOf: [{$ref: '#/components/schemas/Label'}]}",
    ])
    == []
}

pub fn restricting_union_in_an_allof_is_a_warning_test() {
  assert schema_messages([
      "Range: {allOf: [{type: object, properties: {from: {type: string}, to: {type: string}}}, {anyOf: [{required: [from]}, {required: [to]}]}]}",
    ])
    == [
      "'RangePart1' is a oneOf or anyOf whose variants declare no properties. The generated code does not check it.",
    ]
}

pub fn closed_variant_in_an_allof_is_a_warning_test() {
  let range = fn(properties) {
    schema_messages([
      pet,
      "Owned: {allOf: [{type: object, properties: {owner: {type: string}, age: {type: integer}}}, {oneOf: [{$ref: '#/components/schemas/Pet'}, {type: object, additionalProperties: false, properties: {"
        <> properties
        <> "}}]}]}",
    ])
  }
  assert range("size: {type: integer}")
    == [
      "Variant 'OwnedPart1Variant1' has additionalProperties: false but does not declare 'age', 'owner' of the same allOf, so an object with them never matches it.",
    ]
  assert range("owner: {type: string}, age: {type: integer}") == []
}
