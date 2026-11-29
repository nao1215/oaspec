import gleam/dict
import gleam/http
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit
import gleeunit/should
import oaspec/config
import oaspec/internal/codegen/context
import oaspec/internal/codegen/import_analysis
import oaspec/internal/codegen/writer
import oaspec/internal/openapi/schema
import oaspec/openapi
import simplifile

pub fn main() {
  gleeunit.main()
}

// --- Writer Tests ---

fn test_config(mode: config.GenerateMode) -> config.Config {
  config.Config(
    input: "test.yaml",
    output_server: "./gen/api",
    output_client: "./gen_client/api",
    package: "api",
    mode: mode,
    validate: False,
    include: config.Include(tags: [], paths: []),
    handler_layout: config.SingleFile,
  )
}

fn test_files() -> List(context.GeneratedFile) {
  [
    context.GeneratedFile(
      path: "types.gleam",
      content: "// types",
      target: context.SharedTarget,
      write_mode: context.Overwrite,
    ),
    context.GeneratedFile(
      path: "server.gleam",
      content: "// server",
      target: context.ServerTarget,
      write_mode: context.Overwrite,
    ),
    context.GeneratedFile(
      path: "client.gleam",
      content: "// client",
      target: context.ClientTarget,
      write_mode: context.Overwrite,
    ),
  ]
}

pub fn resolve_paths_server_mode_test() {
  let result = writer.resolve_paths(test_files(), test_config(config.Server))
  // Server mode: shared + server files under server path
  result
  |> should.equal([
    #("./gen/api/types.gleam", "// types"),
    #("./gen/api/server.gleam", "// server"),
  ])
}

pub fn resolve_paths_client_mode_test() {
  let result = writer.resolve_paths(test_files(), test_config(config.Client))
  // Client mode: shared + client files under client path
  result
  |> should.equal([
    #("./gen_client/api/types.gleam", "// types"),
    #("./gen_client/api/client.gleam", "// client"),
  ])
}

pub fn resolve_paths_both_mode_test() {
  let result = writer.resolve_paths(test_files(), test_config(config.Both))
  // Both mode: server entries first, then client entries
  result
  |> should.equal([
    #("./gen/api/types.gleam", "// types"),
    #("./gen/api/server.gleam", "// server"),
    #("./gen_client/api/types.gleam", "// types"),
    #("./gen_client/api/client.gleam", "// client"),
  ])
}

pub fn resolve_paths_empty_files_test() {
  let result = writer.resolve_paths([], test_config(config.Both))
  result |> should.equal([])
}

pub fn output_dirs_server_mode_test() {
  writer.output_dirs(test_config(config.Server))
  |> should.equal(["./gen/api"])
}

pub fn output_dirs_client_mode_test() {
  writer.output_dirs(test_config(config.Client))
  |> should.equal(["./gen_client/api"])
}

pub fn output_dirs_both_mode_test() {
  writer.output_dirs(test_config(config.Both))
  |> should.equal(["./gen/api", "./gen_client/api"])
}

pub fn error_to_string_directory_create_error_test() {
  writer.error_to_string(writer.CannotCreateDirectory(
    path: "/tmp/out",
    reason: simplifile.Eacces,
  ))
  |> should.equal(
    "Failed to create directory /tmp/out: Failed to create directory: "
    <> simplifile.describe_error(simplifile.Eacces),
  )
}

pub fn error_to_string_file_write_error_test() {
  writer.error_to_string(writer.CannotWriteFile(
    path: "/tmp/out/types.gleam",
    reason: simplifile.Enospc,
  ))
  |> should.equal(
    "Failed to write file /tmp/out/types.gleam: Failed to write file: "
    <> simplifile.describe_error(simplifile.Enospc),
  )
}

// ===================================================================
// Issue #401: writer.write_all real-filesystem tests
//
// The pre-existing writer_test cases above only exercise the pure
// helpers (resolve_paths / output_dirs / error_to_string). The actual
// disk-writing function — with ensure_directory, Overwrite vs
// SkipIfExists semantics, and the on_write callback — was previously
// only covered end-to-end through the CLI integration suite. The
// tests below pin each policy + side-effect path against a real
// temp directory so a regression in writer.write_all surfaces here
// instead of only through the CLI suite.
// ===================================================================

