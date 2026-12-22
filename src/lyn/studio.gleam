//// Lyn Studio (`/_lyn/studio` & `/_lyn/studio/api/*`, H-01 Loopback + Cross-Site Guard).

import gleam/list
import gleam/result
import gleam/string
import lyn/admin
import lyn/auth
import lyn/batteries
import lyn/db
import lyn/dev
import lyn/env
import lyn/ffi
import lyn/graph
import lyn/html
import lyn/http.{type Request, type Response}
import lyn/json.{JArr, JBool, JInt, JObj, JStr}
import lyn/project.{type ProjectConfig}
import lyn/routing.{type RouteTable}
import lyn/rpc
import lyn/runtime
import lyn/visitor

pub type StudioConfig {
  StudioConfig(
    profiler_id: String,
    admin_prefix: String,
    allowed_hosts: List(String),
  )
}

/// H-01: Studio and hot reload are for the developer at this computer: never in
/// production, not over the network, not for a page of another site, and not under a
/// foreign name that points here (DNS rebinding).
pub fn refuse_request(
  cfg: StudioConfig,
  req: Request,
) -> Result(Nil, Response) {
  case refuse_visitor(cfg, req), http.is_cross_site(req) {
    Ok(_), True -> Error(http.response_text("Cross-site request refused", 403))
    checked, _ -> checked
  }
}

/// The same without a look at which site asks: a debugger that fetches a source map
/// doesn't ask as one of our pages.
pub fn refuse_visitor(
  cfg: StudioConfig,
  req: Request,
) -> Result(Nil, Response) {
  let host = http.host_name(req)
  let local_name =
    admin.is_local_name(host) || list.contains(cfg.allowed_hosts, host)
  let problem = case env.is_production() {
    True -> "Lyn Studio is off in production"
    False ->
      case visitor.is_local(req), local_name {
        False, _ ->
          "Lyn's development tools answer only this computer"
          <> visitor.reason(req)
        _, False -> "Open Lyn Studio at localhost"
        True, True -> ""
      }
  }
  case problem {
    "" -> Ok(Nil)
    p -> Error(http.response_text(p, 403))
  }
}

