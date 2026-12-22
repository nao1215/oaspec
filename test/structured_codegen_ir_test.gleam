import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import oaspec
import oaspec/config
import oaspec/internal/codegen/client as client_gen
import oaspec/internal/codegen/client_ir
import oaspec/internal/codegen/context
import oaspec/internal/codegen/guards
import oaspec/internal/codegen/router_ir
import oaspec/internal/codegen/server as server_gen
import oaspec/internal/openapi/hoist
import oaspec/internal/openapi/resolve
import oaspec/internal/openapi/schema
import oaspec/openapi
import simplifile

const guard_integration_spec =
  "
openapi: 3.0.3
info:
  title: Guard Integration Test
  version: 1.0.0
servers:
  - url: https://example.com
paths:
  /pets:
    post:
      operationId: createPet
      requestBody:
        required: true
        content:
          application/json:
            schema:
              $ref: '#/components/schemas/CreatePetRequest'
      responses:
        '201':
          description: Created
components:
  schemas:
    CreatePetRequest:
      type: object
      required: [name]
      properties:
        name:
          type: string
          minLength: 1
          maxLength: 100
"

const duplicate_guard_spec =
  "
openapi: 3.0.3
info:
  title: Guard Dedup Test
  version: 1.0.0
paths:
  /uploads:
    post:
      operationId: createUpload
      requestBody:
        required: true
        content:
          application/json:
            schema:
              $ref: '#/components/schemas/InlineUpload'
      responses:
        '200':
          description: ok
components:
  schemas:
    UploadCommon:
      type: object
      required: [title]
      properties:
        title:
          type: string
          minLength: 3
          maxLength: 100
    InlineUpload:
      allOf:
        - $ref: '#/components/schemas/UploadCommon'
        - type: object
          required: [content_b64]
          properties:
            content_b64: { type: string }
    ReferencedUpload:
      allOf:
        - $ref: '#/components/schemas/UploadCommon'
        - type: object
          required: [source_url]
          properties:
            source_url: { type: string }
"

fn make_ctx_from_yaml(yaml: String, validate: Bool) -> context.Context {
  let assert Ok(spec) = oaspec.parse_string(yaml)
  let assert Ok(resolved) = resolve.resolve(spec)
  let resolved = hoist.hoist(resolved)
  let cfg =
    config.Config(
      input: "test.yaml",
      output_server: "./test_output/api",
      output_client: "./test_output_client/api",
      package: "api",
      mode: config.Both,
      validate: validate,
      include: config.Include(tags: [], paths: []),
      handler_layout: config.SingleFile,
    )
  context.new(resolved, cfg)
}

pub fn client_ir_tracks_guard_import_requirements_test() {
  let ctx = make_ctx_from_yaml(guard_integration_spec, True)
  let requirements = client_ir.analyze(ctx)

  requirements.needs_guards |> should.be_true()
  client_ir.imports(requirements, ctx)
  |> list.contains("api/guards")
  |> should.be_true()
}

pub fn router_ir_tracks_guard_import_requirements_test() {
  let ctx = make_ctx_from_yaml(guard_integration_spec, True)
  let requirements = router_ir.analyze(ctx)
  let imports = router_ir.imports(requirements, ctx)

  requirements.needs_guards |> should.be_true()
  requirements.needs_json_for_guards |> should.be_true()
  imports |> list.contains("gleam/json") |> should.be_true()
  imports |> list.contains("api/guards") |> should.be_true()
}

pub fn guards_dedupe_structurally_test() {
  let ctx = make_ctx_from_yaml(duplicate_guard_spec, False)
  let assert [context.GeneratedFile(content:, ..)] = guards.generate(ctx)
  let definition = fn(schema) {
    "pub fn validate_"
    <> schema
    <> "_title_length(value: String) -> Result(String, ValidationFailure) {\n"
  }
  // The name that sorts first keeps the body; the others call it.
  string.contains(
    content,
    definition("inline_upload") <> "  let len = string.length(value)\n",
  )
  |> should.be_true()
  list.each(["referenced_upload", "upload_common"], fn(schema) {
    string.contains(
      content,
      definition(schema) <> "  validate_inline_upload_title_length(value)\n}\n",
    )
    |> should.be_true()
  })
}