// Under the project's build directory, not /tmp, so that copies of the
// project tested at the same time (as metamon does) do not share it.
const writer_test_root = "build/test-scratch/writer"

fn writer_test_config(
  mode: config.GenerateMode,
  scratch: String,
) -> config.Config {
  config.Config(
    input: "test.yaml",
    output_server: scratch <> "/server",
    output_client: scratch <> "/client",
    package: "api",
    mode: mode,
    validate: False,
    include: config.Include(tags: [], paths: []),
    handler_layout: config.SingleFile,
  )
}

fn writer_scratch(suffix: String) -> String {
  let path = writer_test_root <> "/" <> suffix
  let _ignored_delete = simplifile.delete(path)
  path
}

fn writer_cleanup(path: String) -> Nil {
  let _ignored_delete = simplifile.delete(path)
  Nil
}

fn writer_payload() -> List(context.GeneratedFile) {
  [
    context.GeneratedFile(
      path: "types.gleam",
      content: "// types module\n",
      target: context.SharedTarget,
      write_mode: context.Overwrite,
    ),
    context.GeneratedFile(
      path: "handlers.gleam",
      content: "// fresh handler stub\n",
      target: context.ServerTarget,
      write_mode: context.SkipIfExists,
    ),
    context.GeneratedFile(
      path: "router.gleam",
      content: "// router\n",
      target: context.ServerTarget,
      write_mode: context.Overwrite,
    ),
  ]
}

pub fn write_all_creates_directories_and_writes_files_test() {
  let scratch = writer_scratch("write_all_creates")
  let cfg = writer_test_config(config.Server, scratch)
  let assert Ok(written) =
    writer.write_all(writer_payload(), cfg, fn(_) { Nil })

  // Server-mode emits SharedTarget + ServerTarget files under the
  // server directory.
  list.length(written) |> should.equal(3)

  let assert Ok(types_content) =
    simplifile.read(scratch <> "/server/types.gleam")
  types_content |> should.equal("// types module\n")

  let assert Ok(router_content) =
    simplifile.read(scratch <> "/server/router.gleam")
  router_content |> should.equal("// router\n")

  let assert Ok(handlers_content) =
    simplifile.read(scratch <> "/server/handlers.gleam")
  handlers_content |> should.equal("// fresh handler stub\n")

  writer_cleanup(scratch)
}

pub fn write_all_skip_if_exists_preserves_user_handler_test() {
  // Issue #247 contract: if handlers.gleam already exists on disk, the
  // generator must NOT overwrite it. Pre-populate the target file with
  // user-edited content and assert it survives a write_all run.
  let scratch = writer_scratch("write_all_skip_if_exists")
  let assert Ok(Nil) = simplifile.create_directory_all(scratch <> "/server")
  let user_owned = "// user-owned handler with real domain logic\n"
  let assert Ok(Nil) =
    simplifile.write(scratch <> "/server/handlers.gleam", user_owned)

  let cfg = writer_test_config(config.Server, scratch)
  let assert Ok(_) = writer.write_all(writer_payload(), cfg, fn(_) { Nil })

  let assert Ok(content) = simplifile.read(scratch <> "/server/handlers.gleam")
  content |> should.equal(user_owned)

  writer_cleanup(scratch)
}

// Issue #548: when mode = Both and output_server resolves to the
// same directory as output_client, shared files must be written
// once, not twice. The audit reproducer (output_server == output_client
// both set to "out/") used to write every shared file twice and
// double-fire on_write; both behaviours are now pinned.

fn writer_test_config_same_path(
  scratch: String,
  trailing_slash_client: Bool,
) -> config.Config {
  let server = scratch <> "/shared_out"
  let client = case trailing_slash_client {
    True -> server <> "/"
    False -> server
  }
  config.Config(
    input: "test.yaml",
    output_server: server,
    output_client: client,
    package: "api",
    mode: config.Both,
    validate: False,
    include: config.Include(tags: [], paths: []),
    handler_layout: config.SingleFile,
  )
}

