//// Runs when the app starts, before the first request (lyn.json's "bootstrap").

import items
import lyn/app
import lyn/http
import lyn/json.{JBool, JObj}
import lyn/rpc

/// The database of lyn.json opens by itself on the first query; `lyngl migrate` makes its
/// tables.
pub fn boot(app_id: String, _project_dir: String) -> Nil {
  let open = rpc.empty_attrs()
  app.add_endpoint(app_id, "GET", "/api/health", "health", open, [], health)
  items.register(app_id)
}

fn health(_req, _params) -> http.Response {
  http.response_json(JObj([#("ok", JBool(True))]), 200)
}