/// The allOf helper schemas `hoist` creates get no type, so nothing may call
/// a validator for them.
pub fn internal_schema_has_no_validator_test() {
  let constrained =
    openapi.StringSchema(
      metadata: schema.default_metadata(),
      format: None,
      enum_values: [],
      min_length: Some(1),
      max_length: None,
      pattern: None,
    )
  let ctx = make_ctx_from_yaml(duplicate_guard_spec, False)
  let spec =
    openapi.OpenApiSpec(
      ..context.spec(ctx),
      components: Some(
        openapi.Components(
          ..schema.empty_components(),
          schemas: dict.from_list([
            #("Name", openapi.Inline(constrained)),
            #("Helper", openapi.Inline(schema.set_internal(constrained))),
          ]),
        ),
      ),
    )
  let ctx = context.new(spec, context.config(ctx))
  guards.schema_has_validator("Name", ctx) |> should.be_true()
  guards.schema_has_validator("Helper", ctx) |> should.be_false()
}

/// A spec with no servers whose `paths:` section is `paths`, indented as
/// a top-level key's value.
fn spec_with_paths(paths: String) -> String {
  "openapi: 3.0.3\ninfo:\n  title: T\n  version: 1.0.0\npaths:\n" <> paths
}

fn client_requirements(paths: String) -> client_ir.ClientRequirements {
  make_ctx_from_yaml(spec_with_paths(paths), False) |> client_ir.analyze
}

const plain_get =
  "  /x:
    get:
      operationId: getX
      responses:
        '200':
          description: ok
          content:
            application/json:
              schema: { type: string }
"

pub fn client_ir_plain_get_needs_no_extra_helpers_test() {
  // One JSON response, no servers, no parameters: no float, no
  // multi-content handling, no Some constructor for a server override.
  let requirements = client_requirements(plain_get)
  requirements.needs_float |> should.be_false()
  requirements.has_multi_content_response |> should.be_false()
  requirements.needs_some_ctor |> should.be_false()
  requirements.needs_bytes_helper |> should.be_false()
}

pub fn client_ir_number_query_parameter_needs_float_test() {
  let requirements =
    client_requirements(
      "  /x:
    get:
      operationId: getX
      parameters:
        - name: ratio
          in: query
          required: true
          schema: { type: number }
      responses:
        '204':
          description: ok
",
    )
  requirements.needs_float |> should.be_true()
}

pub fn client_ir_number_response_header_needs_float_test() {
  let requirements =
    client_requirements(
      "  /x:
    get:
      operationId: getX
      responses:
        '204':
          description: ok
          headers:
            X-Ratio:
              schema: { type: number }
",
    )
  requirements.needs_float |> should.be_true()
}

fn form_body(schema: String) -> String {
  "  /x:
    post:
      operationId: postX
      requestBody:
        required: true
        content:
          application/x-www-form-urlencoded:
" <> schema <> "      responses:
        '204':
          description: ok
"
}

pub fn client_ir_form_integer_field_needs_int_test() {
  let requirements =
    client_requirements(form_body(
      "            schema:
              type: object
              required: [count]
              properties:
                count: { type: integer }
",
    ))
  requirements.needs_int |> should.be_true()
  requirements.needs_float |> should.be_false()
}

pub fn client_ir_form_number_field_needs_float_test() {
  let requirements =
    client_requirements(form_body(
      "            schema:
              type: object
              required: [ratio]
              properties:
                ratio: { type: number }
",
    ))
  requirements.needs_float |> should.be_true()
  requirements.needs_int |> should.be_false()
}