pub fn write_all_dedupes_shared_files_when_paths_overlap_test() {
  let scratch = writer_scratch("write_all_overlap_dedup")
  let cfg = writer_test_config_same_path(scratch, False)

  // Use the smaller payload below: one shared file, one server file,
  // one client file. handlers.gleam's SkipIfExists machinery would
  // muddle the dedup story; keep this case crisp.
  let files = [
    context.GeneratedFile(
      path: "types.gleam",
      content: "// shared types\n",
      target: context.SharedTarget,
      write_mode: context.Overwrite,
    ),
    context.GeneratedFile(
      path: "server.gleam",
      content: "// server\n",
      target: context.ServerTarget,
      write_mode: context.Overwrite,
    ),
    context.GeneratedFile(
      path: "client.gleam",
      content: "// client\n",
      target: context.ClientTarget,
      write_mode: context.Overwrite,
    ),
  ]

  let counter_path = scratch <> "/.callback_log"
  let assert Ok(Nil) = simplifile.create_directory_all(scratch)
  let assert Ok(Nil) = simplifile.write(counter_path, "")
  let on_write = fn(p: String) {
    let _ignored_log_write = case simplifile.read(counter_path) {
      Ok(prior) -> simplifile.write(counter_path, prior <> p <> "\n")
      // nolint: thrown_away_error -- callback can only swallow read errors; the surrounding test asserts on log content
      Error(_) -> Ok(Nil)
    }
    Nil
  }

  let assert Ok(written) = writer.write_all(files, cfg, on_write)

  // 3 unique destinations: types (once, not twice), server, client.
  list.length(written) |> should.equal(3)

  // The returned list must not contain types.gleam twice.
  let types_count =
    list.filter(written, fn(p) { string.contains(p, "shared_out/types.gleam") })
    |> list.length
  types_count |> should.equal(1)

  // Callback log should mention types.gleam exactly once. Counting
  // newline occurrences of the path is the simplest proxy.
  let assert Ok(log) = simplifile.read(counter_path)
  let lines = string.split(log, "\n")
  let types_callback_count =
    list.filter(lines, fn(l) { string.contains(l, "types.gleam") })
    |> list.length
  types_callback_count |> should.equal(1)

  writer_cleanup(scratch)
}

pub fn write_all_dedupes_shared_files_under_trailing_slash_overlap_test() {
  // Same scenario but the client path has a trailing slash. The
  // overlap check should treat "out" and "out/" as the same dir.
  let scratch = writer_scratch("write_all_overlap_trailing_slash")
  let cfg = writer_test_config_same_path(scratch, True)

  let files = [
    context.GeneratedFile(
      path: "types.gleam",
      content: "// shared types\n",
      target: context.SharedTarget,
      write_mode: context.Overwrite,
    ),
  ]

  let assert Ok(written) = writer.write_all(files, cfg, fn(_) { Nil })
  list.length(written) |> should.equal(1)

  writer_cleanup(scratch)
}

pub fn write_all_distinct_paths_still_writes_shared_to_both_test() {
  // Existing dual-output behaviour — when paths differ, shared files
  // land in BOTH directories. This pins the regression boundary so a
  // future cleanup that overzealously dedupes does not break the
  // server / client split that is the whole reason mode=Both exists.
  let scratch = writer_scratch("write_all_distinct_paths")
  let cfg = writer_test_config(config.Both, scratch)

  let files = [
    context.GeneratedFile(
      path: "types.gleam",
      content: "// shared types\n",
      target: context.SharedTarget,
      write_mode: context.Overwrite,
    ),
  ]

  let assert Ok(written) = writer.write_all(files, cfg, fn(_) { Nil })
  // 2 entries: shared file written once to server path AND once to client.
  list.length(written) |> should.equal(2)

  // Both physical files should exist.
  let assert Ok(_) = simplifile.read(scratch <> "/server/types.gleam")
  let assert Ok(_) = simplifile.read(scratch <> "/client/types.gleam")

  writer_cleanup(scratch)
}

pub fn resolve_paths_dedupes_shared_files_when_paths_overlap_test() {
  let cfg =
    config.Config(
      input: "test.yaml",
      output_server: "./out",
      output_client: "./out",
      package: "api",
      mode: config.Both,
      validate: False,
      include: config.Include(tags: [], paths: []),
      handler_layout: config.SingleFile,
    )
  let result = writer.resolve_paths(test_files(), cfg)
  result
  |> should.equal([
    #("./out/types.gleam", "// types"),
    #("./out/server.gleam", "// server"),
    #("./out/client.gleam", "// client"),
  ])
}

