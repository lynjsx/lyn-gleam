//// Lyn-Gleam App Orchestrator:
//// Full request lifecycle (Session, Auth, Studio, HMR, SQL Profiler, Middleware,
//// RPC, Admin, Live, Browser Runtime, Static Files, Incremental `.lyngl` Refresh,
//// REST Endpoints, SSR Pages, Security Headers) + Native BEAM TCP Server.

import gleam/bool
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import lyn/activity
import lyn/admin.{type AdminConfig}
import lyn/auth
import lyn/batteries
import lyn/config
import lyn/crud_rows
import lyn/crypto
import lyn/db
import lyn/dev.{type HmrState}
import lyn/env
import lyn/exact
import lyn/ffi
import lyn/html
import lyn/http.{type Request, type Response}
import lyn/json.{type JVal, JBool, JObj, JStr}
import lyn/lang.{type CompileError}
import lyn/mask
import lyn/middleware.{type Middleware}
import lyn/permissions
import lyn/profiler
import lyn/project.{type ProjectConfig}
import lyn/routing.{type RouteTable}
import lyn/rpc.{type RouteAttrs}
import lyn/runtime
import lyn/server.{type ServerHandle}
import lyn/studio.{type StudioConfig}
import lyn/trace
import lyn/visitor

pub type AppState {
  AppState(
    id: String,
    config: ProjectConfig,
    routes: RouteTable,
    middlewares: List(Middleware),
    hot_mode: Bool,
    studio_enabled: Bool,
    studio_cfg: StudioConfig,
    admin_enabled: Bool,
    admin_cfg: AdminConfig,
    hmr: HmrState,
    profiler_id: String,
    rpc_path: String,
    hmr_path: String,
    live_path: String,
    security_headers: Bool,
    csp_nonce_enabled: Bool,
    booted: Bool,
  )
}

const app_prefix = "lyn_app:"

/// Create a new App instance rooted at `root_dir`, loading `lyn.json` and `.env`.
pub fn create(root_dir: String) -> String {
  let id = "app_" <> crypto.random_hex(8)
  let cfg = project.load_config(root_dir)
  let cfg = case env.load_project(cfg.root_dir) {
    Ok(_) -> cfg
    Error(why) ->
      config.ProjectConfig(..cfg, stops: list.append(cfg.stops, [why]))
  }
  let cfg = use_database(cfg)
  crud_rows.ready()
  let prof_id = "prof_" <> crypto.random_hex(6)
  let pub_abs = project.resolve_path(cfg.root_dir, cfg.public_dir)
  let st =
    AppState(
      id: id,
      config: cfg,
      routes: routing.new_table(),
      middlewares: [],
      hot_mode: False,
      studio_enabled: False,
      studio_cfg: studio.default_config(prof_id),
      admin_enabled: False,
      admin_cfg: admin.default_config(),
      hmr: dev.hmr_new(cfg.root_dir, pub_abs),
      profiler_id: prof_id,
      rpc_path: "/_lyn/rpc",
      hmr_path: "/_lyn/hmr",
      live_path: "/_lyn/live",
      security_headers: True,
      csp_nonce_enabled: False,
      booted: False,
    )
  save(st)
  id
}

/// The database that opens on the first query when the bootstrap connects none: `DB_DSN`,
/// else lyn.json's `database`. Paths start at the project's folder.
fn use_database(cfg: ProjectConfig) -> ProjectConfig {
  let named = env.get("DB_DSN", "")
  let path = case named {
    "" -> cfg.database
    "sqlite:" <> path -> path
    other -> other
  }
  let foreign =
    named != ""
    && !string.starts_with(named, "sqlite:")
    && ffi.regex_match(named, "\\A[A-Za-z][A-Za-z0-9+.-]+:")
  case path, foreign {
    _, True -> {
      db.clear_default()
      let stop =
        "DB_DSN names a database that Lyn for Gleam has no driver for (only sqlite:<path>); connect to it in the bootstrap with a Gleam package instead"
      config.ProjectConfig(..cfg, stops: list.append(cfg.stops, [stop]))
    }
    "", _ -> {
      db.clear_default()
      cfg
    }
    ":memory:", _ -> {
      db.set_default(path)
      cfg
    }
    _, _ -> {
      db.set_default(config.resolve(cfg.root_dir, path))
      cfg
    }
  }
}