pub fn client_ir_form_string_field_needs_neither_int_nor_float_test() {
  let requirements =
    client_requirements(form_body(
      "            schema:
              type: object
              required: [name]
              properties:
                name: { type: string }
",
    ))
  requirements.needs_int |> should.be_false()
  requirements.needs_float |> should.be_false()
}

pub fn client_ir_form_body_without_schema_needs_neither_int_nor_float_test() {
  let requirements = client_requirements(form_body("            {}\n"))
  requirements.needs_int |> should.be_false()
  requirements.needs_float |> should.be_false()
}

pub fn client_ir_octet_stream_response_needs_bytes_helper_test() {
  let requirements =
    client_requirements(
      "  /x:
    get:
      operationId: getX
      responses:
        '200':
          description: ok
          content:
            application/octet-stream:
              schema: { type: string, format: binary }
",
    )
  requirements.needs_bytes_helper |> should.be_true()
}

pub fn client_ir_json_body_does_not_need_string_test() {
  // Only multipart bodies with inline object fields pull in gleam/string.
  let requirements =
    client_requirements(
      "  /x:
    post:
      operationId: postX
      requestBody:
        required: true
        content:
          application/json:
            schema:
              type: object
              properties:
                inner:
                  type: object
                  properties:
                    a: { type: string }
      responses:
        '204':
          description: ok
",
    )
  requirements.needs_string |> should.be_false()
}

fn router_requirements(
  paths: String,
  validate: Bool,
) -> router_ir.RouterRequirements {
  make_ctx_from_yaml(spec_with_paths(paths), validate) |> router_ir.analyze
}

pub fn router_ir_plain_deep_object_has_no_untyped_additional_properties_test() {
  let requirements =
    router_requirements(
      "  /x:
    get:
      operationId: getX
      parameters:
        - name: filter
          in: query
          style: deepObject
          explode: true
          schema:
            type: object
            properties:
              a: { type: string }
      responses:
        '204':
          description: ok
",
      False,
    )
  requirements.has_deep_object |> should.be_true()
  requirements.has_deep_object_untyped_ap |> should.be_false()
}

const octet_stream_upload =
  "  /bin:
    post:
      operationId: upload
      requestBody:
        required: true
        content:
          application/octet-stream:
            schema: { type: string, format: binary }
      responses:
        '204':
          description: ok
"

pub fn router_ir_octet_stream_body_alone_needs_no_bit_array_import_test() {
  // The route arms convert `body` to a String only for a body that is not
  // octet-stream, so an octet-stream body alone needs no `gleam/bit_array`.
  let requirements = router_requirements(octet_stream_upload, False)
  requirements.has_binary_request_body |> should.be_true()
  requirements.needs_bit_array_import |> should.be_false()
}

pub fn router_ir_inline_query_array_needs_list_test() {
  let requirements =
    router_requirements(
      "  /x:
    get:
      operationId: getX
      parameters:
        - name: ids
          in: query
          required: true
          schema:
            type: array
            items: { type: string }
      responses:
        '204':
          description: ok
",
      False,
    )
  requirements.needs_list_import |> should.be_true()
  // The items are split out of one String.
  requirements.needs_string |> should.be_true()
}

pub fn router_ir_optional_multipart_field_needs_option_test() {
  let requirements =
    router_requirements(
      "  /parts:
    post:
      operationId: sendParts
      requestBody:
        required: true
        content:
          multipart/form-data:
            schema:
              type: object
              properties:
                note: { type: string }
      responses:
        '204':
          description: ok
",
      False,
    )
  requirements.needs_option |> should.be_true()
}

pub fn router_ir_required_response_header_needs_no_option_test() {
  let requirements =
    router_requirements(
      "  /x:
    get:
      operationId: getX
      responses:
        '204':
          description: ok
          headers:
            X-Id:
              required: true
              schema: { type: string }
",
      False,
    )
  requirements.needs_option |> should.be_false()
}

