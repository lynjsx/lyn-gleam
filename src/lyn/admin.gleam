//// Application Admin Console (`/_lyn/admin` & `/_lyn/admin/api/*`, Fail-Closed in Production, RBAC, Groups, Tables, Charts, Actions, Forms).

import gleam/int
import gleam/list
import gleam/string
import lyn/auth
import lyn/crypto
import lyn/env
import lyn/exact
import lyn/ffi
import lyn/html
import lyn/http.{type Request, type Response}
import lyn/json.{type JVal, JArr, JBool, JInt, JNull, JObj, JStr}
import lyn/permissions
import lyn/visitor

pub type AdminGroup {
  AdminGroup(name: String, icon: String, order: Int, description: String)
}

pub type AdminPanel {
  AdminPanel(
    id: String,
    group: String,
    panel_type: String,
    title: String,
    description: String,
    order: Int,
    columns: List(String),
    permission: String,
    danger: Bool,
    confirm: String,
    handler: fn(JVal, Request) -> Result(JVal, String),
  )
}

pub type AdminConfig {
  AdminConfig(prefix: String, title: String, studio_url: String)
}

const groups_key = "admin:groups"

const panels_key = "admin:panels"

pub fn reset() -> Nil {
  ffi.kv_put(groups_key, [])
  ffi.kv_put(panels_key, [])
  ffi.kv_del(accounts_key)
}

pub fn default_config() -> AdminConfig {
  AdminConfig(prefix: "/_lyn/admin", title: "Admin Console", studio_url: "")
}