/// Starts a project: runs lyn.json's `bootstrap`, then compiles the `.lyngl` files.
pub fn boot(app_id: String) -> Result(Nil, String) {
  let st = load(app_id)
  use <- bool.guard(
    st.config.stops != [],
    Error(string.join(st.config.stops, "\n")),
  )
  case st.booted {
    True -> Ok(Nil)
    False -> {
      save(AppState(..st, booted: True))
      case project.load_project_boot(app_id, st.config) {
        Error(e) -> Error(e)
        Ok(_) ->
          case refresh_pages(app_id, True) {
            Ok(_) -> Ok(Nil)
            Error(errs) -> Error(project.format_compile_errors(errs))
          }
      }
    }
  }
}

pub fn load(app_id: String) -> AppState {
  case ffi.kv_get(app_prefix <> app_id) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> panic as { "Unknown Lyn App ID: " <> app_id }
  }
}

pub fn save(st: AppState) -> Nil {
  ffi.kv_put(app_prefix <> st.id, st)
}

pub fn config(app_id: String) -> ProjectConfig {
  load(app_id).config
}

pub fn routes(app_id: String) -> RouteTable {
  load(app_id).routes
}

pub fn profiler_id(app_id: String) -> String {
  load(app_id).profiler_id
}

/// Compile / refresh all `.lyngl` files into the app's RouteTable.
pub fn refresh_pages(
  app_id: String,
  force: Bool,
) -> Result(Bool, List(CompileError)) {
  let st = load(app_id)
  let started = ffi.now_us()
  case project.refresh(app_id, st.config, st.routes, force) {
    Error(errs) -> Error(errs)
    Ok(#(new_routes, changed)) -> {
      case changed {
        True -> {
          profiler.record_compile(
            st.profiler_id,
            ffi.now_us() - started,
            list.length(project.facts(st.config.root_dir).files),
          )
          save(AppState(..st, routes: new_routes))
        }
        False -> Nil
      }
      Ok(changed)
    }
  }
}

fn why_so() -> String {
  case env.unknown_stage() {
    Ok(note) -> ": " <> note
    Error(_) -> ""
  }
}

/// H-01/H-02: Enable hot dev mode (refused in production!).
pub fn hot(app_id: String) -> Result(Nil, String) {
  case env.is_production() {
    True ->
      Error(
        "App.hot() refused in production environment (H-01/H-02)" <> why_so(),
      )
    False -> {
      let st = load(app_id)
      save(AppState(..st, hot_mode: True))
      Ok(Nil)
    }
  }
}

/// H-01/H-02: Enable Lyn Studio at `/_lyn/studio` (refused in production!).
pub fn enable_studio(app_id: String) -> Result(Nil, String) {
  case env.is_production() {
    True ->
      Error(
        "App.enable_studio() refused in production environment (H-01/H-02)"
        <> why_so(),
      )
    False -> {
      let st = load(app_id)
      let sc =
        studio.StudioConfig(
          ..st.studio_cfg,
          admin_prefix: case st.admin_enabled {
            True -> st.admin_cfg.prefix
            False -> ""
          },
        )
      let ac = admin.AdminConfig(..st.admin_cfg, studio_url: "/_lyn/studio")
      save(AppState(..st, studio_enabled: True, studio_cfg: sc, admin_cfg: ac))
      Ok(Nil)
    }
  }
}

/// Who may open Studio, instead of "only this computer". In production Studio is off
/// unless `in_production` is True, and the guard then decides alone.
pub fn guard_studio(
  app_id: String,
  guard: fn(Request) -> Bool,
  in_production: Bool,
) -> Nil {
  let st = load(app_id)
  let sc =
    studio.StudioConfig(
      ..st.studio_cfg,
      guard: Some(guard),
      in_production: in_production,
    )
  save(
    AppState(
      ..st,
      studio_enabled: st.studio_enabled || in_production,
      studio_cfg: sc,
    ),
  )
}

