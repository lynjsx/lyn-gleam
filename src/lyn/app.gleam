//// Lyn-Gleam App Orchestrator:
//// Full request lifecycle (Session, Auth, Studio, HMR, SQL Profiler, Middleware,
//// RPC, Admin, Live, Browser Runtime, Static Files, Incremental `.lyngl` Refresh,
//// REST Endpoints, SSR Pages, Security Headers) + Native BEAM TCP Server.

import gleam/bool
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import lyn/admin.{type AdminConfig}
import lyn/auth
import lyn/batteries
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
import lyn/middleware.{type Middleware}
import lyn/project.{type ProjectConfig}
import lyn/routing.{type RouteTable}
import lyn/rpc.{type RouteAttrs}
import lyn/runtime
import lyn/server.{type ServerHandle}
import lyn/studio.{type StudioConfig}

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
  let _ = env.load(cfg.root_dir <> "/.env")
  let prof_id = dev.profiler_new()
  let pub_abs = project.resolve_path(cfg.root_dir, cfg.public_dir)
  let st =
    AppState(
      id: id,
      config: cfg,
      routes: routing.new_table(),
      middlewares: [],
      hot_mode: False,
      studio_enabled: False,
      studio_cfg: studio.StudioConfig(
        profiler_id: prof_id,
        admin_prefix: "/_lyn/admin",
        allowed_hosts: [],
      ),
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

/// Boot a project (runs generic `boot_module` from `lyn.json` if present, then compiles `.lyngl` files).
pub fn boot(app_id: String) -> Result(Nil, String) {
  let st = load(app_id)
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
  case project.refresh(app_id, st.config, st.routes, force) {
    Error(errs) -> Error(errs)
    Ok(#(new_routes, changed)) -> {
      case changed {
        True -> save(AppState(..st, routes: new_routes))
        False -> Nil
      }
      Ok(changed)
    }
  }
}

/// H-01/H-02: Enable hot dev mode (refused in production!).
pub fn hot(app_id: String) -> Result(Nil, String) {
  case env.is_production() {
    True -> Error("App.hot() refused in production environment (H-01/H-02)")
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
      Error("App.enable_studio() refused in production environment (H-01/H-02)")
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

/// Enable Application Admin Console at `/_lyn/admin` (fail-closed in production!).
pub fn enable_admin(app_id: String, title: String) -> Nil {
  let st = load(app_id)
  let ac =
    admin.AdminConfig(
      prefix: "/_lyn/admin",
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

pub fn use_middleware(app_id: String, mw: Middleware) -> Nil {
  let st = load(app_id)
  save(AppState(..st, middlewares: list.append(st.middlewares, [mw])))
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
      st.config.boot_module,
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
      st.config.boot_module,
    )
  save(AppState(..st, routes: r2))
}

// ============================================================================
// Full HTTP Request Lifecycle
// ============================================================================

pub fn handle(app_id: String, req: Request) -> Response {
  let t0 = ffi.now_ms()
  // Reset per-request context, page meta, and SQL query capture
  runtime.page_begin_request(req.path, req.host)
  db.start_query_capture()

  // Session + Auth user resolution
  let _ = auth.session_start(req)
  admin.end_quick_session(req)
  let _ = auth.authenticate_from_request(req)

  let st0 = load(app_id)
  let path = html.canonical_path(req.path)
  let nonce = case st0.csp_nonce_enabled {
    True -> crypto.random_hex(16)
    False -> ""
  }

  let #(res_raw, kind, handler_name) = dispatch_inner(st0, req, path, nonce)

  // Attach pending session cookie (H-11) & security headers (H-05)
  let res1 = auth.apply_pending_cookie(res_raw)
  let res2 = case st0.security_headers {
    True -> middleware.apply_security_headers(res1, req, nonce)
    False -> res1
  }

  // Record in dev profiler (skip studio polling noise)
  let queries = db.stop_query_capture()
  let dur = int.max(0, ffi.now_ms() - t0)
  case string.starts_with(path, "/_lyn/studio") || path == st0.hmr_path {
    True -> Nil
    False ->
      dev.profiler_record(
        st0.profiler_id,
        req,
        res2,
        dur,
        kind,
        handler_name,
        queries,
        "",
      )
  }
  res2
}

fn dispatch_inner(
  st: AppState,
  req: Request,
  path: String,
  nonce: String,
) -> #(Response, String, String) {
  // 1. Lyn Studio (`/_lyn/studio*`)
  case
    st.studio_enabled
    && { path == "/_lyn/studio" || string.starts_with(path, "/_lyn/studio/") }
  {
    True -> #(
      studio.handle(st.studio_cfg, st.config, st.routes, req),
      "studio",
      "studio",
    )
    False ->
      // 2. HMR Endpoint (`/_lyn/hmr`)
      case st.hot_mode && path == st.hmr_path {
        True ->
          case studio.refuse_request(st.studio_cfg, req) {
            Error(r) -> #(r, "hmr", "hmr:blocked")
            Ok(_) -> #(dev.hmr_response(st.hmr), "hmr", "hmr")
          }
        False ->
          // 3. Embedded Browser Runtime (`/_lyn/lyn.js`)
          case path == "/_lyn/lyn.js" {
            True -> #(runtime.handle_runtime_request(req), "runtime", "lyn.js")
            False ->
              // 4. Component Source Maps in dev (`/_lyn/map/<Comp>.js.map`)
              case st.hot_mode && string.starts_with(path, "/_lyn/map/") {
                True ->
                  case studio.refuse_visitor(st.studio_cfg, req) {
                    Error(r) -> #(r, "map", "sourcemap:blocked")
                    Ok(_) -> #(handle_sourcemap(path), "map", "sourcemap")
                  }
                False ->
                  // 5. Run global middleware stack around app handlers
                  #(
                    middleware.run(req, st.middlewares, fn(r) {
                      dispatch_app_core(st, r, path, nonce)
                    }),
                    classify_kind(st, path),
                    path,
                  )
              }
          }
      }
  }
}

fn classify_kind(st: AppState, path: String) -> String {
  case path == st.rpc_path {
    True -> "rpc"
    False ->
      case path == st.live_path {
        True -> "live"
        False ->
          case
            st.admin_enabled
            && {
              path == st.admin_cfg.prefix
              || string.starts_with(path, st.admin_cfg.prefix <> "/")
            }
          {
            True -> "admin"
            False ->
              case string.starts_with(path, "/api/") {
                True -> "api"
                False -> "page"
              }
          }
      }
  }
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
          case
            st0.admin_enabled
            && {
              path == st0.admin_cfg.prefix
              || string.starts_with(path, st0.admin_cfg.prefix <> "/")
            }
          {
            True -> admin.handle(st0.admin_cfg, req)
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
                  let #(st, errors) = case st0.hot_mode {
                    False -> #(st0, [])
                    True ->
                      case refresh_pages(st0.id, False) {
                        Ok(_) -> #(load(st0.id), [])
                        Error(errs) -> #(st0, errs)
                      }
                  }
                  use <- bool.lazy_guard(errors != [], fn() {
                    dev.render_error_page(
                      project.format_compile_errors(errors),
                      req,
                      [],
                    )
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

/// Start native BEAM concurrent `gen_tcp` HTTP/1.1 server for this App.
pub fn serve(
  app_id: String,
  host: String,
  port: Int,
) -> Result(ServerHandle, String) {
  case boot(app_id) {
    Error(e) -> Error(e)
    Ok(_) -> server.start(host, port, fn(req) { handle(app_id, req) })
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
