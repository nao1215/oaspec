//// Regression tests for `oaspec.resolve` (#616).
////
//// The structural `parse_string` accepts any spec whose YAML/JSON
//// layout matches the OpenAPI shape, even when a `$ref` points at a
//// non-existent component or forms a cycle.
//// `oaspec.resolve` normalises, resolves,
//// and validates every `SchemaRef.Reference` reachable from the spec.
////
//// The three acceptance tests below come from the issue's DoD:
////   - missing `$ref` is rejected by `oaspec.resolve`
////   - circular schema `$ref` is rejected by `oaspec.resolve`
////   - the legacy `parse_string` keeps its lenient behaviour

import gleam/result
import gleeunit/should
import oaspec
import oaspec/openapi.{type Diagnostic, type OpenApiSpec, type Resolved}

fn parse_resolved(
  content: String,
) -> Result(OpenApiSpec(Resolved), Diagnostic) {
  oaspec.parse_string(content) |> result.try(oaspec.resolve)
}

pub fn parse_resolved_rejects_missing_ref_test() {
  let spec =
    "openapi: 3.0.3
info:
  title: T
  version: 1.0.0
paths:
  /x:
    get:
      operationId: x
      responses:
        '200':
          description: ok
          content:
            application/json:
              schema:
                $ref: '#/components/schemas/Missing'
"
  case parse_resolved(spec) {
    // nolint: thrown_away_error -- this test asserts on the failure-mode shape, not the diagnostic payload
    Error(_) -> should.be_true(True)
    Ok(_) -> should.fail()
  }
}

pub fn parse_resolved_detects_circular_ref_test() {
  let spec =
    "openapi: 3.0.3
info:
  title: C
  version: 1.0.0
paths: {}
components:
  schemas:
    A:
      type: object
      properties:
        next:
          $ref: '#/components/schemas/A'
"
  case parse_resolved(spec) {
    // nolint: thrown_away_error -- this test asserts on the failure-mode shape, not the diagnostic payload
    Error(_) -> should.be_true(True)
    Ok(_) -> should.fail()
  }
}

pub fn parse_string_lenient_accepts_missing_ref_test() {
  let spec =
    "openapi: 3.0.3
info:
  title: T
  version: 1.0.0
paths: {}
components:
  schemas:
    A:
      $ref: '#/components/schemas/Missing'
"
  case oaspec.parse_string(spec) {
    Ok(_) -> should.be_true(True)
    // nolint: thrown_away_error -- the structural parser must accept this spec; the test fails the suite if a diagnostic is surfaced
    Error(_) -> should.fail()
  }
}

pub fn parse_resolved_accepts_well_formed_spec_test() {
  let spec =
    "openapi: 3.0.3
info:
  title: T
  version: 1.0.0
paths:
  /things:
    get:
      operationId: listThings
      responses:
        '200':
          description: ok
          content:
            application/json:
              schema:
                $ref: '#/components/schemas/Thing'
components:
  schemas:
    Thing:
      type: object
      properties:
        id:
          type: string
"
  case parse_resolved(spec) {
    Ok(_) -> should.be_true(True)
    // nolint: thrown_away_error -- a well-formed spec must round-trip cleanly; the test fails the suite on any diagnostic
    Error(_) -> should.fail()
  }
}