/// Names that Studio and hot reloading answer to, besides localhost, IP addresses and
/// those in LYN_STUDIO_HOSTS.
pub fn allow_studio_hosts(app_id: String, names: List(String)) -> Nil {
  let st = load(app_id)
  let sc = studio.StudioConfig(..st.studio_cfg, allowed_hosts: names)
  save(AppState(..st, studio_cfg: sc))
}

/// Enable Application Admin Console at `/_lyn/admin` (fail-closed in production!).
pub fn enable_admin(app_id: String, title: String) -> Nil {
  let st = load(app_id)
  let ac =
    admin.AdminConfig(
      ..st.admin_cfg,
      title: title,
      studio_url: case st.studio_enabled {
        True -> "/_lyn/studio"
        False -> ""
      },
    )
  let sc = studio.StudioConfig(..st.studio_cfg, admin_prefix: ac.prefix)
  save(AppState(..st, admin_enabled: True, admin_cfg: ac, studio_cfg: sc))
}

pub fn configure_admin(app_id: String, cfg: AdminConfig) -> Nil {
  let st = load(app_id)
  let sc = studio.StudioConfig(..st.studio_cfg, admin_prefix: cfg.prefix)
  save(AppState(..st, admin_enabled: True, admin_cfg: cfg, studio_cfg: sc))
}

/// Where the Admin Console is.
pub fn admin_prefix(app_id: String) -> String {
  load(app_id).admin_cfg.prefix
}

pub fn use_middleware(app_id: String, mw: Middleware) -> Nil {
  let st = load(app_id)
  let all = list.append(st.middlewares, [mw])
  let sc = studio.StudioConfig(..st.studio_cfg, middlewares: all)
  save(AppState(..st, middlewares: all, studio_cfg: sc))
}

pub fn enable_csp_nonce(app_id: String, enabled: Bool) -> Nil {
  let st = load(app_id)
  save(AppState(..st, csp_nonce_enabled: enabled))
}