pub fn group(
  name: String,
  icon: String,
  order: Int,
  description: String,
) -> Nil {
  let cur: List(AdminGroup) = case ffi.kv_get(groups_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
  let filtered = list.filter(cur, fn(g) { g.name != name })
  let next =
    list.sort(
      [AdminGroup(name, icon, order, description), ..filtered],
      fn(a, b) { int.compare(a.order, b.order) },
    )
  ffi.kv_put(groups_key, next)
}

pub fn register(panel: AdminPanel) -> Nil {
  let cur: List(AdminPanel) = case ffi.kv_get(panels_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
  let filtered = list.filter(cur, fn(p) { p.id != panel.id })
  let next =
    list.sort([panel, ..filtered], fn(a, b) { int.compare(a.order, b.order) })
  ffi.kv_put(panels_key, next)
}

pub fn all_groups() -> List(AdminGroup) {
  case ffi.kv_get(groups_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
}

pub fn all_panels() -> List(AdminPanel) {
  case ffi.kv_get(panels_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
}

/// How the console signs people in with the app's own accounts.
pub type Accounts {
  Accounts(
    /// Checks a login and password.
    attempt: fn(String, String) -> Result(JVal, Nil),
    /// The accounts offered for one-click sign-in while developing.
    admins: fn() -> List(JVal),
    /// Makes this account the visitor's user, as the app's own sign-in does.
    sign_in: fn(JVal) -> Nil,
  )
}

const accounts_key = "admin:accounts"

/// In the session: how the visitor signed in to the console, and the account's id.
const signed_in_key = "_lyn_admin"

const by_password = "password:"

/// By the quick sign-in, which asks for no password.
const by_click = "quick:"

const env_session_key = "_lyn_admin_env"

/// The account of the settings: LYN_ADMIN_PASSWORD (10 characters or more) and
/// LYN_ADMIN_USER, `admin` when that isn't set.
fn env_account() -> Result(#(String, String), Nil) {
  let name = case env.get("LYN_ADMIN_USER", "") {
    "" -> "admin"
    n -> n
  }
  let password = env.get("LYN_ADMIN_PASSWORD", "")
  case exact.length(password) >= 10 {
    True -> Ok(#(name, password))
    False -> Error(Nil)
  }
}

/// Whether LYN_ADMIN_PASSWORD gives the console an account.
pub fn has_env_account() -> Bool {
  env_account() != Error(Nil)
}

/// In the session instead of a plain yes: another name or password ends it.
fn env_mark(account: #(String, String)) -> String {
  crypto.sha256_hex(
    int.to_string(exact.length(account.0))
    <> ":"
    <> account.0
    <> ":"
    <> account.1,
  )
}

/// The account of the settings is the user for this request only: it is in no table of
/// the app, and nobody on the app's own pages.
fn env_user() -> JVal {
  case env_account(), auth.session_get_str(env_session_key, "") {
    Ok(account), mark if mark != "" ->
      case crypto.constant_time_eq(mark, env_mark(account)) {
        True ->
          JObj([
            #("id", JStr("env-admin")),
            #("name", JStr(account.0)),
            #("role", JStr("admin")),
          ])
        False -> JNull
      }
    _, _ -> JNull
  }
}

/// The console's user: an administrator who signed in to the console in this session.
/// A user switched to inside the app doesn't count.
fn console_user() -> JVal {
  case env_user() {
    JNull -> {
      let u = auth.user()
      let id = json.get_str(u, "id", "")
      let mark = auth.session_get_str(signed_in_key, "")
      case id != "" && { mark == by_password <> id || mark == by_click <> id } {
        True -> u
        False -> JNull
      }
    }
    u -> {
      auth.set_user(u)
      u
    }
  }
}

/// Whether the console's user may see and run a panel. The account of the settings may
/// do everything.
fn may_use(panel: AdminPanel) -> Bool {
  panel.permission == ""
  || env_user() != JNull
  || permissions.allowed_for(panel.permission, auth.user())
}

pub fn use_accounts(accounts: Accounts) -> Nil {
  ffi.kv_put(accounts_key, accounts)
}

fn accounts() -> Result(Accounts, Nil) {
  case ffi.kv_get(accounts_key) {
    Ok(v) -> Ok(ffi.unsafe_coerce(v))
    Error(_) -> Error(Nil)
  }
}

/// An administrator: the role "admin", or the permission "admin.access". Being signed
/// in isn't enough, in no environment.
pub fn is_admin(u: JVal) -> Bool {
  u != JNull
  && {
    string.lowercase(json.get_str(u, "role", "")) == "admin"
    || permissions.allowed_for("admin.access", u)
  }
}

pub fn handle(cfg: AdminConfig, req: Request) -> Response {
  let path = html.canonical_path(req.path)
  let sub = case path == cfg.prefix {
    True -> "/"
    False -> exact.drop_start(path, exact.length(cfg.prefix))
  }
  let is_api = string.starts_with(sub, "/api/")
  let get = req.method == "GET" || req.method == "HEAD"
  let res = case is_api, sub {
    True, _ ->
      // The console's own pages send this header; another site can't.
      case
        http.header(req, "x-lyn-admin", "") == "1" && !http.is_cross_site(req)
      {
        True -> handle_api(cfg, sub, req)
        False -> refuse("Admin requests come from the admin console", 403)
      }
    False, _ if !get -> refuse("Method not allowed", 405)
    False, "/login" -> render_ui_template("admin_login.html", cfg, req, 200)
    False, "/" ->
      case console_user() {
        JNull -> render_ui_template("admin_login.html", cfg, req, 401)
        u ->
          case is_admin(u) {
            True -> render_ui_template("admin.html", cfg, req, 200)
            False -> render_ui_template("admin_forbidden.html", cfg, req, 403)
          }
      }
    _, _ -> refuse("Not found", 404)
  }
  http.set_header(res, "Cache-Control", "no-store")
}

fn refuse(msg: String, status: Int) -> Response {
  http.response_json(
    JObj([#("ok", JBool(False)), #("error", JStr(msg))]),
    status,
  )
}

fn handle_api(cfg: AdminConfig, sub: String, req: Request) -> Response {
  let post = req.method == "POST"
  case sub {
    "/api/login" if post -> api_login(req)
    "/api/dev-login" if post -> api_dev_login(req)
    "/api/logout" if post -> {
      auth.session_destroy()
      http.response_json(JObj([#("ok", JBool(True))]), 200)
    }
    _ ->
      case console_user() {
        JNull -> refuse("Authentication required", 401)
        u ->
          case is_admin(u), sub {
            False, _ -> refuse("Administrators only", 403)
            True, "/api/schema" | True, "/api/panels" | True, "/api/overview" ->
              handle_schema(cfg)
            True, "/api/invoke" if post -> handle_invoke(req)
            True, "/api/panel/" <> id | True, "/api/action/" <> id if post ->
              handle_panel_exec(id, req)
            True, _ -> refuse("Admin endpoint not found", 404)
          }
      }
  }
}

fn api_login(req: Request) -> Response {
  let body = case json.parse(http.body_text(req)) {
    Ok(v) -> v
    Error(_) -> JNull
  }
  let login = string.trim(json.get_str(body, "email", ""))
  let password = json.get_str(body, "password", "")
  case
    accounts() != Error(Nil) || has_env_account(),
    auth.signin_allowed(login, req)
  {
    False, _ -> refuse("This app has no admin sign-in", 404)
    _, False -> refuse("Too many tries. Wait a minute.", 429)
    True, True ->
      case env_attempt(login, password), accounts() {
        True, _ -> env_signed_in(req)
        False, Error(_) -> failed_login(login, req)
        False, Ok(acc) ->
          case acc.attempt(login, password) {
            Ok(u) ->
              case is_admin(u) {
                True -> signed_in(acc, u, by_password, req)
                False -> failed_login(login, req)
              }
            Error(_) -> failed_login(login, req)
          }
      }
  }
}

fn env_attempt(login: String, password: String) -> Bool {
  case env_account() {
    Ok(#(name, secret)) -> {
      let same_name = crypto.constant_time_eq(login, name)
      let same_password = crypto.constant_time_eq(password, secret)
      same_name && same_password
    }
    Error(_) -> False
  }
}

/// A new session of its own: whoever was signed in to the app before isn't any more.
fn env_signed_in(req: Request) -> Response {
  let _ = auth.session_destroy()
  let _ = auth.session_regenerate(req)
  case env_account() {
    Ok(account) -> auth.session_put(env_session_key, JStr(env_mark(account)))
    Error(_) -> Nil
  }
  http.response_json(JObj([#("ok", JBool(True)), #("user", env_user())]), 200)
}

/// The same answer for a wrong password and for an account that isn't an admin's.
fn failed_login(login: String, req: Request) -> Response {
  auth.signin_failed(login, req)
  refuse("Invalid credentials.", 401)
}

fn api_dev_login(req: Request) -> Response {
  let id = case json.parse(http.body_text(req)) {
    Ok(v) -> json.get_str(v, "id", "")
    Error(_) -> ""
  }
  case accounts(), quick_sign_in(req) {
    Ok(acc), True ->
      case
        list.find(acc.admins(), fn(u) {
          json.get_str(u, "id", "") == id && is_admin(u)
        })
      {
        Ok(u) -> signed_in(acc, u, by_click, req)
        Error(_) -> refuse("Account not found", 404)
      }
    _, _ ->
      refuse(
        "One-click sign-in works only on localhost while developing, and without LYN_ADMIN_PASSWORD"
          <> visitor.reason(req),
        403,
      )
  }
}

fn signed_in(acc: Accounts, u: JVal, how: String, req: Request) -> Response {
  let _ = auth.session_regenerate(req)
  let clean = auth.strip_password(u)
  acc.sign_in(clean)
  auth.session_put(signed_in_key, JStr(how <> json.get_str(clean, "id", "")))
  auth.set_user(clean)
  http.response_json(JObj([#("ok", JBool(True)), #("user", clean)]), 200)
}

/// Somebody at this computer, with a browser that was really sent to localhost: a
/// website can give its own name this computer's address, so the name counts too. One in
/// LYN_ALLOWED_HOSTS isn't enough: it may be a tunnel's.
pub fn is_developer(req: Request) -> Bool {
  at_this_computer(req) && !http.is_cross_site(req)
}

fn at_this_computer(req: Request) -> Bool {
  !env.is_production()
  && visitor.is_local(req)
  && visitor.is_local_host(req.host)
}

/// Whether the quick sign-in is there: for the developer, until a password is set (one
/// that is too short for an account counts too).
fn quick_sign_in(req: Request) -> Bool {
  is_developer(req) && !has_password()
}

fn has_password() -> Bool {
  env.get("LYN_ADMIN_PASSWORD", "") != ""
}

/// A session that began with the quick sign-in is the app's sign-in too, so all of it ends
/// as soon as the visitor couldn't make it any more: elsewhere, or once a password is set.
/// Those of v0.3.0 and before don't say how they began, and end as well.
pub fn end_quick_session(req: Request) -> Nil {
  let ends = case auth.session_get_str(signed_in_key, "") {
    "" | "password:" <> _ -> False
    "quick:" <> _ -> !at_this_computer(req) || has_password()
    _ -> True
  }
  case ends {
    True -> auth.session_destroy()
    False -> Nil
  }
}

pub fn is_local_name(host: String) -> Bool {
  visitor.is_local_host(host)
  || list.contains(env.list("LYN_ALLOWED_HOSTS"), host)
}

fn dev_picker(req: Request) -> String {
  case accounts(), quick_sign_in(req) {
    Ok(acc), True ->
      case list.filter(acc.admins(), is_admin) {
        [] -> ""
        admins ->
          "<div class=\"dev-box\"><div class=\"dev-head\"><span>Localhost Dev — Quick Admin Sign-In</span></div><div class=\"dev-list\">"
          <> string.concat(
            list.map(admins, fn(u) {
              "<button type=\"button\" class=\"dev-acc\" data-dev-id=\""
              <> html.escape(json.get_str(u, "id", ""))
              <> "\"><span class=\"dev-acc-info\"><strong>"
              <> html.escape(json.get_str(u, "name", ""))
              <> "</strong><span class=\"dev-acc-mail\">"
              <> html.escape(json.get_str(u, "email", ""))
              <> "</span></span><span class=\"dev-acc-right\"><span class=\"dev-go\">Sign In</span></span></button>"
            }),
          )
          <> "</div></div>"
      }
    _, _ -> ""
  }
}

fn slugify_group(name: String) -> String {
  name
  |> string.lowercase
  |> exact.replace(" ", "-")
  |> exact.replace("&", "and")
}

fn handle_schema(cfg: AdminConfig) -> Response {
  let u = auth.user()
  let visible_panels =
    all_panels()
    |> list.filter(may_use)
  let groups_j =
    JArr(
      list.map(all_groups(), fn(g) {
        let cnt = list.count(visible_panels, fn(p) { p.group == g.name })
        JObj([
          #("slug", JStr(slugify_group(g.name))),
          #("name", JStr(g.name)),
          #("icon", JStr(g.icon)),
          #("order", JInt(g.order)),
          #("description", JStr(g.description)),
          #("count", JInt(cnt)),
        ])
      }),
    )
  let by_type =
    list.fold(visible_panels, [], fn(acc, p) {
      let cur = case list.key_find(acc, p.panel_type) {
        Ok(c) -> c
        Error(_) -> 0
      }
      list.key_set(acc, p.panel_type, cur + 1)
    })
    |> list.map(fn(kv) { #(kv.0, JInt(kv.1)) })
  let items_j =
    JArr(
      list.map(visible_panels, fn(p) {
        let auto_load =
          p.panel_type == "table"
          || p.panel_type == "stats"
          || p.panel_type == "metrics"
          || p.panel_type == "chart"
        JObj([
          #("id", JStr(p.id)),
          #("group", JStr(p.group)),
          #("groupSlug", JStr(slugify_group(p.group))),
          #(
            "type",
            JStr(case p.panel_type {
              "metrics" -> "stats"
              other -> other
            }),
          ),
          #("kind", JStr("admin")),
          #("fn", JStr(p.id)),
          #("title", JStr(p.title)),
          #("description", JStr(p.description)),
          #("order", JInt(p.order)),
          #("autoLoad", JBool(auto_load)),
          #("columns", JArr(list.map(p.columns, fn(c) { JStr(c) }))),
          #("params", JArr([])),
          #("permission", JStr(p.permission)),
          #("danger", JBool(p.danger)),
          #("confirm", JStr(p.confirm)),
        ])
      }),
    )
  http.response_json(
    JObj([
      #("title", JStr(cfg.title)),
      #("prefix", JStr(cfg.prefix)),
      #("mode", JStr("guarded")),
      #("loggedIn", JBool(u != JNull)),
      #("loginAvailable", JBool(accounts() != Error(Nil) || has_env_account())),
      #("studioUrl", JStr(cfg.studio_url)),
      #("rbac", JBool(False)),
      #(
        "rbacSummary",
        JObj([
          #("roles", JInt(0)),
          #("permissions", JInt(0)),
          #("groups", JInt(0)),
        ]),
      ),
      #("user", auth.strip_password(u)),
      #(
        "counts",
        JObj([
          #("total", JInt(list.length(visible_panels))),
          #("groups", JInt(list.length(all_groups()))),
          #("endpoints", JInt(0)),
          #("rpcs", JInt(0)),
          #("adminRpcs", JInt(list.length(visible_panels))),
          #("byType", JObj(by_type)),
        ]),
      ),
      #("groups", groups_j),
      #("items", items_j),
      #("panels", items_j),
    ]),
    200,
  )
}

fn handle_invoke(req: Request) -> Response {
  case json.parse(http.body_text(req)) {
    Error(_) ->
      http.response_json(
        JObj([#("ok", JBool(False)), #("error", JStr("Invalid JSON body"))]),
        400,
      )
    Ok(body) -> {
      let pid = json.get_str(body, "id", "")
      let args = json.get(body, "args")
      case list.find(all_panels(), fn(p) { p.id == pid }) {
        Error(_) ->
          http.response_json(
            JObj([
              #("ok", JBool(False)),
              #("error", JStr("Unknown admin panel")),
            ]),
            404,
          )
        Ok(panel) -> {
          case !may_use(panel) {
            True ->
              http.response_json(
                JObj([#("ok", JBool(False)), #("error", JStr("Forbidden"))]),
                403,
              )
            False ->
              case panel.handler(args, req) {
                Ok(data) ->
                  http.response_json(
                    JObj([
                      #("ok", JBool(True)),
                      #("result", data),
                      #("data", data),
                    ]),
                    200,
                  )
                Error(err) ->
                  http.response_json(
                    JObj([#("ok", JBool(False)), #("error", JStr(err))]),
                    400,
                  )
              }
          }
        }
      }
    }
  }
}

fn handle_panel_exec(panel_id: String, req: Request) -> Response {
  case list.find(all_panels(), fn(p) { p.id == panel_id }) {
    Error(_) ->
      http.response_json(JObj([#("error", JStr("Unknown admin panel"))]), 404)
    Ok(panel) -> {
      case !may_use(panel) {
        True ->
          http.response_json(
            JObj([
              #(
                "error",
                JStr("Forbidden: missing permission " <> panel.permission),
              ),
            ]),
            403,
          )
        False -> {
          let args = case json.parse(http.body_text(req)) {
            Ok(v) -> v
            Error(_) -> JObj(list.map(req.query, fn(q) { #(q.0, JStr(q.1)) }))
          }
          case panel.handler(args, req) {
            Ok(data) ->
              http.response_json(
                JObj([#("ok", JBool(True)), #("data", data)]),
                200,
              )
            Error(err) ->
              http.response_json(
                JObj([#("ok", JBool(False)), #("error", JStr(err))]),
                400,
              )
          }
        }
      }
    }
  }
}

fn render_ui_template(
  filename: String,
  cfg: AdminConfig,
  req: Request,
  status: Int,
) -> Response {
  let path = ffi.priv_dir() <> "/ui/" <> filename
  let base_json = json.encode_html_safe(JStr(cfg.prefix))
  let studio_link = case cfg.studio_url != "" {
    True ->
      "<a class=\"pill\" href=\""
      <> html.escape(cfg.studio_url)
      <> "\">Lyn Studio</a>"
    False -> ""
  }
  let html_str = case ffi.read_file_utf8(path) {
    Ok(s) ->
      s
      |> exact.replace("__ADMIN_TITLE__", html.escape(cfg.title))
      |> exact.replace("__ADMIN_PREFIX__", html.escape(cfg.prefix))
      |> exact.replace("__BASE_JSON__", base_json)
      |> exact.replace("__STUDIO_LINK__", studio_link)
      |> exact.replace("__DEV_PICKER__", dev_picker(req))
      |> exact.replace(
        "__REASON__",
        "You do not have permission to access this console.",
      )
      |> exact.replace("{{PREFIX}}", html.escape(cfg.prefix))
      |> exact.replace("{{TITLE}}", html.escape(cfg.title))
      |> exact.replace("{{STUDIO_URL}}", html.escape(cfg.studio_url))
      |> exact.replace("{{CSRF_TOKEN}}", html.escape(auth.csrf_token()))
    Error(_) ->
      "<!doctype html><html><body><h1>"
      <> html.escape(cfg.title)
      <> "</h1></body></html>"
  }
  http.response_html(html_str, status)
}
