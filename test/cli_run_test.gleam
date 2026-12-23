//// Runs the `oaspec` command line in a separate Erlang VM, because the
//// command halts the VM when it fails. Each test works in its own
//// directory under `build/test-scratch/cli`. The atago suite in `e2e/`
//// covers the same commands against the escript; these tests keep the
//// paths reachable from `gleam test`, which is what mutation testing runs.

import gleam/string
import gleeunit/should
import simplifile

const petstore = "test/fixtures/petstore.yaml"

const spec_with_warnings = "test/fixtures/spec-with-warnings.yaml"

/// A fresh directory holding `openapi.yaml` copied from `spec` and an
/// `oaspec.yaml` with `config` as its contents.
fn project(name: String, spec: String, config: String) -> String {
  let dir = "build/test-scratch/cli/" <> name
  let _ignored_delete = simplifile.delete(dir)
  let assert Ok(Nil) = simplifile.create_directory_all(dir)
  let assert Ok(Nil) = simplifile.copy_file(spec, dir <> "/openapi.yaml")
  let assert Ok(Nil) = simplifile.write(dir <> "/oaspec.yaml", config)
  dir
}

const both_in_one_dir =
  "input: ./openapi.yaml
package: api
output:
  server: ./generated/api
  client: ./generated/api
"

pub fn generate_writes_files_by_default_despite_warnings_test() {
  // Neither --check nor --fail-on-warnings is on unless given, and one
  // config may put its server and client in the same directory.
  let dir = project("defaults", spec_with_warnings, both_in_one_dir)
  let #(status, output) = run_oaspec(dir, ["generate", "--config=oaspec.yaml"])
  #(status, string.contains(output, "Successfully generated"))
  |> should.equal(#(0, True))
  simplifile.is_file(dir <> "/generated/api/types.gleam")
  |> should.equal(Ok(True))
}

pub fn generate_fail_on_warnings_stops_on_spec_warnings_test() {
  let dir = project("fail_on_warnings", spec_with_warnings, both_in_one_dir)
  let #(status, output) =
    run_oaspec(dir, ["generate", "--config=oaspec.yaml", "--fail-on-warnings"])
  #(status, string.contains(output, "--fail-on-warnings is set"))
  |> should.equal(#(1, True))
}

pub fn generate_prints_a_warnings_heading_only_with_warnings_test() {
  let heading = fn(name, spec) {
    let dir = project(name, spec, both_in_one_dir)
    let #(status, output) =
      run_oaspec(dir, ["generate", "--config=oaspec.yaml"])
    #(status, string.contains(output, "Warnings:"))
  }
  heading("with_warnings", spec_with_warnings) |> should.equal(#(0, True))
  heading("without_warnings", petstore) |> should.equal(#(0, False))
}

pub fn generate_check_reports_a_missing_handlers_file_test() {
  let dir = project("check", petstore, both_in_one_dir)
  let #(status, _) = run_oaspec(dir, ["generate", "--config=oaspec.yaml"])
  status |> should.equal(0)
  let #(status, output) =
    run_oaspec(dir, ["generate", "--config=oaspec.yaml", "--check"])
  #(status, string.contains(output, "check passed")) |> should.equal(#(0, True))
  let assert Ok(Nil) = simplifile.delete(dir <> "/generated/api/handlers.gleam")
  let #(status, output) =
    run_oaspec(dir, ["generate", "--config=oaspec.yaml", "--check"])
  #(status, string.contains(output, "api/handlers.gleam (missing)"))
  |> should.equal(#(1, True))
}

pub fn generate_per_operation_warns_about_old_handlers_test() {
  // A handlers.gleam from single-file mode and a stub for an operation the
  // spec does not have both get a warning.
  let dir =
    project(
      "per_operation",
      petstore,
      "input: ./openapi.yaml
package: api
mode: server
handlers: per_operation
output:
  dir: ./generated
",
    )
  let api = dir <> "/generated/api"
  let assert Ok(Nil) = simplifile.create_directory_all(api <> "/handlers")
  let assert Ok(Nil) =
    simplifile.write(api <> "/handlers.gleam", "pub fn list_pets(x) { x }\n")
  let assert Ok(Nil) =
    simplifile.write(api <> "/handlers/renamed_op.gleam", "// old stub\n")
  let #(status, output) = run_oaspec(dir, ["generate", "--config=oaspec.yaml"])
  status |> should.equal(0)
  string.contains(output, "handlers.gleam defines handler functions")
  |> should.be_true()
  string.contains(output, "handlers/renamed_op.gleam matches no operation")
  |> should.be_true()
}

pub fn generate_validate_flag_turns_guards_on_for_a_client_test() {
  // A client validates requests only when the config or --validate asks.
  let config =
    "input: ./openapi.yaml
package: api
mode: client
output:
  dir: ./generated
"
  let dir = project("validate", guarded_spec, config)
  let client = dir <> "/generated/api/client.gleam"
  let #(status, _) = run_oaspec(dir, ["generate", "--config=oaspec.yaml"])
  status |> should.equal(0)
  let assert Ok(without) = simplifile.read(client)
  string.contains(without, "import api/guards") |> should.be_false()
  let #(status, _) =
    run_oaspec(dir, ["generate", "--config=oaspec.yaml", "--validate"])
  status |> should.equal(0)
  let assert Ok(with) = simplifile.read(client)
  string.contains(with, "import api/guards") |> should.be_true()
}

const guarded_spec = "test/fixtures/guard_constraints_api.yaml"

@external(erlang, "oaspec_test_helpers_ffi", "run_oaspec")
fn run_oaspec(directory: String, arguments: List(String)) -> #(Int, String)
