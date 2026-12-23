//// Generates the modules for small specs and checks lines of the output.
//// Each spec exercises one shape, so the expected line can only come from
//// the branch of the generator that handles it.

import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import oaspec
import oaspec/config
import oaspec/internal/codegen/context
import oaspec/internal/generate

fn generated(yaml: String, path: String) -> String {
  generated_for(yaml, config.Both, path)
}

fn generated_for(
  yaml: String,
  mode: config.GenerateMode,
  path: String,
) -> String {
  let assert Ok(spec) = oaspec.parse_string(yaml)
  let cfg =
    config.Config(
      input: "test.yaml",
      output_server: "./unused/api",
      output_client: "./unused/api",
      package: "api",
      mode:,
      validate: False,
      include: config.Include(tags: [], paths: []),
      handler_layout: config.SingleFile,
    )
  let assert Ok(summary) = generate.generate(spec, cfg)
  let assert Ok(file) =
    list.find(summary.files, fn(f: context.GeneratedFile) { f.path == path })
  file.content
}

fn spec(paths: String, components: String) -> String {
  "openapi: 3.0.3\ninfo:\n  title: T\n  version: 1.0.0\npaths:\n"
  <> paths
  <> components
}

const no_paths = "  {}\n"

// Client ---------------------------------------------------------------------

const query_and_header_parameters =
  "  /deep:
    get:
      operationId: getDeep
      parameters:
        - name: filter
          in: query
          style: deepObject
          explode: true
          required: true
          schema:
            type: object
            properties:
              range:
                type: object
                properties:
                  low: { type: integer }
      responses:
        '204':
          description: ok
  /hdr:
    get:
      operationId: getHdr
      parameters:
        - name: X-Trace
          in: header
          required: true
          schema: { type: string }
      responses:
        '204':
          description: ok
  /arr:
    get:
      operationId: getArr
      parameters:
        - name: items
          in: query
          required: true
          schema:
            type: array
            items:
              type: object
              properties:
                a: { type: string }
      responses:
        '204':
          description: ok
"

pub fn client_unwraps_an_inner_field_of_a_nested_deep_object_test() {
  generated_for(
    spec(query_and_header_parameters, ""),
    config.Client,
    "client.gleam",
  )
  |> string.contains(
    "Some(v_inner) -> [#(\"filter[range][low]\", int.to_string(v_inner))",
  )
  |> should.be_true()
}

pub fn client_restores_the_order_of_header_parameters_test() {
  generated_for(
    spec(query_and_header_parameters, ""),
    config.Client,
    "client.gleam",
  )
  |> string.contains("let headers = list.reverse(headers)")
  |> should.be_true()
}

pub fn client_sends_an_array_of_objects_as_json_test() {
  generated_for(
    spec(query_and_header_parameters, ""),
    config.Client,
    "client.gleam",
  )
  |> string.contains(
    "#(\"items\", json.to_string(json.array(items, encode.encode_get_arr_param_items_item_json)))",
  )
  |> should.be_true()
}

const nested_form_body =
  "  /form:
    post:
      operationId: postForm
      requestBody:
        required: true
        content:
          application/x-www-form-urlencoded:
            schema:
              type: object
              required: [kind, meta]
              properties:
                kind: { type: string, enum: [fixed] }
                meta:
                  type: object
                  required: [mode, sub]
                  properties:
                    mode: { type: string, enum: [only] }
                    sub:
                      type: object
                      required: [x, list]
                      properties:
                        x: { type: string }
                        list:
                          type: array
                          items: { type: string }
      responses:
        '204':
          description: ok
"

pub fn client_writes_constant_and_nested_form_fields_test() {
  let client = generated(spec(nested_form_body, ""), "client.gleam")
  // Single-value enums are sent as literals, at the top level and inside
  // a nested object.
  string.contains(
    client,
    "let form_parts = [\"kind=\" <> uri.percent_encode(\"fixed\"), ..form_parts]",
  )
  |> should.be_true()
  string.contains(
    client,
    "let form_parts = [\"meta[mode]=\" <> uri.percent_encode(\"only\"), ..form_parts]",
  )
  |> should.be_true()
  // An object inside an object is written field by field, and an array
  // inside it item by item.
  string.contains(
    client,
    "let form_parts = [\"meta[sub][x]=\" <> uri.percent_encode(body.meta.sub.x), ..form_parts]",
  )
  |> should.be_true()
  string.contains(
    client,
    "let form_parts = list.fold(body.meta.sub.list, form_parts, fn(acc, item) {",
  )
  |> should.be_true()
}

