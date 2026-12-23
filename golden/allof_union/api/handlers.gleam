//// Implement these handler functions. This file is emitted once
//// by `oaspec generate` and skipped on subsequent runs, so your
//// edits survive regeneration. Router wiring lives in
//// `handlers_generated.gleam`, which delegates here.

import api/request_types
import api/response_types

/// Application state passed to every handler.
/// Add fields here for DB connections, config, loggers, etc. Construct a value of this type in your `main` and pass it to `router.route` as the first argument.
pub type State {
  State
}

pub fn list_shapes(state: State) -> response_types.ListShapesResponse {
  let _ = state
  panic as "unimplemented: list_shapes"
}

pub fn add_shape(
  state: State,
  req: request_types.AddShapeRequest,
) -> response_types.AddShapeResponse {
  let _ = state
  let _ = req
  panic as "unimplemented: add_shape"
}

pub fn receive_webhook(
  state: State,
  req: request_types.ReceiveWebhookRequest,
) -> response_types.ReceiveWebhookResponse {
  let _ = state
  let _ = req
  panic as "unimplemented: receive_webhook"
}
