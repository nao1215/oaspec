//// Every generated module should import exactly the modules and names it
//// uses: a missing import does not compile, and an unused one fails a
//// project built with `--warnings-as-errors`. The generator decides on the
//// imports apart from emitting the code, so the two can drift apart.
////
//// Checked for every `test/fixtures/*.yaml` that oaspec generates code for,
//// and for small documents with a single parameter, body, response or
//// component each. In a large document another operation often needs the
//// same import and hides a wrong decision; in these it cannot.
////
//// `test/generated_import_gaps.txt` lists the documents whose generated code
//// imports too much or too little today. The test compares the whole list, so
//// a new gap fails it, and so does a fixed one until its line is removed.

import gleam/list
import gleam/option.{None, Some}
import gleam/regexp
import gleam/result
import gleam/string
import oaspec
import oaspec/config
import oaspec/internal/generate
import simplifile

const fixture_dir = "test/fixtures"

const gaps_path = "test/generated_import_gaps.txt"

/// Names a generated module can refer to other modules by.
const module_names = [
  "bit_array", "decode", "dict", "dyn_decode", "dynamic", "encode", "float",
  "guards", "handlers", "handlers_generated", "http", "int", "json", "list",
  "option", "regexp", "request_types", "response_types", "result", "string",
  "transport", "types", "uri",
]

/// Names a generated module can import unqualified.
const unqualified_names = ["Dict", "Dynamic", "None", "Option", "Some"]

/// Modules a generated file imports whether it uses them or not.
const always_imported = [
  #("client.gleam", ["decode", "request_types", "response_types", "result"]),
  #("handlers.gleam", ["request_types", "response_types"]),
  #("handlers_generated.gleam", ["handlers", "request_types", "response_types"]),
  #("router.gleam", ["handlers_generated", "response_types"]),
  #("decode.gleam", ["decode", "json"]),
  #("encode.gleam", ["json"]),
]

type Import {
  Import(module: String, names: List(String))
}