pub fn router_ir_guards_follow_the_request_body_schema_test() {
  let body = fn(schema) { "  /x:
    post:
      operationId: postX
      requestBody:
        required: true
        content:
          application/json:
            schema: " <> schema <> "
      responses:
        '204':
          description: ok
" }
  router_requirements(
    body("{ type: object, properties: { a: { type: string, minLength: 1 } } }"),
    True,
  ).needs_guards
  |> should.be_true()
  router_requirements(body("{ type: string }"), True).needs_guards
  |> should.be_false()
}

pub fn router_ir_deep_object_ref_with_additional_properties_test() {
  let requirements =
    make_ctx_from_yaml(
      spec_with_paths(
        "  /x:
    get:
      operationId: getX
      parameters:
        - name: filter
          in: query
          style: deepObject
          explode: true
          required: true
          schema:
            $ref: '#/components/schemas/Filter'
      responses:
        '204':
          description: ok
",
      )
        <> "components:
  schemas:
    Filter:
      type: object
      additionalProperties: { type: string }
",
      False,
    )
    |> router_ir.analyze
  requirements.has_deep_object_with_ap |> should.be_true()
}

fn required_form_body(schema: String) -> String {
  "  /f:
    post:
      operationId: postF
      requestBody:
        required: true
        content:
          application/x-www-form-urlencoded:
            schema:
" <> schema <> "      responses:
        '204':
          description: ok
"
}

pub fn router_ir_optional_form_field_needs_option_test() {
  router_requirements(
    required_form_body(
      "              type: object
              properties:
                note: { type: string }
",
    ),
    False,
  ).needs_option
  |> should.be_true()
}

pub fn router_ir_optional_field_inside_a_form_object_needs_option_test() {
  router_requirements(
    required_form_body(
      "              type: object
              required: [meta]
              properties:
                meta:
                  type: object
                  properties:
                    note: { type: string }
",
    ),
    False,
  ).needs_option
  |> should.be_true()
}

/// A multipart upload whose body has the `properties` given, indented as
/// the value of `properties:`, and requires the names in `required`.
fn multipart_upload(required: String, properties: String) -> String {
  "  /upload:
    post:
      operationId: upload
      requestBody:
        required: true
        content:
          multipart/form-data:
            schema:
              type: object
              required: " <> required <> "
              properties:
" <> properties <> "      responses:
        '204':
          description: ok
"
}

pub fn client_ir_optional_multipart_array_field_needs_some_and_none_test() {
  // The field is written in a `Some(v) -> ... None -> parts` arm.
  let requirements =
    client_requirements(multipart_upload(
      "[]",
      "                tags: { type: array, items: { type: string } }\n",
    ))
  requirements.needs_some_ctor |> should.be_true()
}

pub fn client_ir_optional_multipart_object_field_needs_some_test() {
  let requirements =
    client_requirements(multipart_upload(
      "[]",
      "                meta: { type: object, properties: { a: { type: string } } }\n",
    ))
  requirements.needs_some_ctor |> should.be_true()
}

pub fn client_ir_required_multipart_array_field_needs_no_some_test() {
  let requirements =
    client_requirements(multipart_upload(
      "[tags]",
      "                tags: { type: array, items: { type: string } }\n",
    ))
  requirements.needs_some_ctor |> should.be_false()
}

pub fn client_ir_optional_multipart_scalar_field_needs_no_some_test() {
  let requirements =
    client_requirements(multipart_upload(
      "[]",
      "                name: { type: string }\n",
    ))
  requirements.needs_some_ctor |> should.be_false()
}

pub fn client_ir_non_object_multipart_body_needs_no_some_test() {
  let requirements =
    client_requirements(
      "  /upload:
    post:
      operationId: upload
      requestBody:
        required: true
        content:
          multipart/form-data:
            schema: { type: string }
      responses:
        '204':
          description: ok
",
    )
  requirements.needs_some_ctor |> should.be_false()
}

pub fn client_ir_json_body_with_optional_array_needs_no_some_test() {
  let requirements =
    client_requirements(
      "  /upload:
    post:
      operationId: upload
      requestBody:
        required: true
        content:
          application/json:
            schema:
              type: object
              properties:
                tags: { type: array, items: { type: string } }
      responses:
        '204':
          description: ok
",
    )
  requirements.needs_some_ctor |> should.be_false()
}

pub fn client_ir_optional_multipart_array_field_needs_none_with_servers_test() {
  // With a server on every operation, only the multipart field needs `None`.
  let requirements =
    make_ctx_from_yaml(
      "openapi: 3.0.3\ninfo:\n  title: T\n  version: 1.0.0\nservers:\n  - url: https://example.com\npaths:\n"
        <> multipart_upload(
        "[]",
        "                tags: { type: array, items: { type: string } }\n",
      ),
      False,
    )
    |> client_ir.analyze
  requirements.needs_none_ctor |> should.be_true()
}

fn generated(yaml_paths: String, file: String, server: Bool) -> String {
  let ctx = make_ctx_from_yaml(spec_with_paths(yaml_paths), False)
  let files = case server {
    True -> server_gen.generate(ctx)
    False -> client_gen.generate(ctx)
  }
  let assert Ok(found) = list.find(files, fn(f) { f.path == file })
  found.content
}

pub fn client_multipart_binary_part_has_a_filename_and_octet_stream_type_test() {
  let content =
    generated(
      multipart_upload(
        "[file, label]",
        "                file: { type: string, format: binary }\n                label: { type: string }\n",
      ),
      "client.gleam",
      False,
    )
  string.contains(
    content,
    "name=\\\"file\\\"; filename=\\\"file\\\"\\r\\nContent-Type: application/octet-stream",
  )
  |> should.be_true()
  string.contains(content, "name=\\\"label\\\"\\r\\n\\r\\n")
  |> should.be_true()
}

pub fn router_multipart_array_fields_are_not_trimmed_test() {
  // Multipart parts carry their values verbatim, unlike form fields.
  let content =
    generated(
      multipart_upload(
        "[tags]",
        "                tags: { type: array, items: { type: string } }\n                counts: { type: array, items: { type: integer } }\n",
      ),
      "router.gleam",
      True,
    )
  string.contains(content, "Ok(vs) -> { let body_tags = vs ")
  |> should.be_true()
  string.contains(content, "case int.parse(item) { Ok(n) -> n _ -> 0 }")
  |> should.be_true()
}

pub fn router_optional_bool_array_header_trims_items_test() {
  let content =
    generated(
      "  /h:
    get:
      operationId: getH
      parameters:
        - name: X-Picks
          in: header
          schema: { type: array, items: { type: boolean } }
      responses:
        '204':
          description: ok
",
      "router.gleam",
      True,
    )
  string.contains(content, "let v = string.trim(item)")
  |> should.be_true()
}

pub fn router_deep_object_without_required_properties_is_not_checked_test() {
  let content =
    generated(
      "  /d:
    get:
      operationId: getD
      parameters:
        - name: filter
          in: query
          style: deepObject
          explode: true
          schema:
            type: object
            properties:
              a: { type: string }
      responses:
        '204':
          description: ok
",
      "router.gleam",
      True,
    )
  string.contains(content, "filter__deep") |> should.be_false()
}

pub fn router_binds_only_the_checked_optional_param_to_its_checked_var_test() {
  let assert Ok(yaml) = simplifile.read("test/fixtures/server_enum_params.yaml")
  let ctx = make_ctx_from_yaml(yaml, False)
  let assert Ok(router) =
    list.find(server_gen.generate(ctx), fn(f) { f.path == "router.gleam" })
  string.contains(router.content, "x_kinds: x_kinds_raw_parsed_list,")
  |> should.be_true()
  string.contains(
    router.content,
    "x_maybe_kinds: x_maybe_kinds__header_checked,",
  )
  |> should.be_true()
}