pub fn handle(
  cfg: StudioConfig,
  project_cfg: ProjectConfig,
  routes: RouteTable,
  req: Request,
) -> Response {
  case refuse_request(cfg, req) {
    Error(resp) -> resp
    Ok(_) -> {
      let path = html.canonical_path(req.path)
      let sub = case path == "/_lyn/studio" {
        True -> "/"
        False -> string.drop_start(path, 12)
      }
      case sub {
        "/" | "" -> render_studio_html(cfg)
        "/api/overview" -> handle_overview(cfg, routes)
        "/api/impersonation" -> handle_impersonation()
        "/api/routes" -> handle_routes(routes)
        // components, props, what renders what, and who reads or writes each context
        "/api/graph" -> http.response_json(graph.graph(project_cfg), 200)
        "/api/services" ->
          http.response_json(JObj([#("services", JArr([]))]), 200)
        "/api/requests" | "/api/profiler" ->
          http.response_json(
            JObj([
              #("entries", dev.profiler_entries_jval(cfg.profiler_id)),
              #("requests", dev.profiler_entries_jval(cfg.profiler_id)),
            ]),
            200,
          )
        "/api/profiler/clear" -> {
          dev.profiler_clear(cfg.profiler_id)
          http.response_json(JObj([#("ok", JBool(True))]), 200)
        }
        "/api/db/tables" -> handle_db_tables()
        "/api/ui/catalog" ->
          http.response_json(
            JObj([
              #(
                "components",
                JArr(
                  list.map(batteries.uikit_list(), fn(u) {
                    JObj([
                      #("name", JStr(u.0)),
                      #("category", JStr(u.1)),
                      #("description", JStr(u.2)),
                    ])
                  }),
                ),
              ),
            ]),
            200,
          )
        "/api/diagnostics" ->
          http.response_json(
            JObj([#("ok", JBool(True)), #("diagnostics", JArr([]))]),
            200,
          )
        "/api/queue" -> http.response_json(batteries.queue_status(), 200)
        "/api/schedule" ->
          http.response_json(
            JObj([#("tasks", batteries.schedule_list_jval())]),
            200,
          )
        "/api/env" -> {
          let pairs =
            list.map(env.masked_all(), fn(p) {
              JObj([#("key", JStr(p.0)), #("value", JStr(p.1))])
            })
          http.response_json(JObj([#("env", JArr(pairs))]), 200)
        }
        _ ->
          http.response_json(
            JObj([#("error", JStr("Studio endpoint not found"))]),
            404,
          )
      }
    }
  }
}

fn render_studio_html(cfg: StudioConfig) -> Response {
  let path = ffi.priv_dir() <> "/ui/studio.html"
  // the component graph's view is one file shared by every Lyn port
  let graph_js =
    ffi.read_file_utf8(ffi.priv_dir() <> "/ui/studio-graph.js")
    |> result.unwrap("")
  let body = case ffi.read_file_utf8(path) {
    Ok(s) ->
      s
      |> string.replace("{{ADMIN_URL}}", html.escape(cfg.admin_prefix))
      |> string.replace("{{CSRF_TOKEN}}", html.escape(auth.csrf_token()))
      |> string.replace(
        "</body>",
        "<script>\n" <> graph_js <> "</script>\n</body>",
      )
    Error(_) ->
      "<!doctype html><html><body><h1>Lyn-Gleam Studio</h1></body></html>"
  }
  http.response_html(body, 200)
}

fn handle_impersonation() -> Response {
  let u = auth.strip_password(auth.user())
  http.response_json(
    JObj([
      #("currentUser", u),
      #("isImpersonating", JBool(False)),
      #("accounts", JArr([])),
    ]),
    200,
  )
}

fn handle_overview(cfg: StudioConfig, routes: RouteTable) -> Response {
  let rpcs = rpc.all()
  let comp_names = runtime.component_all_names()
  let interactive_cnt =
    list.count(comp_names, fn(n) {
      case runtime.component_get(n) {
        Ok(c) -> c.is_interactive
        Error(_) -> False
      }
    })
  let total_comps = list.length(comp_names)
  let static_cnt = total_comps - interactive_cnt
  let tables_cnt = case db.is_connected() {
    False -> 0
    True ->
      db.scalar_int(
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
        [],
        0,
      )
  }
  let entries = dev.profiler_entries(cfg.profiler_id)
  let recent_errs =
    list.count(entries, fn(e) { e.status >= 500 || e.error != "" })
  let env_obj = JObj(list.map(env.masked_all(), fn(p) { #(p.0, JStr(p.1)) }))
  http.response_json(
    JObj([
      #("framework", JStr("Lyn-Gleam")),
      #("runtime", JStr("Erlang/OTP " <> ffi.otp_release())),
      #("gleamVersion", JStr("Erlang/OTP " <> ffi.otp_release())),
      #("swiftVersion", JStr("Erlang/OTP " <> ffi.otp_release())),
      #("phpVersion", JStr("Erlang/OTP " <> ffi.otp_release())),
      #("navigation", JStr(routes.navigation_mode)),
      #("root", JStr(ffi.cwd())),
      #("pages", JInt(list.length(routes.pages))),
      #("pagesCount", JInt(list.length(routes.pages))),
      #("endpoints", JInt(list.length(routes.endpoints))),
      #("endpointsCount", JInt(list.length(routes.endpoints))),
      #("rpcs", JInt(list.length(rpcs))),
      #("serverFunctionsCount", JInt(list.length(rpcs))),
      #("componentsCount", JInt(total_comps)),
      #("interactiveComponentsCount", JInt(interactive_cnt)),
      #("staticComponentsCount", JInt(static_cnt)),
      #("filesCount", JInt(total_comps)),
      #("refreshMs", JInt(1)),
      #("adminUrl", JStr(cfg.admin_prefix)),
      #("dbConnected", JBool(db.is_connected())),
      #("dbDriver", JStr("sqlite3 (WAL)")),
      #("tablesCount", JInt(tables_cnt)),
      #("requestsCaptured", JInt(list.length(entries))),
      #("recentRequests", JInt(list.length(entries))),
      #("recentErrors", JInt(recent_errs)),
      #("schedules", JInt(list.length(batteries.schedule_list()))),
      #("env", env_obj),
    ]),
    200,
  )
}

fn handle_routes(routes: RouteTable) -> Response {
  let pages =
    list.map(routes.pages, fn(p) {
      JObj([
        #("method", JStr("GET")),
        #("path", JStr(p.pattern)),
        #("component", JStr(p.component_name)),
        #("sourceFile", JStr(p.source_file)),
      ])
    })
  let eps =
    list.map(routes.endpoints, fn(e) {
      JObj([
        #("method", JStr(e.method)),
        #("path", JStr(e.pattern)),
        #("name", JStr(e.name)),
        #("sourceFile", JStr(e.source_file)),
      ])
    })
  let rpcs =
    list.map(rpc.all(), fn(r) {
      JObj([
        #("method", JStr("POST")),
        #("path", JStr("/_lyn/rpc")),
        #("name", JStr(r.name)),
        #("sourceFile", JStr(r.source_file)),
      ])
    })
  http.response_json(
    JObj([
      #("pages", JArr(pages)),
      #("endpoints", JArr(eps)),
      #("rpcs", JArr(rpcs)),
      #("serverFunctions", JArr(rpcs)),
    ]),
    200,
  )
}

fn handle_db_tables() -> Response {
  case db.is_connected() {
    False -> http.response_json(JObj([#("tables", JArr([]))]), 200)
    True ->
      case
        db.query(
          "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name ASC",
          [],
        )
      {
        Error(e) -> http.response_json(JObj([#("error", JStr(e))]), 500)
        Ok(rows) -> {
          let tables =
            list.map(rows, fn(r) {
              let tname = json.get_str(r, "name", "")
              let cnt = case db.safe_ident(tname) {
                Ok(safe) ->
                  db.scalar_int("SELECT COUNT(*) FROM " <> safe, [], 0)
                Error(_) -> 0
              }
              JObj([#("name", JStr(tname)), #("rows", JInt(cnt))])
            })
          http.response_json(JObj([#("tables", JArr(tables))]), 200)
        }
      }
  }
}