// Decoders and encoders ------------------------------------------------------

pub fn decoder_of_a_closed_object_imports_dict_test() {
  // `additionalProperties: false` checks for unknown keys with a Dict.
  generated(
    spec(
      no_paths,
      "components:
  schemas:
    Closed:
      type: object
      required: [a]
      additionalProperties: false
      properties:
        a: { type: string }
",
    ),
    "decode.gleam",
  )
  |> string.contains("import gleam/dict\n")
  |> should.be_true()
}

pub fn decoder_of_an_inline_response_one_of_imports_list_and_result_test() {
  let decode =
    generated(
      spec(
        "  /x:
    get:
      operationId: getX
      responses:
        '200':
          description: ok
          content:
            application/json:
              schema:
                oneOf:
                  - type: string
                  - type: integer
",
        "",
      ),
      "decode.gleam",
    )
  string.contains(decode, "import gleam/list\n") |> should.be_true()
  string.contains(decode, "import gleam/result\n") |> should.be_true()
}

pub fn encoder_of_an_open_object_imports_dict_test() {
  generated(
    spec(
      no_paths,
      "components:
  schemas:
    Open:
      type: object
      additionalProperties: true
      properties:
        a: { type: string }
",
    ),
    "encode.gleam",
  )
  |> string.contains("import gleam/dict\n")
  |> should.be_true()
}

pub fn encoder_of_a_fully_required_object_does_not_import_option_test() {
  generated(
    spec(
      no_paths,
      "components:
  schemas:
    Point:
      type: object
      required: [x, y]
      properties:
        x: { type: integer }
        y: { type: integer }
",
    ),
    "encode.gleam",
  )
  |> string.contains("import gleam/option")
  |> should.be_false()
}

// Guards and server ---------------------------------------------------------

const numeric_guard_schemas =
  "components:
  schemas:
    Top:
      type: number
      exclusiveMaximum: 10
    MaybeLimit:
      type: [number, 'null']
      minimum: 1
    Rec:
      type: object
      required: [i, n, alias]
      properties:
        i: { type: integer, maximum: 9 }
        n: { type: number, maximum: 9.5 }
        alias: { $ref: '#/components/schemas/MaybeLimit' }
        opt: { $ref: '#/components/schemas/MaybeLimit' }
"

fn guards_31(components: String) -> String {
  let yaml =
    "openapi: 3.1.0\ninfo:\n  title: T\n  version: 1.0.0\npaths: {}\n"
    <> components
  generated_for(yaml, config.Server, "guards.gleam")
}

pub fn guards_check_a_one_sided_numeric_bound_test() {
  let guards = guards_31(numeric_guard_schemas)
  // A bound on one side is enough for a range or exclusive-range check,
  // on a top-level schema and on integer and number fields.
  string.contains(guards, "pub fn validate_top_root_exclusive_range(")
  |> should.be_true()
  string.contains(guards, "pub fn validate_rec_i_range(value: Int)")
  |> should.be_true()
  string.contains(guards, "pub fn validate_rec_n_range(value: Float)")
  |> should.be_true()
  // The composite validators call them.
  string.contains(
    guards,
    "  let errors = case validate_top_root_exclusive_range(value) {",
  )
  |> should.be_true()
  string.contains(guards, "  let errors = case validate_rec_i_range(value.i) {")
  |> should.be_true()
  string.contains(guards, "  let errors = case validate_rec_n_range(value.n) {")
  |> should.be_true()
}