pub fn expected_paths_dedupes_shared_files_when_paths_overlap_test() {
  let cfg =
    config.Config(
      input: "test.yaml",
      output_server: "./out",
      output_client: "./out",
      package: "api",
      mode: config.Both,
      validate: False,
      include: config.Include(tags: [], paths: []),
      handler_layout: config.SingleFile,
    )
  let result = writer.expected_paths(test_files(), cfg)
  result
  |> should.equal([
    "./out/types.gleam",
    "./out/server.gleam",
    "./out/client.gleam",
  ])
}

pub fn write_all_on_write_callback_fires_per_written_file_test() {
  // The on_write callback is the hook the CLI uses for "Generated:
  // <path>" output. Every Overwrite file must trigger it exactly once;
  // SkipIfExists files that are skipped must NOT trigger it (otherwise
  // the CLI lies about which files it touched).
  let scratch = writer_scratch("write_all_on_write")
  let assert Ok(Nil) = simplifile.create_directory_all(scratch <> "/server")
  // Pre-populate handlers.gleam so its SkipIfExists branch fires.
  let assert Ok(Nil) =
    simplifile.write(scratch <> "/server/handlers.gleam", "// pre-existing\n")

  let counter_path = scratch <> "/.callback_log"
  let assert Ok(Nil) = simplifile.write(counter_path, "")
  let on_write = fn(p: String) {
    let _ignored_log_write = case simplifile.read(counter_path) {
      Ok(prior) -> simplifile.write(counter_path, prior <> p <> "\n")
      // nolint: thrown_away_error -- callback can only swallow read errors; the surrounding test asserts on log content
      Error(_) -> Ok(Nil)
    }
    Nil
  }

  let cfg = writer_test_config(config.Server, scratch)
  let assert Ok(written) = writer.write_all(writer_payload(), cfg, on_write)

  // 2 Overwrite files (types, router); handlers.gleam was skipped.
  list.length(written) |> should.equal(2)

  let assert Ok(log) = simplifile.read(counter_path)
  // The callback log must mention types.gleam and router.gleam, but
  // NOT handlers.gleam (the skipped file).
  log |> string.contains("types.gleam") |> should.be_true()
  log |> string.contains("router.gleam") |> should.be_true()
  log |> string.contains("handlers.gleam") |> should.be_false()

  writer_cleanup(scratch)
}

// ===================================================================
// import_analysis tests
// ===================================================================

fn make_operation(
  parameters: List(openapi.RefOr(openapi.Parameter(openapi.Resolved))),
  request_body: option.Option(
    openapi.RefOr(openapi.RequestBody(openapi.Resolved)),
  ),
) -> context.AnalyzedOperation {
  context.AnalyzedOperation(
    "testOp",
    openapi.Operation(
      operation_id: Some("testOp"),
      summary: None,
      description: None,
      tags: [],
      parameters: parameters,
      request_body: request_body,
      responses: dict.new(),
      deprecated: False,
      security: None,
      callbacks: dict.new(),
      servers: [],
      external_docs: None,
    ),
    "/test",
    http.Get,
  )
}

fn make_param(
  name: String,
  required: Bool,
  payload: openapi.ParameterPayload,
) -> openapi.Parameter(openapi.Resolved) {
  openapi.Parameter(
    name: name,
    in_: openapi.InQuery,
    description: None,
    required: required,
    payload: payload,
    style: None,
    explode: None,
    deprecated: False,
    allow_reserved: False,
    examples: dict.new(),
  )
}

pub fn import_analysis_empty_operations_test() {
  import_analysis.operations_need_typed_schemas([])
  |> should.equal(False)
  import_analysis.operations_have_optional_params([])
  |> should.equal(False)
  import_analysis.operations_have_optional_body([])
  |> should.equal(False)
}

pub fn import_analysis_operations_need_typed_schemas_with_ref_param_test() {
  let param =
    make_param(
      "id",
      True,
      openapi.ParameterSchema(openapi.Reference(
        ref: "#/components/schemas/UserId",
        name: "UserId",
      )),
    )
  let op = make_operation([openapi.Value(param)], None)
  import_analysis.operations_need_typed_schemas([op])
  |> should.equal(True)
}

pub fn import_analysis_operations_need_typed_schemas_with_inline_param_test() {
  let param =
    make_param(
      "name",
      True,
      openapi.ParameterSchema(
        openapi.Inline(openapi.StringSchema(
          metadata: schema.default_metadata(),
          format: None,
          enum_values: [],
          min_length: None,
          max_length: None,
          pattern: None,
        )),
      ),
    )
  let op = make_operation([openapi.Value(param)], None)
  import_analysis.operations_need_typed_schemas([op])
  |> should.equal(False)
}

