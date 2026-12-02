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

## Golden files

`test/golden_test.gleam` compares the code generated for the documents in `golden/` (petstore, a document using most supported features, per-operation handlers) with the committed files byte for byte. `just update-golden` rewrites them after an intended change.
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

The baseline comes from a full run on CI (2026-11-29, run 46259964225), with the rows of `codegen/client` and `codegen/guards` taken from a local run after more tests were added for them. The first baseline (run 46076687779) counted 105 mutants as killed that were alive: metamon runs the suite in several copies of the project at once, and the tests then shared scratch files under `/tmp`, so a copy failed when a neighbour deleted or rewrote its files. Tests keep scratch files under `build/test-scratch` for that reason. To record a new one, download the `mutation-results` artifact of a weekly run to `build/mutation/results.json` and run `just mutation-record`, which also rewrites the table below. `just mutation` runs every module locally; a loaded machine can time out tests that pass on CI, so record the baseline from a CI run.

### Survivors that no test can kill

These survivors of the 105 that the first baseline hid were reviewed one by one and stay in the baseline, because no input can tell the mutant from the original. The other survivors in the baseline have not been reviewed yet.

- Indentation of the generated code: `client_request.gleam` lines 724, 729, 735, 806, 962, 974, 1223 and 1285, and `encoders.gleam` 857 change the indent width passed to the string builder. Gleam ignores indentation, and `oaspec generate` runs `gleam format` on its output.
- The `Ref` arm of a `RefOr` in a resolved spec: `router_ir.gleam` 87, 173, 239, 255, 277, 293, 568 and 605, and `client_ir.gleam` 371. `resolve` turns every `RefOr` into a `Value` before code generation.
- A `$ref` that does not resolve: `client_ir.gleam` 767, `guards.gleam` 1829 and `schema_utils.gleam` 217. `resolve` rejects a spec with such a `$ref`.
- Inline schemas that `hoist` has already moved to components: `decoders.gleam` 1034 and `encoders.gleam` 815 (inline `oneOf` branches), `schema_utils.gleam` 122 (an inline `oneOf` branch), `ir_build.gleam` 350 (an inline object response), `ir_build.gleam` 538 (an inline `oneOf`) and `router_ir.gleam` 547 (an inline `allOf` body).
- `cli.gleam` 130: the `--check` flag has a default, so the fallback of `result.unwrap` is never used.
- `filter.gleam` 117: `filter.apply` returns early when the include filter is empty, so `keep_operation` never sees two empty lists.
- `client_ir.gleam` 704: a deepObject parameter always has an object schema, so the fallback arm is never reached.
- `server_request_decode.gleam` 1160: a deepObject parameter always has a schema.
- `server_request_decode.gleam` 1558 and 1626: the nesting limit and depth counter of form fields. `validate` rejects a form body nested more than five objects deep before this code runs, and within five levels the mutants produce the same code.
- `schema_utils.gleam` 261: a required name whose property was filtered out as `readOnly` is only ever looked up among the remaining properties, so keeping it in the list changes nothing.
- `schema.gleam` 21: `readOnly` on the branches that a `type: [T1, T2]` schema is split into is never read; only a property's own metadata is.
- `parser.gleam` 477: a document that starts with `[` gives the same result from the YAML parser, since YAML 1.2 reads JSON.

<!-- mutation:start -->
| Module | Killed | Lived | Timed out | Score |
|---|---:|---:|---:|---:|
| `oaspec/config` | 3 | 1 | 0 | 75.0% |
| `oaspec/internal/cli` | 26 | 8 | 0 | 76.5% |
| `oaspec/internal/codegen/client` | 12 | 2 | 0 | 85.7% |
| `oaspec/internal/codegen/client_ir` | 71 | 87 | 0 | 44.9% |
| `oaspec/internal/codegen/client_request` | 30 | 33 | 0 | 47.6% |
| `oaspec/internal/codegen/codec_helpers` | 2 | 2 | 0 | 50.0% |
| `oaspec/internal/codegen/context` | 2 | 2 | 0 | 50.0% |
| `oaspec/internal/codegen/decoders` | 9 | 2 | 0 | 81.8% |
| `oaspec/internal/codegen/encoders` | 27 | 10 | 0 | 73.0% |
| `oaspec/internal/codegen/guards` | 30 | 30 | 0 | 50.0% |
| `oaspec/internal/codegen/import_analysis` | 12 | 1 | 0 | 92.3% |
| `oaspec/internal/codegen/ir_build` | 8 | 16 | 0 | 33.3% |
| `oaspec/internal/codegen/operation_ir` | 5 | 1 | 0 | 83.3% |
| `oaspec/internal/codegen/router_ir` | 60 | 37 | 0 | 61.9% |
| `oaspec/internal/codegen/schema_dispatch` | 1 | 1 | 0 | 50.0% |
| `oaspec/internal/codegen/schema_utils` | 18 | 16 | 0 | 52.9% |
| `oaspec/internal/codegen/server` | 32 | 6 | 0 | 84.2% |
| `oaspec/internal/codegen/server_request_decode` | 53 | 44 | 0 | 54.6% |
| `oaspec/internal/codegen/validate` | 35 | 7 | 0 | 83.3% |
| `oaspec/internal/codegen/writer` | 5 | 0 | 0 | 100.0% |
| `oaspec/internal/config_check` | 9 | 3 | 0 | 75.0% |
| `oaspec/internal/generate` | 1 | 0 | 0 | 100.0% |
| `oaspec/internal/openapi/capability_check` | 0 | 3 | 0 | 0.0% |
| `oaspec/internal/openapi/dedup` | 3 | 3 | 0 | 50.0% |
| `oaspec/internal/openapi/diagnostic` | 4 | 0 | 0 | 100.0% |
| `oaspec/internal/openapi/diagnostic_format` | 1 | 0 | 0 | 100.0% |
| `oaspec/internal/openapi/external_loader` | 1 | 0 | 0 | 100.0% |
| `oaspec/internal/openapi/external_loader_planner` | 8 | 0 | 0 | 100.0% |
| `oaspec/internal/openapi/filter` | 9 | 1 | 0 | 90.0% |
| `oaspec/internal/openapi/hoist` | 6 | 2 | 0 | 75.0% |
| `oaspec/internal/openapi/normalize` | 3 | 14 | 0 | 17.6% |
| `oaspec/internal/openapi/operations` | 1 | 0 | 0 | 100.0% |
| `oaspec/internal/openapi/parser` | 59 | 19 | 1 | 75.9% |
| `oaspec/internal/openapi/parser_schema` | 22 | 6 | 0 | 78.6% |
| `oaspec/internal/openapi/schema` | 2 | 4 | 0 | 33.3% |
| `oaspec/internal/progress` | 9 | 4 | 0 | 69.2% |
| `oaspec/internal/util/content_type` | 9 | 0 | 0 | 100.0% |
| `oaspec/internal/util/http` | 13 | 0 | 0 | 100.0% |
| `oaspec/internal/util/naming` | 6 | 1 | 0 | 85.7% |
| `oaspec/transport` | 16 | 0 | 0 | 100.0% |
| all | 623 | 366 | 1 | 63.0% |
<!-- mutation:end -->