/// The files generated for a server and a client, or for the client alone
/// when only that supports the document.
fn generate_files(text: String) -> Result(List(#(String, String)), Nil) {
  use spec <- result.try(oaspec.parse_string(text) |> result.replace_error(Nil))
  use mode <- first_ok([config.Both, config.Client])
  let cfg =
    config.Config(
      input: "spec.yaml",
      output_server: "./out/api",
      output_client: "./out/api_client",
      package: "api",
      mode:,
      validate: True,
      include: config.Include(tags: [], paths: []),
      handler_layout: config.SingleFile,
    )
  generate.generate(spec, cfg)
  |> result.replace_error(Nil)
  |> result.map(fn(summary) {
    list.map(summary.files, fn(file) { #(file.path, file.content) })
  })
}

fn first_ok(items: List(a), try: fn(a) -> Result(b, Nil)) -> Result(b, Nil) {
  case items {
    [] -> Error(Nil)
    [item, ..rest] -> result.lazy_or(try(item), fn() { first_ok(rest, try) })
  }
}

/// The source with string literals emptied and comments removed.
fn code_only(source: String) -> String {
  let assert Ok(literal_or_comment) =
    regexp.from_string("\"(?:[^\"\\\\]|\\\\.)*+\"|//[^\n]*")
  regexp.replace(each: literal_or_comment, in: source, with: "\"\"")
}

fn parse_import(line: String) -> Import {
  let #(line, alias) = case string.split_once(line, " as ") {
    Ok(#(line, alias)) -> #(line, Some(string.trim(alias)))
    Error(Nil) -> #(line, None)
  }
  let #(path, names) = case string.split_once(line, ".{") {
    Ok(#(path, names)) -> #(
      path,
      string.replace(names, "}", "")
        |> string.replace("type ", "")
        |> string.split(",")
        |> list.map(string.trim),
    )
    Error(Nil) -> #(line, [])
  }
  let assert Ok(last) = list.last(string.split(string.trim(path), "/"))
  Import(module: option.unwrap(alias, last), names:)
}

/// Names from `candidates` that `code` contains before `suffix`, not as part
/// of a longer name and not as a field of something else.
fn used(
  candidates: List(String),
  code: String,
  suffix: String,
) -> List(String) {
  let assert Ok(name) =
    regexp.from_string(
      "(?<![A-Za-z0-9_.])(" <> string.join(candidates, "|") <> ")" <> suffix,
    )
  regexp.scan(name, code)
  |> list.flat_map(fn(match) { option.values(match.submatches) })
  |> list.unique
}

/// What is wrong with the imports of one generated module.
fn import_problems(source: String) -> List(String) {
  let #(import_lines, body) =
    code_only(source)
    |> string.split("\n")
    |> list.partition(string.starts_with(_, "import "))
  let body = string.join(body, "\n")
  let imports =
    list.map(import_lines, fn(line) { parse_import(string.drop_start(line, 7)) })
  let imported_modules = list.map(imports, fn(entry) { entry.module })
  let imported_names = list.flat_map(imports, fn(entry) { entry.names })
  let used_modules = used(module_names, body, "\\.[A-Za-z]")
  let used_names = used(unqualified_names, body, "(?![A-Za-z0-9_])")
  let without = fn(items, others) {
    list.filter(items, fn(item) { !list.contains(others, item) })
  }
  let unused_modules =
    list.filter(imports, fn(entry) {
      !list.contains(used_modules, entry.module)
      && without(entry.names, used_names) == entry.names
    })
    |> list.map(fn(entry) { entry.module })
  list.flatten([
    list.map(without(used_modules, imported_modules), string.append(
      "missing module ",
      _,
    )),
    list.map(without(used_names, imported_names), string.append(
      "missing name ",
      _,
    )),
    list.map(unused_modules, string.append("unused module ", _)),
    list.map(without(imported_names, used_names), string.append(
      "unused name ",
      _,
    )),
    list.map(without(imported_modules, module_names), string.append(
      "unknown module ",
      _,
    )),
  ])
}

/// One line for a document whose generated code has a wrong import list.
fn gap(label: String, text: String) -> Result(List(String), Nil) {
  use files <- result.map(generate_files(text))
  let problems =
    list.flat_map(files, fn(file) {
      let #(path, content) = file
      let ignored =
        list.key_find(always_imported, path)
        |> result.unwrap([])
        |> list.map(string.append("unused module ", _))
      import_problems(content)
      |> list.filter(fn(problem) { !list.contains(ignored, problem) })
      |> list.map(fn(problem) { path <> " " <> problem })
    })
    |> list.unique
    |> list.sort(string.compare)
  case problems {
    [] -> []
    _ -> [label <> ": " <> string.join(problems, ", ")]
  }
}

pub fn generated_modules_import_what_they_use_test() {
  let checked = fn(documents: List(#(String, String))) {
    list.filter_map(documents, fn(entry) { gap(entry.0, entry.1) })
  }
  let fixtures = checked(fixture_documents())
  let small = checked(small_documents())
  // A rejected document generates nothing. The minimums keep the test from
  // passing when few are left.
  assert list.length(fixtures) >= 50
  assert list.length(small) >= 400
  let assert Ok(recorded) = simplifile.read(gaps_path)
  assert list.flatten(list.append(fixtures, small))
    == string.split(string.trim_end(recorded), "\n")
}

fn fixture_documents() -> List(#(String, String)) {
  let assert Ok(names) = simplifile.read_directory(fixture_dir)
  names
  |> list.filter(string.ends_with(_, ".yaml"))
  |> list.sort(string.compare)
  |> list.map(fn(name) {
    let assert Ok(text) = simplifile.read(fixture_dir <> "/" <> name)
    #(name, text)
  })
}

// Small documents ------------------------------------------------------------

/// A label for the gaps file and the YAML it stands for.
type Labelled =
  #(String, String)

fn small_documents() -> List(Labelled) {
  list.flatten([
    parameter_documents(),
    body_documents(),
    response_documents(),
    component_documents(),
  ])
}

const ok_response = "{\"200\": {description: ok}}"

/// Schemas the small documents refer to by `$ref`. Each document lists only
/// the ones it uses, since an unused one can need an import of its own.
const named_schemas = [
  #("Color", "{type: string, enum: [red, blue]}"),
  #("Count", "{type: integer}"),
  #("Ratio", "{type: number}"),
  #("Flag", "{type: boolean}"),
  #("Counts", "{type: array, items: {type: integer}}"),
  #("Pet", "{type: object, required: [id], properties: {id: {type: string}}}"),
  #(
    "Limited",
    "{type: object, required: [id], properties: {id: {type: string, minLength: 1}}}",
  ),
]

fn ref(name: String) -> String {
  "{$ref: \"#/components/schemas/" <> name <> "\"}"
}

fn document(paths: String, components: String) -> String {
  let named =
    named_schemas
    |> list.filter(fn(entry) {
      string.contains(paths <> components, "schemas/" <> entry.0 <> "\"")
    })
    |> list.map(fn(entry) { "    " <> entry.0 <> ": " <> entry.1 <> "\n" })
    |> string.concat
  "openapi: 3.0.3\ninfo: {title: t, version: \"1\"}\npaths:\n"
  <> paths
  <> case named <> components {
    "" -> ""
    schemas -> "components:\n  schemas:\n" <> schemas
  }
}

/// A path with one operation. `fields` are the ones besides `operationId`,
/// and `responses` defaults to an empty 200.
fn operation(path: String, method: String, fields: String) -> String {
  let responses = case string.contains(fields, "responses: ") {
    True -> ""
    False -> ", responses: " <> ok_response
  }
  "  " <> path <> ": {" <> method <> ": {" <> fields <> responses <> "}}\n"
}

fn with_parameter(fields: String, schema: String) -> String {
  document(
    operation(
      case string.contains(fields, "in: path") {
        True -> "/r/{v}"
        False -> "/r"
      },
      "get",
      "parameters: [{name: v, " <> fields <> ", schema: " <> schema <> "}]",
    ),
    "",
  )
}

fn body(content: String, required: String) -> String {
  "requestBody: {" <> required <> "content: {" <> content <> "}}"
}

fn with_body(content: String, required: String) -> String {
  document(operation("/r", "post", body(content, required)), "")
}

fn with_response(fields: String) -> String {
  document(
    operation(
      "/r",
      "get",
      "responses: {\"200\": {description: ok, " <> fields <> "}}",
    ),
    "",
  )
}

/// Every combination of an entry of each list, with the labels joined.
fn each2(
  xs: List(Labelled),
  ys: List(Labelled),
  make: fn(String, String) -> String,
) -> List(Labelled) {
  use x <- list.flat_map(xs)
  use y <- list.map(ys)
  #(string.trim(x.0 <> " " <> y.0), make(x.1, y.1))
}

/// Entries whose label is the YAML itself.
fn same(texts: List(String)) -> List(Labelled) {
  list.map(texts, fn(text) { #(text, text) })
}

fn value_schemas() -> List(Labelled) {
  let scalars = [
    #("string", "{type: string}"),
    #("integer", "{type: integer}"),
    #("number", "{type: number}"),
    #("boolean", "{type: boolean}"),
    #("Color", ref("Color")),
    #("Count", ref("Count")),
    #("Ratio", ref("Ratio")),
    #("Flag", ref("Flag")),
  ]
  list.append(
    scalars,
    list.map(scalars, fn(items) {
      #("[" <> items.0 <> "]", "{type: array, items: " <> items.1 <> "}")
    }),
  )
}

fn object_schemas() -> List(Labelled) {
  let with_field =
    list.map(value_schemas(), fn(field) {
      #(
        "{f: " <> field.0 <> "}",
        "{type: object, required: [f], properties: {f: " <> field.1 <> "}}",
      )
    })
  let additional =
    list.map(
      same(["true", "false", "{type: integer}", "{type: string}"]),
      fn(additional) {
        #(
          "{f: string, ..: " <> additional.0 <> "}",
          "{type: object, required: [f], properties: {f: {type: string}}, additionalProperties: "
            <> additional.1
            <> "}",
        )
      },
    )
  list.flatten([
    with_field,
    additional,
    [
      #("{f?: string}", "{type: object, properties: {f: {type: string}}}"),
      #("{f?: integer}", "{type: object, properties: {f: {type: integer}}}"),
      #(
        "{o: {f: integer}}",
        "{type: object, required: [o], properties: {o: {type: object, required: [f], properties: {f: {type: integer}}}}}",
      ),
      #(
        "{o?: {f?: number}}",
        "{type: object, properties: {o: {type: object, properties: {f: {type: number}}}}}",
      ),
      #(
        "{f: string | Pet}",
        "{type: object, required: [f], properties: {f: {oneOf: [{type: string}, "
          <> ref("Pet")
          <> "]}}}",
      ),
      #("Pet", ref("Pet")),
      #("Limited", ref("Limited")),
    ],
  ])
}

