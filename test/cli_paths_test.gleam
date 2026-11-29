import gleam/int
import gleam/string
import gleeunit/should
import oaspec/config
import oaspec/internal/cli

pub fn resolve_path_from_cwd_expands_relative_paths_test() {
  cli.resolve_path_from_cwd("./specs/../openapi.yaml", "/work/project")
  |> should.equal("/work/project/openapi.yaml")
}

pub fn resolve_path_from_cwd_preserves_unix_absolute_paths_test() {
  cli.resolve_path_from_cwd("/tmp/oaspec.yaml", "/work/project")
  |> should.equal("/tmp/oaspec.yaml")
}

pub fn resolve_path_from_cwd_preserves_windows_drive_paths_test() {
  cli.resolve_path_from_cwd("C:/repo/oaspec.yaml", "/work/project")
  |> should.equal("C:/repo/oaspec.yaml")
}

pub fn resolved_path_entries_include_active_outputs_for_both_mode_test() {
  let cfg =
    config.Config(
      input: "./openapi.yaml",
      output_server: "./gen/api",
      output_client: "./gen/api_client",
      package: "api",
      mode: config.Both,
      validate: True,
      include: config.Include(tags: [], paths: []),
      handler_layout: config.SingleFile,
    )

  cli.resolved_path_entries("./oaspec.yaml", cfg, "/work/project")
  |> should.equal([
    #("config", "/work/project/oaspec.yaml"),
    #("input", "/work/project/openapi.yaml"),
    #("output.server", "/work/project/gen/api"),
    #("output.client", "/work/project/gen/api_client"),
  ])
}

pub fn resolved_path_entries_omit_inactive_output_for_client_mode_test() {
  let cfg =
    config.Config(
      input: "./openapi.yaml",
      output_server: "./ignored/server",
      output_client: "./gen/api",
      package: "api",
      mode: config.Client,
      validate: False,
      include: config.Include(tags: [], paths: []),
      handler_layout: config.SingleFile,
    )

  cli.resolved_path_entries("./oaspec.yaml", cfg, "/work/project")
  |> should.equal([
    #("config", "/work/project/oaspec.yaml"),
    #("input", "/work/project/openapi.yaml"),
    #("output.client", "/work/project/gen/api"),
  ])
}

pub fn resolve_path_from_cwd_preserves_windows_backslash_drive_paths_test() {
  cli.resolve_path_from_cwd("C:\\repo\\oaspec.yaml", "/work/project")
  |> should.equal("C:\\repo\\oaspec.yaml")
}

// `oaspec generate --check` names its scratch directory with this suffix.
// Two oaspec processes running at the same time must not share one, so the
// suffix starts with the OS process id and ends with a counter.
pub fn unique_suffix_differs_between_vms_test() {
  let here = unique_suffix()
  let #(there_pid, there) = unique_suffix_in_new_vm()
  assert_pid_and_counter(here, os_pid())
  assert_pid_and_counter(there, there_pid)
  should.not_equal(os_pid(), there_pid)
  should.not_equal(here, unique_suffix())
}

fn assert_pid_and_counter(suffix: String, pid: String) -> Nil {
  let assert Ok(#(prefix, counter)) = string.split_once(suffix, "_")
  prefix |> should.equal(pid)
  let assert Ok(n) = int.parse(counter)
  should.be_true(n > 0)
}

@external(erlang, "oaspec_ffi", "unique_suffix")
fn unique_suffix() -> String

@external(erlang, "oaspec_test_helpers_ffi", "os_pid")
fn os_pid() -> String

@external(erlang, "oaspec_test_helpers_ffi", "unique_suffix_in_new_vm")
fn unique_suffix_in_new_vm() -> #(String, String)