pub fn add_endpoint(
  app_id: String,
  method: String,
  pattern: String,
  name: String,
  attrs: RouteAttrs,
  param_types: List(#(String, String)),
  handler: fn(Request, List(#(String, JVal))) -> Response,
) -> Nil {
  let st = load(app_id)
  let r2 =
    routing.add_endpoint(
      st.routes,
      method,
      pattern,
      name,
      attrs,
      param_types,
      handler,
      st.config.bootstrap,
    )
  save(AppState(..st, routes: r2))
}

pub fn add_page(
  app_id: String,
  pattern: String,
  component_name: String,
  layouts: List(String),
  attrs: RouteAttrs,
) -> Nil {
  let st = load(app_id)
  let r2 =
    routing.add_page(
      st.routes,
      pattern,
      component_name,
      layouts,
      attrs,
      [],
      [],
      st.config.bootstrap,
    )
  save(AppState(..st, routes: r2))
}

// ============================================================================
// Full HTTP Request Lifecycle
// ============================================================================

pub fn handle(app_id: String, req: Request) -> Response {
  let started = ffi.now_us()
  // Reset per-request context, page meta, and SQL query capture
  runtime.page_begin_request(req.path, req.host)
  trace.start()
  permissions.begin_request()
  auth.begin_request()
  // (for Studio's profiler and the error page, which production doesn't have)
  case env.is_production() {
    True -> Nil
    False -> db.start_query_capture()
  }

  let st = load(app_id)
  let path = html.canonical_path(req.path)
  let nonce = case st.csp_nonce_enabled {
    True -> crypto.random_hex(16)
    False -> ""
  }

  let answer = fn() {
    // The session. Who the visitor is, is asked for by what wants to know (`auth.user`)
    let _ = auth.session_start(req)
    admin.end_quick_session(st.admin_cfg, req)
    // Attach pending session cookie (H-11) & security headers (H-05)
    let res = dispatch_inner(st, req, path, nonce) |> auth.apply_pending_cookie
    case st.security_headers {
      True -> middleware.apply_security_headers(res, req, nonce)
      False -> res
    }
  }
  // In production the server answers a crash with a plain 500, and logs it. While
  // developing, the page says what happened.
  let res = case env.is_production() {
    True -> answer()
    False ->
      case ffi.attempt(answer) {
        Ok(res) -> res
        Error(message) -> {
          let message = dev.told(message)
          ffi.write_stderr(
            "[lyn] "
            <> req.method
            <> " "
            <> mask.secrets(req.path)
            <> " failed: "
            <> message
            <> "\n",
          )
          trace.failed(message)
          dev.failed(req, message, db.captured_queries())
          |> middleware.apply_security_headers(req, nonce)
        }
      }
  }

  let queries = db.stop_query_capture()
  case is_tool_path(st, path) {
    True -> Nil
    False ->
      profiler.record(st.profiler_id, req, res, ffi.now_us() - started, queries)
  }
  res
}

/// Requests of the tools themselves would push the app's own out of the profiler.
fn is_tool_path(st: AppState, path: String) -> Bool {
  is_under(path, "/_lyn/studio")
  || { st.admin_enabled && is_under(path, st.admin_cfg.prefix) }
  || path == st.hmr_path
  || path == "/_lyn/lyn.js"
  || string.starts_with(path, "/_lyn/map/")
}

fn is_under(path: String, prefix: String) -> Bool {
  prefix != "" && { path == prefix || string.starts_with(path, prefix <> "/") }
}

fn dispatch_inner(
  st: AppState,
  req: Request,
  path: String,
  nonce: String,
) -> Response {
  // 1. Lyn Studio (`/_lyn/studio*`)
  use <- bool.lazy_guard(
    st.studio_enabled && is_under(path, "/_lyn/studio"),
    fn() {
      studio.handle(st.studio_cfg, st.config, up_to_date(st).0.routes, req)
    },
  )
  // 2. HMR Endpoint (`/_lyn/hmr`)
  use <- bool.lazy_guard(st.hot_mode && path == st.hmr_path, fn() {
    let own_page =
      !http.is_cross_site(req)
      && !visitor.is_cross_site(req)
      && !visitor.has_foreign_origin(req)
    case refuse_elsewhere(st.studio_cfg.allowed_hosts, req), own_page {
      Error(why), _ -> http.response_text(why, 403)
      _, False -> http.response_text("Cross-site request refused", 403)
      _, True -> dev.hmr_response(st.hmr)
    }
  })
  // 3. Embedded Browser Runtime (`/_lyn/lyn.js`)
  use <- bool.lazy_guard(path == "/_lyn/lyn.js", fn() {
    runtime.handle_runtime_request(req)
  })
  // 4. Component Source Maps in dev (`/_lyn/map/<Comp>.js.map`). A debugger that fetches
  // one doesn't ask as one of our pages, so which site asks doesn't count.
  use <- bool.lazy_guard(
    st.hot_mode && string.starts_with(path, "/_lyn/map/"),
    fn() {
      case refuse_elsewhere(st.studio_cfg.allowed_hosts, req) {
        Error(why) -> http.response_text(why, 403)
        Ok(_) -> handle_sourcemap(path)
      }
    },
  )
  // 5. Run global middleware stack around app handlers
  middleware.run(req, st.middlewares, fn(r) {
    dispatch_app_core(st, r, path, nonce)
  })
}

/// Hot reloading tells when a file changes, and a source map shows the code: only to the
/// developer at this computer, whatever Studio's guard says.
fn refuse_elsewhere(
  extra_hosts: List(String),
  req: Request,
) -> Result(Nil, String) {
  let allowed = studio.allowed_hosts(extra_hosts)
  use <- bool.guard(
    env.is_production(),
    Error("Lyn's development tools are off in production"),
  )
  use <- bool.guard(
    !visitor.is_local(req),
    Error(
      "Lyn's development tools answer only this computer" <> visitor.reason(req),
    ),
  )
  use <- bool.guard(
    result.is_error(visitor.check_host(req, allowed, True)),
    Error("Lyn's development tools answer only at localhost"),
  )
  Ok(Nil)
}

fn dispatch_app_core(
  st0: AppState,
  req: Request,
  path: String,
  nonce: String,
) -> Response {
  // 5a. RPC Endpoint (`/_lyn/rpc`)
  case path == st0.rpc_path {
    True -> rpc.handle(req)
    False ->
      // 5b. Realtime Live Endpoint (`/_lyn/live`)
      case path == st0.live_path {
        True -> batteries.live_handle(req)
        False ->
          // 5c. Application Admin Console (`/_lyn/admin*`)
          case st0.admin_enabled && is_under(path, st0.admin_cfg.prefix) {
            True ->
              admin.handle(
                st0.admin_cfg,
                st0.config,
                up_to_date(st0).0.routes,
                req,
              )
            False -> {
              // 5d. Static files from `public/` (H-10 traversal/dotfile/symlink hardened)
              let pub_abs =
                project.resolve_path(st0.config.root_dir, st0.config.public_dir)
              case
                http.serve_static_file(req.path, pub_abs, req.method == "HEAD")
                |> result.lazy_or(fn() {
                  case req.method == "GET" {
                    True -> batteries.storage_response(req)
                    False -> Error(Nil)
                  }
                })
              {
                Ok(resp) -> resp
                Error(_) -> {
                  // 5e. Hot mode: changed `.lyngl` files compile again; errors are shown
                  let #(st, errors) = up_to_date(st0)
                  use <- bool.lazy_guard(errors != [], fn() {
                    dev.failed(req, project.format_compile_errors(errors), [])
                  })
                  // 5f. REST Endpoints
                  case routing.handle_endpoint(st.routes, req) {
                    Ok(resp) -> resp
                    Error(_) -> {
                      // 5g. SSR Pages
                      let hmr_url = case st.hot_mode {
                        True -> st.hmr_path
                        False -> ""
                      }
                      routing.handle_page(
                        st.routes,
                        req,
                        hmr_url,
                        st.rpc_path,
                        nonce,
                      )
                    }
                  }
                }
              }
            }
          }
      }
  }
}

/// While developing, changed `.lyngl` files compile again before they are used. With a
/// mistake in one, what compiled last stays.
fn up_to_date(st: AppState) -> #(AppState, List(CompileError)) {
  case st.hot_mode {
    False -> #(st, [])
    True ->
      case refresh_pages(st.id, False) {
        Ok(_) -> #(load(st.id), [])
        Error(errs) -> #(st, errs)
      }
  }
}

fn handle_sourcemap(path: String) -> Response {
  let name =
    path
    |> exact.drop_start(10)
    |> exact.replace(".js.map", "")
  case runtime.component_get(name) {
    Ok(entry) if entry.source_map != "" ->
      http.response_text(entry.source_map, 200)
      |> http.set_header("Content-Type", "application/json; charset=utf-8")
      |> http.set_header("Cache-Control", "no-store")
    _ ->
      http.response_json(JObj([#("error", JStr("Source map not found"))]), 404)
  }
}

/// Removes the folders for temporary files of servers that were killed.
@external(erlang, "lyn_temp_ffi", "sweep")
fn sweep_folders() -> Nil

/// Start native BEAM concurrent `gen_tcp` HTTP/1.1 server for this App.
pub fn serve(
  app_id: String,
  host: String,
  port: Int,
) -> Result(ServerHandle, String) {
  case boot(app_id) {
    Error(e) -> Error(e)
    Ok(_) -> {
      let st = load(app_id)
      // (what Studio's Activity tab shows: mails and runs of tasks, in development only)
      case st.studio_enabled {
        True -> activity.start(st.config)
        False -> activity.keep_in(st.config)
      }
      sweep_folders()
      server.start(host, port, fn(req) { handle(app_id, req) })
    }
  }
}

/// Convenience helper for RPC success / error responses.
pub fn ok_json(v: JVal) -> Result(JVal, #(Int, String)) {
  Ok(v)
}

pub fn err_rpc(status: Int, msg: String) -> Result(JVal, #(Int, String)) {
  Error(#(status, msg))
}

pub fn ok_flag() -> JVal {
  JObj([#("ok", JBool(True))])
}