const parameter_requirements = [
  #("required", "required: true, "),
  #("optional", ""),
]

const body_requirements = parameter_requirements

fn parameter_documents() -> List(Labelled) {
  let parameter = fn(fields, schema) { with_parameter(fields, schema) }
  let plain =
    parameter_requirements
    |> each2(
      [
        #("query", "in: query"),
        #("header", "in: header"),
        #("cookie", "in: cookie"),
      ],
      string.append,
    )
    |> each2([#("Counts", ref("Counts")), ..value_schemas()], parameter)
  let joined =
    each2(
      [#("joined query", "in: query, explode: false")],
      list.filter(value_schemas(), fn(schema) {
        string.starts_with(schema.0, "[")
      }),
      parameter,
    )
  let path =
    each2([#("path", "in: path, required: true")], value_schemas(), parameter)
  let deep_object =
    parameter_requirements
    |> each2([#("deepObject", "in: query, style: deepObject")], string.append)
    |> each2(object_schemas(), parameter)
  list.flatten([plain, joined, path, deep_object])
}

fn media(name: String, schema: String) -> String {
  name <> ": {schema: " <> schema <> "}"
}

const opaque_types = [
  #("text", "text/plain"),
  #("xml", "application/xml"),
  #("text/xml", "text/xml"),
  #("octet-stream", "application/octet-stream"),
]

const form_types = [
  #("form", "application/x-www-form-urlencoded"),
  #("multipart", "multipart/form-data"),
]

const binary = "{type: string, format: binary}"

fn body_documents() -> List(Labelled) {
  let encoded_form = fn(content_type) {
    #(
      "form with a field sent as " <> content_type,
      "application/x-www-form-urlencoded: {schema: {type: object, required: [f], properties: {f: {type: string}}}, encoding: {f: {contentType: "
        <> content_type
        <> "}}}",
    )
  }
  let schemas = list.append(value_schemas(), object_schemas())
  let contents =
    list.flatten([
      each2([#("json", "application/json")], schemas, media),
      each2(
        [#("problem+json", "application/problem+json")],
        [#("Pet", ref("Pet")), #("integer", "{type: integer}")],
        media,
      ),
      each2(form_types, object_schemas(), media),
      each2(opaque_types, [#("string", "{type: string}")], media),
      each2(opaque_types, [#("binary", binary)], media),
      [
        encoded_form("application/json"),
        encoded_form("text/plain"),
        #(
          "json or text",
          media("application/json", ref("Pet"))
            <> ", "
            <> media("text/plain", "{type: string}"),
        ),
      ],
    ])
  // A binary body in one operation turns the router's `body` into a BitArray
  // for all of them.
  let beside_binary =
    list.map(
      [
        #("nothing", operation("/o", "get", "tags: []")),
        #(
          "a json body",
          operation(
            "/o",
            "post",
            body(media("application/json", ref("Pet")), ""),
          ),
        ),
      ],
      fn(other) {
        let upload = body(media("application/octet-stream", binary), "")
        #(
          "binary body beside " <> other.0,
          document(operation("/r", "post", upload) <> other.1, ""),
        )
      },
    )
  each2(
    [#("body", "")],
    each2(contents, body_requirements, with_body)
      |> list.append(beside_binary),
    string.append,
  )
}

fn response_documents() -> List(Labelled) {
  let content = fn(content) { with_response("content: {" <> content <> "}") }
  let schemas = list.append(value_schemas(), object_schemas())
  let bodies =
    list.flatten([
      each2([#("json", "application/json")], schemas, media),
      each2(
        [#("problem+json", "application/problem+json")],
        [#("Pet", ref("Pet")), #("integer", "{type: integer}")],
        media,
      ),
      each2(opaque_types, value_schemas(), media),
    ])
    |> list.map(fn(entry) { #(entry.0, content(entry.1)) })
  let headers =
    each2(
      [#("required header", "required: true, "), #("header", "")],
      value_schemas(),
      fn(required, schema) {
        with_response(
          "headers: {X-Rate: {" <> required <> "schema: " <> schema <> "}}",
        )
      },
    )
  let others = [
    #("json without a schema", content("application/json: {}")),
    #("octet-stream without a schema", content("application/octet-stream: {}")),
    #(
      "json or text",
      content(
        media("application/json", "{type: string}")
        <> ", "
        <> media("text/plain", "{type: string}"),
      ),
    ),
    #("empty", document(operation("/r", "get", "tags: []"), "")),
    #(
      "empty with a server",
      document(
        operation("/r", "get", "servers: [{url: \"https://a.example\"}]"),
        "",
      ),
    ),
  ]
  each2(
    [#("response", "")],
    list.flatten([bodies, headers, others]),
    string.append,
  )
}

fn component_documents() -> List(Labelled) {
  let limits =
    same([
      "{type: string, minLength: 1}",
      "{type: string, maxLength: 9}",
      "{type: string, pattern: \"^a\"}",
      "{type: string, enum: [a, b], minLength: 1}",
      "{type: integer, minimum: 1}",
      "{type: integer, multipleOf: 2}",
      "{type: number, maximum: 9}",
      "{type: number, multipleOf: 2}",
      "{type: array, items: {type: string}, minItems: 1}",
      "{type: array, items: {type: string}, maxItems: 9}",
      "{type: array, items: {type: string}, uniqueItems: true}",
      "{type: object, additionalProperties: {type: string}, minProperties: 1}",
      "{type: object, additionalProperties: {type: string}, maxProperties: 9}",
    ])
  let nullable =
    same([
      "{nullable: true, type: string}",
      "{nullable: true, type: string, minLength: 1}",
    ])
  let unions =
    [#("oneOf", "oneOf: ["), #("anyOf", "anyOf: ["), #("allOf", "allOf: [")]
    |> each2(
      [
        #("Pet, Limited", ref("Pet") <> ", " <> ref("Limited")),
        #("Pet", ref("Pet")),
        #("{f?: integer}", "{type: object, properties: {f: {type: integer}}}"),
      ],
      fn(kind, members) { "{" <> kind <> members <> "]}" },
    )
    |> list.append([
      #(
        "allOf {f: string}, oneOf Pet, Limited",
        "{allOf: [{type: object, required: [f], properties: {f: {type: string}}}, {oneOf: ["
          <> ref("Pet")
          <> ", "
          <> ref("Limited")
          <> "]}]}",
      ),
      #(
        "allOf {f?: string}, oneOf Pet",
        "{allOf: [{type: object, properties: {f: {type: string}}}, {oneOf: ["
          <> ref("Pet")
          <> "]}]}",
      ),
      #(
        "allOf {f: string}, anyOf Pet, Color holder",
        "{allOf: [{type: object, required: [f], properties: {f: {type: string}}}, {anyOf: ["
          <> ref("Pet")
          <> ", {type: object, required: [c], properties: {c: {type: string}}}]}]}",
      ),
      #(
        "allOf {f: string}, anyOf Pet, {id: string}",
        "{allOf: [{type: object, required: [f], properties: {f: {type: string}}}, {anyOf: ["
          <> ref("Pet")
          <> ", {type: object, required: [id], properties: {id: {type: string}}}]}]}",
      ),
      #(
        "allOf {f: string, ..: string}, oneOf Pet with discriminator",
        "{allOf: [{type: object, required: [f], properties: {f: {type: string}}, additionalProperties: {type: string}}, {discriminator: {propertyName: id}, oneOf: ["
          <> ref("Pet")
          <> "]}]}",
      ),
      #(
        "allOf {id: string}, oneOf Pet with discriminator",
        "{allOf: [{type: object, required: [id], properties: {id: {type: string}}}, {discriminator: {propertyName: id}, oneOf: ["
          <> ref("Pet")
          <> "]}]}",
      ),
      #(
        "allOf oneOf Pet, Limited alone",
        "{allOf: [{oneOf: [" <> ref("Pet") <> ", " <> ref("Limited") <> "]}]}",
      ),
      #(
        "allOf {f?: string}, anyOf required",
        "{allOf: [{type: object, properties: {f: {type: string}}}, {anyOf: [{required: [f]}]}]}",
      ),
    ])
  let leaves =
    list.flatten([
      limits,
      nullable,
      unions,
      value_schemas(),
      object_schemas(),
      [#("[Limited]", "{type: array, items: " <> ref("Limited") <> "}")],
    ])
  let fields =
    each2(
      [#("required field", "required: [f], "), #("optional field", "")],
      list.append(leaves, [#("constant", "{type: string, enum: [only]}")]),
      fn(required, leaf) {
        "{type: object, " <> required <> "properties: {f: " <> leaf <> "}}"
      },
    )
  each2([#("component", "")], list.append(leaves, fields), fn(_, schema) {
    document("  {}\n", "    Main: " <> schema <> "\n")
  })
}