pub fn import_analysis_operations_need_typed_schemas_with_ref_body_test() {
  let rb =
    openapi.RequestBody(
      description: None,
      content: dict.from_list([
        #(
          "application/json",
          openapi.MediaType(
            schema: Some(openapi.Reference(
              ref: "#/components/schemas/User",
              name: "User",
            )),
            example: None,
            examples: dict.new(),
            encoding: dict.new(),
          ),
        ),
      ]),
      required: True,
    )
  let op = make_operation([], Some(openapi.Value(rb)))
  import_analysis.operations_need_typed_schemas([op])
  |> should.equal(True)
}

pub fn import_analysis_operations_have_optional_params_test() {
  let required_param =
    make_param(
      "id",
      True,
      openapi.ParameterSchema(
        openapi.Inline(openapi.StringSchema(
          metadata: schema.default_metadata(),
          format: None,
          enum_values: [],
          min_length: None,
          max_length: None,
          pattern: None,
        )),
      ),
    )
  let optional_param =
    make_param(
      "filter",
      False,
      openapi.ParameterSchema(
        openapi.Inline(openapi.StringSchema(
          metadata: schema.default_metadata(),
          format: None,
          enum_values: [],
          min_length: None,
          max_length: None,
          pattern: None,
        )),
      ),
    )

  // Only required params
  let op1 = make_operation([openapi.Value(required_param)], None)
  import_analysis.operations_have_optional_params([op1])
  |> should.equal(False)

  // Has optional param
  let op2 = make_operation([openapi.Value(optional_param)], None)
  import_analysis.operations_have_optional_params([op2])
  |> should.equal(True)
}

pub fn import_analysis_operations_have_optional_body_test() {
  let required_body =
    openapi.RequestBody(description: None, content: dict.new(), required: True)
  let optional_body =
    openapi.RequestBody(description: None, content: dict.new(), required: False)

  // Required body
  let op1 = make_operation([], Some(openapi.Value(required_body)))
  import_analysis.operations_have_optional_body([op1])
  |> should.equal(False)

  // Optional body
  let op2 = make_operation([], Some(openapi.Value(optional_body)))
  import_analysis.operations_have_optional_body([op2])
  |> should.equal(True)

  // No body
  let op3 = make_operation([], None)
  import_analysis.operations_have_optional_body([op3])
  |> should.equal(False)
}

pub fn import_analysis_operations_need_typed_schemas_with_object_body_test() {
  let rb =
    openapi.RequestBody(
      description: None,
      content: dict.from_list([
        #(
          "application/json",
          openapi.MediaType(
            schema: Some(
              openapi.Inline(openapi.ObjectSchema(
                metadata: schema.default_metadata(),
                properties: dict.new(),
                required: [],
                additional_properties: openapi.Forbidden,
                min_properties: None,
                max_properties: None,
              )),
            ),
            example: None,
            examples: dict.new(),
            encoding: dict.new(),
          ),
        ),
      ]),
      required: True,
    )
  let op = make_operation([], Some(openapi.Value(rb)))
  import_analysis.operations_need_typed_schemas([op])
  |> should.equal(True)
}

pub fn import_analysis_operations_need_typed_schemas_with_allof_body_test() {
  let rb =
    openapi.RequestBody(
      description: None,
      content: dict.from_list([
        #(
          "application/json",
          openapi.MediaType(
            schema: Some(
              openapi.Inline(
                openapi.AllOfSchema(
                  metadata: schema.default_metadata(),
                  schemas: [],
                ),
              ),
            ),
            example: None,
            examples: dict.new(),
            encoding: dict.new(),
          ),
        ),
      ]),
      required: True,
    )
  let op = make_operation([], Some(openapi.Value(rb)))
  import_analysis.operations_need_typed_schemas([op])
  |> should.equal(True)
}

pub fn import_analysis_ref_params_return_false_test() {
  // Ref (unresolved) parameters should return False for all checks
  let op =
    make_operation([openapi.Ref("#/components/parameters/SomeParam")], None)
  import_analysis.operations_need_typed_schemas([op])
  |> should.equal(False)
  import_analysis.operations_have_optional_params([op])
  |> should.equal(False)
}

