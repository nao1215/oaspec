# Testing

`just check` runs format, type check, glinter and the unit tests; `just e2e`, `just integration` and `just bench` run the suites below that need the escript or generated projects. CI runs the unit tests on the Gleam floor (1.14.0, OTP 27) and on the latest Gleam 1.x (OTP 29).

## Examples and unit tests

`gleam test` runs the gleeunit suite under `test/`: the parser and validator (`oaspec_parse_core_test.gleam`, `oaspec_validate_test.gleam`), the code generators (`oaspec_codegen_test.gleam`, `oaspec_server_codegen_test.gleam`), and about a hundred documents taken from other OpenAPI tools' test suites (`oaspec_oss_fixture_test.gleam`, fixtures `test/fixtures/oss_*`).

## Generated properties

`test/naming_property_test.gleam` and `test/normalize_argv_property_test.gleam` use metamon for the naming helpers (idempotence, separators dropped, case of the first letter) and for the argument normalisation of the CLI. `.github/workflows/nightly-property.yml` runs the whole suite ten times a night with `METAMON_RUNS_MULTIPLIER=10`.

## Metamorphic relations

`test/document_metamorphic_test.gleam` takes every `test/fixtures/*.yaml` that oaspec generates code for from the string alone, rewrites it in ways that must not change the output, and checks that every generated file keeps its path and content:

- the document written as JSON. YAML goes through yay and JSON through OTP's `json` module, so this is also a differential test of the two front ends,
- the top-level keys in a random order (drawn by metamon),
- `x-` extension keys added to the root and to `info`.

The test fails if fewer than 50 fixtures qualify, so a broken filter cannot make it pass without checking anything.

## Imports of generated modules

`test/generated_imports_test.gleam` compares what each generated module imports with what its code uses, for every fixture and for small documents with one parameter, body, response or component each. The generator decides on the imports apart from emitting the code, so the two can disagree. `test/generated_import_gaps.txt` lists the shapes where they do: a `missing` name or module does not compile, an `unused` one fails under `--warnings-as-errors`. A new gap fails the test. So does a fixed one, until its line is removed from the file.

## Golden files

`test/golden_test.gleam` compares the code generated for the documents in `golden/` (petstore, a document using most supported features, unions inside an allOf, per-operation handlers) with the committed files byte for byte. `just update-golden` rewrites them after an intended change.
It also fails when a generated line ends in whitespace, which `gleam format` leaves in comments.

## Public API

`test/public_api.txt`, `adapters/fetch/test/public_api.txt` and `adapters/httpc/test/public_api.txt` list every public type, constructor, type alias and function signature of oaspec, oaspec_fetch and oaspec_httpc, written by `scripts/public_api.py` from `gleam export package-interface`. The Quick workflow and `just public-api-check` fail when an API no longer matches its file, so a removed function, a changed signature or a new constructor, such as a new `TransportError` variant, shows up in review. After an intended change, run `just public-api-update` and commit the files.

## End-to-end tests and output snapshots

The atago suites in `e2e/` run the escript: `init`, `generate`, `validate`, the `--check` mode and the help text, with exit codes, stderr and the generated file trees. Whole outputs are pinned in `e2e/snapshots/`.

## Real documents

`integration_test/run.sh` generates code for many fixtures into Gleam projects and builds and tests them. The `Full GitHub OpenAPI` and `Full Stripe OpenAPI` jobs of `ci-tests.yml` generate, format and build the client for GitHub's and Stripe's published documents (about 1000 operations each).

## Paired CI benchmarks

`bench/himorime.yaml` measures the escript; `.github/workflows/bench.yml` compares each pull request with its base in the same job. `bench/README.md` lists what is measured.

## Coverage

`just coverage` (`gleam build --target erlang`, then `gleam run -m metamon/mutation -- coverage --e2e ...`) runs the tests on the Erlang target with every module under `src/` measured, runs the atago E2E suite against an escript from metamon that counts the lines of each run, and writes the lines of both to `build/coverage/lcov.info`; `.github/workflows/coverage.yml` reports it with octocov on pull requests and main. The coverage command needs Gleam 1.19 or later, which is newer than the build floor in `gleam.toml`, and metamon 0.21.0 or later for `--e2e`. The local run on 2026-11-28 reached 90.8% of the lines (87.3% from the tests alone).

## Mutation testing

`gleam run -m metamon/mutation -- run` changes one operator, `!` or boolean literal in a module under `src/` at a time and runs `gleam test --target erlang` on each change; `gleam run -m metamon/mutation -- gate` then fails on a survivor that `doc/mutation/baseline.json` does not list, and `gleam run -m metamon/mutation -- baseline` records a full run as the baseline. `.github/workflows/mutation.yml` mutates the modules a pull request or push changes and runs the gate; the weekly run mutates every module in two parts. `just mutation` and `just mutation-record` run the same steps locally.

The baseline comes from a full run on CI (2026-11-29, run 46259964225), with the rows of `codegen/client` and `codegen/guards` taken from a local run after more tests were added for them. The rows of the 44 modules changed in the refactoring of 2026-12-23 come from the pull request job (run 51222422305), except for the ten that changed for unions inside an allOf, which were run locally the same day. The first baseline (run 46076687779) counted 105 mutants as killed that were alive: metamon runs the suite in several copies of the project at once, and the tests then shared scratch files under `/tmp`, so a copy failed when a neighbour deleted or rewrote its files. Tests keep scratch files under `build/test-scratch` for that reason. To record a new one, download the `mutation-results` artifact of a weekly run to `build/mutation/results.json` and run `just mutation-record`, which also rewrites the table below. `just mutation` runs every module locally; a loaded machine can time out tests that pass on CI, so record the baseline from a CI run.

