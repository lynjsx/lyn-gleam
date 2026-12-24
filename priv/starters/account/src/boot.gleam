//// Runs when the app starts, before the first request (lyn.json's "bootstrap").

import accounts
import lyn/app
import lyn/http
import lyn/json.{JBool, JObj}
import lyn/permissions
import lyn/rpc
{{modules}}
/// The database of lyn.json opens by itself on the first query; `lyngl migrate` makes its
/// tables. What else an app needs from the start belongs here: endpoints, sign-in, jobs,
/// permissions.
pub fn boot(app_id: String, _project_dir: String) -> Nil {
  accounts.register()
{{register}}
  // What a role may do. Everybody who signs up is a member
  permissions.define_role("admin", ["*"])
  permissions.define_role("member", [])

  let open = rpc.empty_attrs()
  app.add_endpoint(app_id, "GET", "/api/health", "health", open, [], health)
}

fn health(_req, _params) -> http.Response {
  http.response_json(JObj([#("ok", JBool(True))]), 200)
}