pub fn import_analysis_ref_body_returns_false_test() {
  // Ref (unresolved) request body should return False
  let op =
    make_operation([], Some(openapi.Ref("#/components/requestBodies/SomeBody")))
  import_analysis.operations_need_typed_schemas([op])
  |> should.equal(False)
  import_analysis.operations_have_optional_body([op])
  |> should.equal(False)
}

pub fn import_analysis_multiple_operations_any_match_test() {
  let inline_param =
    make_param(
      "name",
      True,
      openapi.ParameterSchema(
        openapi.Inline(openapi.StringSchema(
          metadata: schema.default_metadata(),
          format: None,
          enum_values: [],
          min_length: None,
          max_length: None,
          pattern: None,
        )),
      ),
    )
  let ref_param =
    make_param(
      "id",
      True,
      openapi.ParameterSchema(openapi.Reference(
        ref: "#/components/schemas/UserId",
        name: "UserId",
      )),
    )
  let op_no_typed = make_operation([openapi.Value(inline_param)], None)
  let op_typed = make_operation([openapi.Value(ref_param)], None)

  // With multiple operations, list.any returns True if any match
  import_analysis.operations_need_typed_schemas([op_no_typed, op_typed])
  |> should.equal(True)

  // All operations without typed schemas
  import_analysis.operations_need_typed_schemas([op_no_typed])
  |> should.equal(False)
}

// ===================================================================
// Test helper: flexible parameter constructor
// ===================================================================

fn nested_payload() -> List(context.GeneratedFile) {
  [
    context.GeneratedFile(
      path: "handlers.gleam",
      content: "// state\n",
      target: context.ServerTarget,
      write_mode: context.SkipIfExists,
    ),
    context.GeneratedFile(
      path: "handlers/get_pet.gleam",
      content: "// get_pet stub\n",
      target: context.ServerTarget,
      write_mode: context.SkipIfExists,
    ),
    context.GeneratedFile(
      path: "handlers/list_pets.gleam",
      content: "// list_pets stub\n",
      target: context.ServerTarget,
      write_mode: context.SkipIfExists,
    ),
  ]
}

pub fn write_all_creates_subdirectory_for_nested_path_test() {
  let scratch = writer_scratch("write_all_nested")
  let cfg = writer_test_config(config.Server, scratch)
  let assert Ok(written) =
    writer.write_all(nested_payload(), cfg, fn(_) { Nil })
  list.length(written) |> should.equal(3)
  simplifile.read(scratch <> "/server/handlers/get_pet.gleam")
  |> should.equal(Ok("// get_pet stub\n"))
  writer_cleanup(scratch)
}

pub fn write_all_skip_if_exists_applies_to_nested_path_test() {
  let scratch = writer_scratch("write_all_nested_skip")
  let cfg = writer_test_config(config.Server, scratch)
  let assert Ok(_) = writer.write_all(nested_payload(), cfg, fn(_) { Nil })
  let user_path = scratch <> "/server/handlers/get_pet.gleam"
  let assert Ok(Nil) = simplifile.write(user_path, "// implemented\n")
  let assert Ok(written) =
    writer.write_all(nested_payload(), cfg, fn(_) { Nil })
  written |> should.equal([])
  simplifile.read(user_path) |> should.equal(Ok("// implemented\n"))
  writer_cleanup(scratch)
}

pub fn owned_dirs_lists_only_subdirectories_holding_generated_files_test() {
  writer.owned_dirs(nested_payload(), test_config(config.Both))
  |> should.equal(["./gen/api", "./gen_client/api", "./gen/api/handlers"])
  writer.owned_dirs(test_files(), test_config(config.Server))
  |> should.equal(["./gen/api"])
  writer.owned_dirs(nested_payload(), test_config(config.Client))
  |> should.equal(["./gen_client/api"])
}

pub fn owned_dirs_keeps_handlers_dir_under_per_operation_without_operations_test() {
  // A spec that lost its last operation generates no handlers/ file,
  // but the stubs left there must still be scanned for orphans.
  writer.owned_dirs(
    [],
    config.Config(
      ..test_config(config.Server),
      handler_layout: config.PerOperation,
    ),
  )
  |> should.equal(["./gen/api", "./gen/api/handlers"])
}