pub fn guards_unwrap_a_nullable_schema_test() {
  let guards = guards_31(numeric_guard_schemas)
  string.contains(
    guards,
    "pub fn validate_maybe_limit(value: Option(Float)) -> Result(Option(Float), List(ValidationFailure)) {",
  )
  |> should.be_true()
  string.contains(
    guards,
    "    option.Some(v) -> case validate_maybe_limit_root_range(v) {",
  )
  |> should.be_true()
  string.contains(
    guards,
    "  let errors = case value.alias {\n    option.Some(option.Some(v)) -> case validate_rec_alias_range(v) {",
  )
  |> should.be_true()
}

pub fn guards_of_a_multiple_of_number_import_float_test() {
  let guards =
    guards_31(
      "components:
  schemas:
    Step:
      type: number
      multipleOf: 0.5
",
    )
  string.contains(guards, "import gleam/float\n") |> should.be_true()
  // Nothing here checks a string length.
  string.contains(guards, "import gleam/string\n") |> should.be_false()
}

pub fn router_of_a_boolean_array_path_parameter_imports_list_test() {
  generated_for(
    spec(
      "  /p/{flags}:
    get:
      operationId: getFlags
      parameters:
        - name: flags
          in: path
          required: true
          schema: { type: array, items: { type: boolean } }
      responses:
        '204':
          description: ok
",
      "",
    ),
    config.Server,
    "router.gleam",
  )
  |> string.contains("import gleam/list\n")
  |> should.be_true()
}

pub fn router_answers_schemaless_and_multi_content_responses_test() {
  let router =
    generated_for(
      spec(
        "  /none:
    get:
      operationId: getNone
      responses:
        '200':
          description: ok
          content:
            application/json: {}
  /multi:
    get:
      operationId: getMulti
      responses:
        '200':
          description: ok
          content:
            application/json: { schema: { type: string } }
            text/plain: { schema: { type: string } }
",
        "",
      ),
      config.Server,
      "router.gleam",
    )
  // A media type without a schema carries no data; several media types
  // carry the body as a String.
  string.contains(
    router,
    "response_types.GetNoneResponseOk -> ServerResponse(status: 200, body: EmptyBody, headers: [])",
  )
  |> should.be_true()
  string.contains(
    router,
    "response_types.GetMultiResponseOk(data) -> ServerResponse(status: 200, body: TextBody(data), headers: [#(\"content-type\", \"application/json\")])",
  )
  |> should.be_true()
}

