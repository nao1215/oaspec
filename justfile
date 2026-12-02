set shell := ["sh", "-cu"]

# Make the mise-managed toolchain (erlang / gleam / rebar) visible to
# every recipe even when the invoking shell has not run `mise
# activate`. The bootstrap helper is the same one that standalone
# bash scripts source, so `just <recipe>` and `bash scripts/<name>.sh`
# behave identically in a fresh shell.
export PATH := shell('. scripts/lib/mise_bootstrap.sh; printf %s "$PATH"')

default:
  @just --list

deps:
  gleam deps download

format:
  gleam format src/ test/

format-check:
  gleam format --check src/ test/

typecheck:
  gleam check

# Compare the public API of oaspec and both adapters with their
# test/public_api.txt.
public-api-check:
  python3 scripts/public_api.py check
  python3 scripts/public_api.py check adapters/fetch
  python3 scripts/public_api.py check adapters/httpc

# Rewrite the snapshots after an intended API change.
public-api-update:
  python3 scripts/public_api.py update
  python3 scripts/public_api.py update adapters/fetch
  python3 scripts/public_api.py update adapters/httpc

lint:
  gleam run -m glinter -- --stats

build:
  gleam build --warnings-as-errors

test:
  gleam test

docs:
  gleam docs build

# Packed from the production Erlang shipment, so the escript carries oaspec
# and its runtime dependencies only (scripts/escript.erl).
escript:
  sh scripts/build_escript.sh oaspec

smoke-escript: escript
  bash scripts/smoke_escript.sh ./oaspec

e2e: escript
  OASPEC_BIN="$PWD/oaspec" atago run --ci --parallel 1 ./e2e

integration:
  bash integration_test/run.sh

# Measure oaspec with the himorime suite in bench/ (requires himorime on PATH)
bench:
  himorime run bench

# Compare main with the working tree on the himorime suite (BASE=main)
bench-compare:
  himorime compare --against ${BASE:-main} bench

check: clean
  gleam format --check src/ test/
  gleam check
  just public-api-check
  gleam run -m glinter -- --stats
  gleam build --warnings-as-errors
  gleam test

ci: deps check

# Run all tests and checks (format, lint, build, unit, e2e, integration, escript)
all: clean deps
  gleam format --check src/ test/
  gleam check
  gleam run -m glinter -- --stats
  gleam build --warnings-as-errors
  gleam test
  sh scripts/build_escript.sh oaspec
  OASPEC_BIN="$PWD/oaspec" atago run --ci --parallel 1 ./e2e
  bash integration_test/run.sh
  bash scripts/smoke_escript.sh ./oaspec
  @echo ""
  @echo "All checks passed."

# Mutation testing of every module, failing on survivors the baseline lacks.
# Slow (about 1000 mutants): CI runs it weekly in 2 parts.
mutation workers="8":
  gleam run -m metamon/mutation -- run --workers {{workers}}
  if [ -f doc/mutation/baseline.json ]; then gleam run -m metamon/mutation -- gate; else echo "No baseline yet: run just mutation-record to record this run."; fi

# Record build/mutation/results.json as the baseline and refresh doc/testing.md
mutation-record:
  gleam run -m metamon/mutation -- baseline

# Line coverage of the Erlang test run and the atago E2E suite, written to
# build/coverage/lcov.info (requires atago on PATH)
coverage:
  gleam build --target erlang
  gleam run -m metamon/mutation -- coverage --e2e 'OASPEC_BIN="$METAMON_COVERAGE_ESCRIPT" atago run --ci --parallel 1 ./e2e'

sync-check:
  bash scripts/check_sync.sh

# Build and test the BEAM transport adapter (sibling package).
adapter-httpc:
  cd adapters/httpc && gleam build --warnings-as-errors

# Build and test the JavaScript fetch adapter (sibling package).
adapter-fetch:
  cd adapters/fetch && gleam deps download && gleam build --warnings-as-errors

# Regenerate and run the petstore client example.
example-petstore:
  gleam run -- generate --config=examples/petstore_client/oaspec.yaml
  cd examples/petstore_client && gleam deps download && gleam build --warnings-as-errors && gleam run

# Regenerate and run the petstore client example on the JavaScript target.
example-petstore-fetch:
  gleam run -- generate --config=examples/petstore_client_fetch/oaspec.yaml
  cd examples/petstore_client_fetch && gleam deps download && gleam build --warnings-as-errors && gleam run

# Run the server_adapter example. `handlers.gleam` is hand-written and
# committed, so we do NOT regenerate here (generation would overwrite it).
example-server-adapter:
  cd examples/server_adapter && gleam deps download && gleam build --warnings-as-errors && gleam run

# Regenerate golden test snapshot files
update-golden:
  bash scripts/update_golden.sh

clean:
  gleam clean
  rm -rf test_output test_output_client integration_test/src/api integration_test/build oaspec