### Survivors that no test can kill

These survivors were reviewed one by one and stay in the baseline, because no input can tell the mutant from the original. The other survivors in the baseline have not been reviewed yet.

- Indentation of the generated code: `client_request.gleam` lines 185, 188, 626, 627, 629, 636, 637, 638, 675, 677, 684, 685, 700, 715 and 755, and `encoders.gleam` 946 change the indent width passed to the string builder. Gleam ignores indentation, and `oaspec generate` runs `gleam format` on its output.
- The `Ref` arm of a `RefOr` in a resolved spec: `ir_build.gleam` 299. `resolve` turns every `RefOr` into a `Value` before code generation.
- A `$ref` that does not resolve: `client_ir.gleam` 365 and `schema_utils.gleam` 365. `validate` rejects a spec with such a `$ref` before the code is generated.
- Inline schemas that `hoist` has already moved to components: `schema_utils.gleam` 300 (an inline `oneOf` branch) and `router_ir.gleam` 293 (an inline object or `allOf` body).
- `cli.gleam` 139, 140 and 141: the `--check`, `--fail-on-warnings` and `--validate` flags have a default, so the fallback of `result.unwrap` is never used.
- `server_request_decode.gleam` 1118 and 1191: the nesting limit and depth counter of form fields. `validate` rejects a form body nested more than five objects deep before this code runs, and within five levels the mutants produce the same code.
- `schema.gleam` 20: `readOnly` on the branches that a `type: [T1, T2]` schema is split into is never read; only a property's own metadata is.

<!-- mutation:start -->
| Module | Killed | Lived | Timed out | Score |
|---|---:|---:|---:|---:|
| `oaspec/config` | 3 | 1 | 0 | 75.0% |
| `oaspec/internal/cli` | 25 | 7 | 0 | 78.1% |
| `oaspec/internal/codegen/allof_merge` | 7 | 0 | 0 | 100.0% |
| `oaspec/internal/codegen/allof_union` | 16 | 0 | 0 | 100.0% |
| `oaspec/internal/codegen/client` | 6 | 0 | 0 | 100.0% |
| `oaspec/internal/codegen/client_ir` | 77 | 4 | 0 | 95.1% |
| `oaspec/internal/codegen/client_request` | 10 | 15 | 0 | 40.0% |
| `oaspec/internal/codegen/codec_helpers` | 4 | 0 | 0 | 100.0% |
| `oaspec/internal/codegen/context` | 2 | 2 | 0 | 50.0% |
| `oaspec/internal/codegen/decoders` | 8 | 0 | 0 | 100.0% |
| `oaspec/internal/codegen/encoders` | 25 | 1 | 0 | 96.2% |
| `oaspec/internal/codegen/guards` | 25 | 2 | 0 | 92.6% |
| `oaspec/internal/codegen/import_analysis` | 13 | 0 | 0 | 100.0% |
| `oaspec/internal/codegen/ir_build` | 10 | 1 | 0 | 90.9% |
| `oaspec/internal/codegen/operation_ir` | 5 | 1 | 0 | 83.3% |
| `oaspec/internal/codegen/router_ir` | 58 | 1 | 0 | 98.3% |
| `oaspec/internal/codegen/schema_dispatch` | 1 | 1 | 0 | 50.0% |
| `oaspec/internal/codegen/schema_utils` | 23 | 8 | 0 | 74.2% |
| `oaspec/internal/codegen/server` | 15 | 0 | 0 | 100.0% |
| `oaspec/internal/codegen/server_request_decode` | 32 | 6 | 0 | 84.2% |
| `oaspec/internal/codegen/validate` | 17 | 0 | 0 | 100.0% |
| `oaspec/internal/codegen/writer` | 5 | 0 | 0 | 100.0% |
| `oaspec/internal/config_check` | 9 | 2 | 0 | 81.8% |
| `oaspec/internal/openapi/capability_check` | 8 | 1 | 0 | 88.9% |
| `oaspec/internal/openapi/dedup` | 3 | 3 | 0 | 50.0% |
| `oaspec/internal/openapi/diagnostic` | 4 | 0 | 0 | 100.0% |
| `oaspec/internal/openapi/diagnostic_format` | 1 | 0 | 0 | 100.0% |
| `oaspec/internal/openapi/external_loader` | 1 | 0 | 0 | 100.0% |
| `oaspec/internal/openapi/external_loader_planner` | 7 | 0 | 0 | 100.0% |
| `oaspec/internal/openapi/filter` | 2 | 0 | 0 | 100.0% |
| `oaspec/internal/openapi/hoist` | 7 | 0 | 0 | 100.0% |
| `oaspec/internal/openapi/normalize` | 4 | 0 | 0 | 100.0% |
| `oaspec/internal/openapi/operations` | 1 | 0 | 0 | 100.0% |
| `oaspec/internal/openapi/parser` | 49 | 11 | 0 | 81.7% |
| `oaspec/internal/openapi/parser_schema` | 20 | 3 | 0 | 87.0% |
| `oaspec/internal/openapi/schema` | 2 | 4 | 0 | 33.3% |
| `oaspec/internal/progress` | 9 | 4 | 0 | 69.2% |
| `oaspec/internal/util/content_type` | 9 | 0 | 0 | 100.0% |
| `oaspec/internal/util/http` | 13 | 0 | 0 | 100.0% |
| `oaspec/internal/util/naming` | 6 | 1 | 0 | 85.7% |
| `oaspec/transport` | 16 | 0 | 0 | 100.0% |
| all | 558 | 79 | 0 | 87.6% |
<!-- mutation:end -->