/// A form body whose field `f` nests `depth` objects around a string.
fn nested_form_spec(depth: Int) -> String {
  let field =
    int.range(from: 0, to: depth, with: "{ type: string }", run: fn(inner, _) {
      "{ type: object, required: [c], properties: { c: " <> inner <> " } }"
    })
  spec("  /f:
    post:
      operationId: postF
      requestBody:
        required: true
        content:
          application/x-www-form-urlencoded:
            schema:
              type: object
              required: [f]
              properties:
                f: " <> field <> "
      responses:
        '204':
          description: ok
", "")
}

fn server_generation(yaml: String) -> Result(Nil, Nil) {
  let assert Ok(spec) = oaspec.parse_string(yaml)
  let cfg =
    config.Config(
      input: "test.yaml",
      output_server: "./unused/api",
      output_client: "./unused/api",
      package: "api",
      mode: config.Server,
      validate: False,
      include: config.Include(tags: [], paths: []),
      handler_layout: config.SingleFile,
    )
  case generate.generate(spec, cfg) {
    Ok(_) -> Ok(Nil)
    Error(_) -> Error(Nil)
  }
}

pub fn server_reads_form_objects_nested_five_deep_but_not_six_test() {
  server_generation(nested_form_spec(5)) |> should.equal(Ok(Nil))
  server_generation(nested_form_spec(6)) |> should.equal(Error(Nil))
  generated_for(nested_form_spec(5), config.Server, "router.gleam")
  |> string.contains("\"f[c][c][c][c][c]\"")
  |> should.be_true()
}

pub fn client_accepts_a_form_array_of_one_of_items_test() {
  generated_for(
    spec(
      "  /f:
    post:
      operationId: postF
      requestBody:
        required: true
        content:
          application/x-www-form-urlencoded:
            schema:
              type: object
              required: [files]
              properties:
                files:
                  type: array
                  items:
                    oneOf:
                      - type: string
                      - type: integer
      responses:
        '204':
          description: ok
",
      "",
    ),
    config.Client,
    "client.gleam",
  )
  |> string.contains("pub fn post_f(")
  |> should.be_true()
}

// Schemas ---------------------------------------------------------------------

const alias_and_enum_parameter =
  "  /x:
    get:
      operationId: getX
      parameters:
        - name: color
          in: query
          required: true
          schema: { $ref: '#/components/schemas/Color' }
      responses:
        '204':
          description: ok
components:
  schemas:
    Color: { type: string, enum: [red, blue] }
    Pet:
      type: object
      properties:
        name: { type: string }
    PetAlias:
      $ref: '#/components/schemas/Pet'
"

pub fn types_keep_a_component_that_is_a_ref_test() {
  generated(spec(alias_and_enum_parameter, ""), "types.gleam")
  |> string.contains("pub type PetAlias = Pet")
  |> should.be_true()
}

pub fn client_writes_a_ref_string_enum_parameter_with_its_encoder_test() {
  generated_for(
    spec(alias_and_enum_parameter, ""),
    config.Client,
    "client.gleam",
  )
  |> string.contains(
    "let query = [#(\"color\", encode.encode_color_to_string(color)), ..query]",
  )
  |> should.be_true()
}

pub fn decoder_of_plain_objects_needs_no_one_of_runtime_test() {
  // gleam/result is only for counting the matches of a oneOf without a
  // discriminator, and gleam/dict only for additionalProperties. A schema
  // whose allOf includes itself has neither.
  let decode =
    generated(
      spec(
        no_paths,
        "components:
  schemas:
    Node:
      allOf:
        - $ref: '#/components/schemas/Node'
        - type: object
          properties:
            a: { type: string }
",
      ),
      "decode.gleam",
    )
  string.contains(decode, "import gleam/result\n") |> should.be_false()
  string.contains(decode, "import gleam/dict\n") |> should.be_false()
}

pub fn multi_type_number_with_only_exclusive_minimum_is_rejected_test() {
  // `type: [number, string]` becomes a oneOf only when no number-specific
  // keyword would be lost on the way.
  server_generation(
    "openapi: 3.1.0
info:
  title: T
  version: 1.0.0
paths: {}
components:
  schemas:
    Value:
      type: [number, string]
      exclusiveMinimum: 1
",
  )
  |> should.equal(Error(Nil))
}

pub fn client_sends_a_deep_object_array_of_objects_as_json_test() {
  generated_for(
    spec(
      "  /deep:
    get:
      operationId: getDeep
      parameters:
        - name: filter
          in: query
          style: deepObject
          explode: true
          required: true
          schema:
            type: object
            required: [tags]
            properties:
              tags:
                type: array
                items:
                  type: object
                  properties:
                    a: { type: string }
      responses:
        '204':
          description: ok
",
      "",
    ),
    config.Client,
    "client.gleam",
  )
  |> string.contains(
    "[#(\"filter[tags]\", json.to_string(json.array(v_inner, encode.encode_get_deep_param_filter_tags_item_json))), ..query]",
  )
  |> should.be_true()
}

pub fn object_encoder_has_no_comma_after_the_last_field_test() {
  generated(
    spec(
      no_paths,
      "components:
  schemas:
    Pair:
      type: object
      required: [a, b]
      properties:
        a: { type: string }
        b: { type: integer }
",
    ),
    "encode.gleam",
  )
  |> string.contains(
    "    #(\"a\", json.string(value.a)),\n    #(\"b\", json.int(value.b))\n  ])",
  )
  |> should.be_true()
}

const optional_constrained_fields =
  "components:
  schemas:
    Name: { type: string, minLength: 1 }
    Old: { type: string, minLength: 3, nullable: true }
    User:
      type: object
      properties:
        name: { $ref: '#/components/schemas/Name' }
        nick: { type: string, nullable: true, minLength: 2 }
        old: { $ref: '#/components/schemas/Old' }
"

pub fn guard_unwraps_an_optional_field_once_test() {
  // Only a `$ref` to a nullable schema gives a field of type
  // `Option(Option(_))`, which needs the constructor twice.
  let code =
    generated(spec(no_paths, optional_constrained_fields), "guards.gleam")
  [
    "option.Some(v) -> case validate_user_name_length(v) {",
    "option.Some(v) -> case validate_user_nick_length(v) {",
    "option.Some(option.Some(v)) -> case validate_user_old_length(v) {",
  ]
  |> list.filter(fn(line) { !string.contains(code, "    " <> line) })
  |> should.equal([])
}

pub fn guard_checks_the_property_count_of_the_dict_itself_test() {
  // `additional_properties` is a plain Dict, never an Option.
  generated(
    spec(
      no_paths,
      "components:
  schemas:
    Tags:
      type: object
      additionalProperties: { type: string }
      minProperties: 1
",
    ),
    "guards.gleam",
  )
  |> string.contains(
    "case validate_tags_root_properties(value.additional_properties) {",
  )
  |> should.be_true()
}

pub fn client_validates_a_body_whose_schema_is_an_alias_test() {
  let assert Ok(spec) =
    oaspec.parse_string(spec(
      "  /users:
    post:
      operationId: addUser
      requestBody:
        required: true
        content:
          application/json:
            schema: { $ref: '#/components/schemas/Alias' }
      responses:
        '204':
          description: ok
",
      "components:
  schemas:
    Alias: { $ref: '#/components/schemas/User' }
    User:
      type: object
      required: [name]
      properties:
        name: { type: string, minLength: 2 }
",
    ))
  let cfg =
    config.Config(
      input: "test.yaml",
      output_server: "./unused/api",
      output_client: "./unused/api",
      package: "api",
      mode: config.Client,
      validate: True,
      include: config.Include(tags: [], paths: []),
      handler_layout: config.SingleFile,
    )
  let assert Ok(summary) = generate.generate(spec, cfg)
  let assert Ok(client) =
    list.find(summary.files, fn(file) { file.path == "client.gleam" })
  string.contains(client.content, "guards.validate_alias(body)")
  |> should.be_true()
}

pub fn router_names_the_request_values_an_operation_reads_test() {
  // An argument no operation reads starts with an underscore.
  let signature = fn(location) {
    let code = generated(spec("  /items:
    get:
      operationId: listItems
      parameters:
        - { name: v, in: " <> location <> ", schema: { type: string } }
      responses:
        '204':
          description: ok
", ""), "router.gleam")
    [" query: Dict(", " headers: Dict(", " body: String"]
    |> list.filter(string.contains(code, _))
  }
  signature("query") |> should.equal([" query: Dict("])
  signature("header") |> should.equal([" headers: Dict("])
  signature("cookie") |> should.equal([" headers: Dict("])
}

pub fn router_trims_the_items_of_a_joined_boolean_array_test() {
  generated(
    spec(
      "  /items:
    get:
      operationId: listItems
      parameters:
        - name: flags
          in: query
          explode: false
          schema: { type: array, items: { type: boolean } }
      responses:
        '204':
          description: ok
",
      "",
    ),
    "router.gleam",
  )
  |> string.contains(
    "list.map(fn(item) { let v = string.trim(item) case string.lowercase(v) { \"true\" -> True _ -> False } })",
  )
  |> should.be_true()
}

pub fn union_that_lists_the_allof_itself_adds_no_field_test() {
  // How documents write inheritance: the parent is a union of its children.
  let schemas =
    "components:
  schemas:
    Animal:
      oneOf:
        - $ref: '#/components/schemas/Cat'
        - $ref: '#/components/schemas/Dog'
    Cat:
      allOf:
        - $ref: '#/components/schemas/Animal'
        - type: object
          required: [lives]
          properties:
            lives: { type: integer }
    Kitten:
      allOf:
        - $ref: '#/components/schemas/Cat'
        - type: object
          required: [weeks]
          properties:
            weeks: { type: integer }
    Dog:
      type: object
      required: [name]
      properties:
        name: { type: string }
    Owned:
      allOf:
        - $ref: '#/components/schemas/Animal'
        - $ref: '#/components/schemas/Animal'
        - type: object
          required: [owner]
          properties:
            owner: { type: string }
"
  let types = generated(spec(no_paths, schemas), "types.gleam")
  [
    "  Cat(lives: Int)",
    "  Kitten(lives: Int, weeks: Int)",
    "  Owned(owner: String, animal: Animal)",
  ]
  |> list.filter(fn(line) { !string.contains(types, line) })
  |> should.equal([])
}

pub fn union_fields_have_names_of_their_own_test() {
  // A property keeps its name, and a component called like an imported
  // module gets an underscore.
  generated(
    spec(
      no_paths,
      "components:
  schemas:
    Option:
      oneOf:
        - $ref: '#/components/schemas/Item'
    Item:
      type: object
      properties:
        name: { type: string }
    Choice:
      allOf:
        - type: object
          required: [one_of]
          properties:
            one_of: { type: string }
        - oneOf:
            - $ref: '#/components/schemas/Item'
        - oneOf:
            - $ref: '#/components/schemas/Item'
        - $ref: '#/components/schemas/Option'
",
    ),
    "types.gleam",
  )
  |> string.contains(
    "  Choice(one_of: String, one_of_2: ChoicePart1, one_of_3: ChoicePart2, option_: Option)",
  )
  |> should.be_true()
}

pub fn closed_allof_accepts_the_keys_of_its_union_test() {
  generated(
    spec(
      no_paths,
      "components:
  schemas:
    Closed:
      allOf:
        - type: object
          required: [id]
          additionalProperties: false
          properties:
            id: { type: string }
        - oneOf:
            - type: object
              properties:
                id: { type: string }
                size: { type: integer }
            - type: object
              properties:
                color: { type: string }
",
    ),
    "decode.gleam",
  )
  |> string.contains(
    "let extra_props = dict.drop(all_props, [\"id\", \"color\", \"size\"])",
  )
  |> should.be_true()
}

pub fn repeated_keys_are_dropped_only_when_two_parts_can_have_them_test() {
  let object = fn(property, rest) {
    "{type: object, properties: {"
    <> property
    <> ": {type: string}}"
    <> rest
    <> "}"
  }
  let open = ", additionalProperties: true"
  let drops_repeated_keys = fn(members: List(String)) {
    generated(
      spec(
        no_paths,
        "components:\n  schemas:\n    Main: {allOf: ["
          <> string.join(members, ", ")
          <> "]}\n",
      ),
      "encode.gleam",
    )
    |> string.contains("|> dict.from_list |> dict.to_list")
  }
  let one_of = fn(variant) { "{oneOf: [" <> variant <> "]}" }
  let any_of = fn(left, right) { "{anyOf: [" <> left <> ", " <> right <> "]}" }
  let base = object("a", "")
  [
    [base, one_of(object("b", ""))],
    [base, one_of(object("a", ""))],
    // The keys of the allOf that an open variant copies are filtered out.
    [base, one_of(object("b", open))],
    [object("a", open), one_of(object("b", ""))],
    [object("a", open), one_of(object("b", open))],
    [base, one_of(object("b", "")), one_of(object("c", ""))],
    [base, one_of(object("b", "")), one_of(object("b", ""))],
    [base, one_of(object("b", open)), one_of(object("c", ""))],
    [base, one_of(object("b", "")), one_of(object("c", open))],
    [base, any_of(object("b", ""), object("c", ""))],
    [base, any_of(object("b", ""), object("b", ""))],
  ]
  |> list.map(drops_repeated_keys)
  |> should.equal([
    False, True, False, False, True, False, True, True, True, False, True,
  ])
}

pub fn union_with_a_variant_that_wraps_a_scalar_keeps_its_field_test() {
  generated(
    spec(
      no_paths,
      "components:
  schemas:
    Named:
      allOf: [{ type: string }]
    Main:
      allOf:
        - type: object
          required: [id]
          properties:
            id: { type: string }
        - oneOf:
            - $ref: '#/components/schemas/Named'
",
    ),
    "types.gleam",
  )
  |> string.contains("  Main(id: String, one_of: MainPart1)")
  |> should.be_true()
}
