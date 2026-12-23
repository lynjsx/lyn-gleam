//// The Admin Console (`/_lyn/admin`): the same pages and API as in every Lyn port. It
//// lists what the app marks: `/// @Admin(...)` functions of `.lyngl` files, endpoints and
//// functions described with `endpoint` and `function`, handlers added with `add`, and by
//// convention `/api/admin/*` endpoints and `admin_*` functions. The Access Control tab
//// is `lyn/rbac`.
////
//// Who gets in:
////  - In production nobody without a rule: an `ability`, a `guard`, an `authenticate`, or
////    LYN_ADMIN_PASSWORD(_HASH). Without any of them it asks for the permission
////    `admin.access` (the role `admin` has it).
////  - In development without any of those it is in "loopback dev mode": this computer only
////    (`visitor.is_local`), and with a users table (or `use_accounts`) after signing in as
////    an administrator. The quick sign-in, without a password, also needs a Host of this
////    computer; its sessions end once that no longer holds, a rule is set, or the account
////    is deleted or demoted or gets another password.
////  - Host is checked in development also when a password is set: a page that points its
////    own name at this computer could sign in with it.
////  - Every API call needs `X-Lyn-Admin: 1` and nothing saying that another site sent it;
////    every response is no-store and can't be framed.

import gleam/bool
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import lyn/admin_item.{type Field, type Options, Options}
import lyn/auth
import lyn/config
import lyn/crypto
import lyn/db
import lyn/dev
import lyn/dev_json.{type Refused, Refused}
import lyn/env
import lyn/ffi
import lyn/graph
import lyn/html
import lyn/http.{type Request, type Response, Request}
import lyn/json.{type JVal, JArr, JBool, JFloat, JInt, JNull, JObj, JStr}
import lyn/mask
import lyn/middleware
import lyn/permissions
import lyn/port_info
import lyn/profiler
import lyn/project.{type ProjectConfig}
import lyn/rbac
import lyn/routing.{type EndpointRoute, type RouteTable, CatchAllSeg, ParamSeg}
import lyn/rpc.{type RpcSpec, ParamSpec}
import lyn/source_file
import lyn/visitor

pub type AdminGroup {
  AdminGroup(name: String, icon: String, order: Int, description: String)
}

/// A handler with its panel in one record. `add` is newer: it has fields with types.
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
  AdminConfig(
    prefix: String,
    /// "" is "<name> Admin", with lyn.json's name
    title: String,
    /// The link to Studio, or ""
    studio_url: String,
    /// The permission that lets in, or ""
    ability: String,
    /// Decides alone who gets in
    guard: Option(fn(Request) -> Bool),
    /// Checks a login and password instead of the app's accounts
    authenticate: Option(fn(String, String, Request) -> Result(JVal, Nil)),
    /// False sends visitors to the app's own sign-in page
    built_in_login: Bool,
    /// `None`: when there is something to sign in with
    require_login: Option(Bool),
    /// Whether `/api/admin/*` and `admin_*` are listed without being marked
    auto_discover: Bool,
    /// Whether every endpoint and server function is
    include_all: Bool,
    /// Host names besides those of LYN_ADMIN_HOSTS
    allowed_hosts: List(String),
  )
}

pub fn default_config() -> AdminConfig {
  AdminConfig(
    prefix: "/_lyn/admin",
    title: "",
    studio_url: "",
    ability: "",
    guard: None,
    authenticate: None,
    built_in_login: True,
    require_login: None,
    auto_discover: True,
    include_all: False,
    allowed_hosts: [],
  )
}

/// The app's accounts, for an app that keeps them elsewhere than in a `users` table with
/// a `password_hash`.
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

// --- What the app says (in its bootstrap) ---

type Handler =
  fn(JVal, Request) -> Result(JVal, String)

const groups_key = "admin:groups"

const panels_key = "admin:panels"

const added_key = "admin:added"

const described_prefix = "admin:described:"

const accounts_key = "admin:accounts"

const known_prefix = "admin:known:"

pub fn reset() -> Nil {
  list.each([groups_key, panels_key, added_key, accounts_key], ffi.kv_del)
  ffi.kv_clear_prefix(described_prefix)
}

fn kept(key: String) -> List(a) {
  case ffi.kv_get(key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
}

/// A tab's icon, order and description.
pub fn group(
  name: String,
  icon: String,
  order: Int,
  description: String,
) -> Nil {
  let others = list.filter(all_groups(), fn(g) { g.name != name })
  ffi.kv_put(groups_key, [AdminGroup(name, icon, order, description), ..others])
}

pub fn all_groups() -> List(AdminGroup) {
  list.sort(kept(groups_key), fn(a: AdminGroup, b: AdminGroup) {
    int.compare(a.order, b.order)
  })
}

/// Shows an endpoint in the console: `admin.endpoint("GET", "/api/admin/users",
/// Options(..admin_item.options, group: "Users", panel_type: "table"))`. The endpoint
/// itself is added with `app.add_endpoint`, and keeps its own guards.
pub fn endpoint(method: String, path: String, options: Options) -> Nil {
  ffi.kv_put(
    described_prefix
      <> string.uppercase(method)
      <> " "
      <> routing.normalize_pattern(path),
    options,
  )
}

/// Shows a server function that is registered in Gleam (`rpc.register`).
pub fn function(name: String, options: Options) -> Nil {
  ffi.kv_put(described_prefix <> name, options)
}

fn described(key: String) -> Option(Options) {
  case ffi.kv_get(described_prefix <> key) {
    Ok(v) -> Some(ffi.unsafe_coerce(v))
    Error(_) -> None
  }
}

/// Adds a handler of its own to the console. It gets an object with the values of
/// `options.fields`, checked against their types.
pub fn add(id: String, options: Options, handler: Handler) -> Nil {
  let others: List(#(String, Options, Handler)) =
    list.filter(kept(added_key), fn(a: #(String, Options, Handler)) {
      a.0 != id
    })
  ffi.kv_put(added_key, [#(id, options, handler), ..others])
}

pub fn register(panel: AdminPanel) -> Nil {
  let others = list.filter(all_panels(), fn(p) { p.id != panel.id })
  ffi.kv_put(panels_key, [panel, ..others])
}

pub fn all_panels() -> List(AdminPanel) {
  list.sort(kept(panels_key), fn(a: AdminPanel, b: AdminPanel) {
    int.compare(a.order, b.order)
  })
}

/// How the console signs people in with the app's own accounts.
pub fn use_accounts(accounts: Accounts) -> Nil {
  ffi.kv_put(accounts_key, accounts)
}

fn accounts() -> Result(Accounts, Nil) {
  case ffi.kv_get(accounts_key) {
    Ok(v) -> Ok(ffi.unsafe_coerce(v))
    Error(_) -> Error(Nil)
  }
}

// --- Who gets in ---

/// The account of the settings: LYN_ADMIN_USER or LYN_ADMIN_EMAIL (`admin` without
/// them), with LYN_ADMIN_PASSWORD_HASH or LYN_ADMIN_PASSWORD.
type Settings {
  NoAccount
  /// A password of less than 10 characters lets nobody in, and leaves nothing open
  TooShort
  WithHash(name: String, hash: String)
  WithPassword(name: String, password: String)
}

fn settings() -> Settings {
  let name = case
    env.get("LYN_ADMIN_EMAIL", ""),
    env.get("LYN_ADMIN_USER", "")
  {
    "", "" -> "admin"
    "", user -> user
    email, _ -> email
  }
  case
    env.get("LYN_ADMIN_PASSWORD_HASH", ""),
    env.get("LYN_ADMIN_PASSWORD", "")
  {
    "", "" -> NoAccount
    "", password ->
      case string.length(password) >= 10 {
        True -> WithPassword(name, password)
        False -> TooShort
      }
    hash, _ -> WithHash(name, hash)
  }
}

/// Whether LYN_ADMIN_PASSWORD(_HASH) gives the console an account.
pub fn has_env_account() -> Bool {
  case settings() {
    WithHash(_, _) | WithPassword(_, _) -> True
    NoAccount | TooShort -> False
  }
}

const accounts_unreadable =
  "The database can't be read, so Lyn can't check whether this console asks for a sign-in. The server's terminal or log has the details."

/// Whether the app has accounts, and who is one of them, is written in the database. When
/// that can't be read it isn't known, so nobody comes in: without this a developer's
/// console would open as if there were no accounts. What doesn't need them goes on:
/// LYN_ADMIN_PASSWORD, `authenticate`, `guard`, and `require_login: Some(False)`.
fn accounts_are_readable(v: Visit, is_api: Bool) -> Result(Nil, Response) {
  let without_them =
    v.cfg.guard != None
    || { v.cfg.require_login == Some(False) && ability(v.cfg) == "" }
  use <- bool.guard(without_them, Ok(Nil))
  can_sign_in(v)
  |> result.map_error(fn(refused) {
    let Refused(status, reason) = refused
    case is_api {
      True -> fail(status, reason)
      False -> forbidden_page(v, reason)
    }
  })
}

/// The accounts to sign in with can be asked for.
fn can_sign_in(v: Visit) -> Result(Nil, Refused) {
  let from_the_table =
    db.is_configured()
    && v.cfg.authenticate == None
    && settings() == NoAccount
    && accounts() == Error(Nil)
  use <- bool.guard(!from_the_table, Ok(Nil))
  db.columns("users")
  |> result.replace(Nil)
  |> result.map_error(unavailable)
}

fn unavailable(message: String) -> Refused {
  logged(message)
  Refused(503, accounts_unreadable)
}

fn has_users_table() -> Bool {
  db.is_configured()
  && list.any(result.unwrap(db.columns("users"), []), fn(c) { c.name == "id" })
}

fn has_accounts() -> Bool {
  accounts() != Error(Nil) || has_users_table()
}

/// The permission that lets in, or "".
fn ability(cfg: AdminConfig) -> String {
  let nothing_else =
    cfg.guard == None && cfg.authenticate == None && settings() == NoAccount
  case cfg.ability {
    "" if nothing_else ->
      case env.is_production() {
        True -> "admin.access"
        False -> ""
      }
    a -> a
  }
}

/// Something besides being at this computer decides who gets in.
fn is_guarded(cfg: AdminConfig) -> Bool {
  has_own_rule(cfg) || ability(cfg) != "" || settings() != NoAccount
}

/// The app chose who gets in.
fn has_own_rule(cfg: AdminConfig) -> Bool {
  cfg.guard != None || cfg.ability != "" || cfg.authenticate != None
}

fn is_loopback_dev(cfg: AdminConfig) -> Bool {
  !env.is_production() && !is_guarded(cfg)
}

fn requires_login(cfg: AdminConfig) -> Bool {
  option.lazy_unwrap(cfg.require_login, fn() {
    is_guarded(cfg) || has_accounts()
  })
}

/// Signing in with the app's accounts alone: any of its users would do, so an
/// administrator's role is asked for.
fn needs_administrator(cfg: AdminConfig) -> Bool {
  !is_guarded(cfg) && has_accounts()
}

const admin_roles = ["admin", "super", "superadmin", "super_admin", "owner"]

fn has_admin_role(u: JVal) -> Bool {
  list.contains(
    admin_roles,
    string.lowercase(string.trim(json.get_str(u, "role", ""))),
  )
}

/// May change every role and group in Access Control.
fn is_administrator(u: JVal) -> Bool {
  u != JNull
  && {
    has_admin_role(u)
    || permissions.allowed_for("*", u)
    || permissions.allowed_for("admin", u)
  }
}

/// An administrator, for an app that sets no rule of its own: one of the roles above, or
/// the permission `admin.access`.
pub fn is_admin(u: JVal) -> Bool {
  is_administrator(u) || permissions.allowed_for("admin.access", u)
}

/// Whether the user passes the console's ability. In production without any rule it is
/// `admin.access`, which the role `admin` has without being given it.
fn passes(cfg: AdminConfig, u: JVal, ability: String) -> Bool {
  let by_role =
    cfg.ability == ""
    && ability == "admin.access"
    && string.lowercase(json.get_str(u, "role", "")) == "admin"
  u != JNull && { by_role || permissions.allowed_for(ability, u) }
}

// --- A request ---

type Visit {
  Visit(
    cfg: AdminConfig,
    project: ProjectConfig,
    routes: RouteTable,
    req: Request,
    /// Who signed in to the console, or `JNull`
    console: JVal,
    /// Whose permissions count: they, else the app's user
    user: JVal,
  )
}

type Answer =
  Result(Response, Refused)

pub fn handle(
  cfg: AdminConfig,
  project_cfg: ProjectConfig,
  routes: RouteTable,
  req: Request,
) -> Response {
  let path = html.canonical_path(req.path)
  let sub = string.drop_start(path, string.length(cfg.prefix))
  case dev.is_developer(req) {
    True -> ffi.pdict_put(tells_key, True)
    False -> ffi.pdict_del(tells_key)
  }
  secure(route(sub, Visit(cfg, project_cfg, routes, req, JNull, JNull)))
}

fn secure(res: Response) -> Response {
  [
    #("Cache-Control", "no-store"),
    #("X-Content-Type-Options", "nosniff"),
    #("X-Frame-Options", "DENY"),
    #("Content-Security-Policy", "frame-ancestors 'none'"),
    #("Cross-Origin-Resource-Policy", "same-origin"),
    #("Referrer-Policy", "no-referrer"),
  ]
  |> list.fold(res, fn(res, h) { http.set_header(res, h.0, h.1) })
}

fn fail(status: Int, message: String) -> Response {
  http.response_json(
    JObj([#("ok", JBool(False)), #("error", JStr(message))]),
    status,
  )
}

fn ok(pairs: List(#(String, JVal))) -> Answer {
  Ok(http.response_json(JObj([#("ok", JBool(True)), ..pairs]), 200))
}

fn wrong_method(allow: String) -> Response {
  fail(405, "Method Not Allowed") |> http.set_header("Allow", allow)
}

fn route(sub: String, v: Visit) -> Response {
  let open = !env.is_production() && !has_own_rule(v.cfg)
  let allowed = visitor.allowed_hosts("LYN_ADMIN_HOSTS", v.cfg.allowed_hosts)
  let is_api = string.starts_with(sub, "/api/")
  case visitor.check_host(v.req, allowed, open) {
    Error(name) ->
      fail(
        403,
        "Lyn Admin does not answer to Host '"
          <> name
          <> "'. Add LYN_ADMIN_HOSTS="
          <> name
          <> " to .env, or the name to `allowed_hosts` of admin.AdminConfig.",
      )
    Ok(_) -> {
      use <- bool.lazy_guard(
        is_loopback_dev(v.cfg) && !visitor.is_local(v.req),
        fn() { not_local(v.req) },
      )
      use <- unless(accounts_are_readable(v, is_api))
      case sub {
        "/login" -> page(v, fn() { login_page(v) })
        "/api/login" -> sign(v, login)
        "/api/logout" -> sign(v, logout)
        "/api/dev-login" -> sign(v, dev_login)
        _ -> {
          let v = known(v)
          case access(v, is_api), sub {
            Error(refused), _ -> refused
            Ok(_), "" | Ok(_), "/" ->
              page(v, fn() {
                http.response_html(
                  port_info.page("admin.html", page_values(v)),
                  200,
                )
              })
            Ok(_), "/api/" <> action ->
              case admin_call(v.req) {
                Error(refused) -> refused
                Ok(_) -> answered(fn() { api(action, v) })
              }
            Ok(_), _ -> http.response_text("Not Found", 404)
          }
        }
      }
    }
  }
}

fn unless(refused: Result(Nil, Response), next: fn() -> Response) -> Response {
  case refused {
    Error(res) -> res
    Ok(_) -> next()
  }
}

fn not_local(req: Request) -> Response {
  fail(
    403,
    "Lyn Admin is restricted to localhost in dev mode unless an ability, authenticator, or guard is configured"
      <> visitor.reason(req),
  )
}

fn page(v: Visit, make: fn() -> Response) -> Response {
  case v.req.method {
    "GET" | "HEAD" -> make()
    _ -> wrong_method("GET, HEAD")
  }
}

/// Signing in and out needs no session, but comes from the console's own page.
fn sign(v: Visit, action: fn(Visit) -> Answer) -> Response {
  case admin_call(v.req), v.req.method {
    Error(refused), _ -> refused
    _, "POST" -> answered(fn() { action(v) })
    _, _ -> wrong_method("POST")
  }
}

/// The console's own page sends this header; another site can't.
fn admin_call(req: Request) -> Result(Nil, Response) {
  use <- bool.guard(
    http.header(req, "x-lyn-admin", "") != "1",
    Error(fail(403, "Missing X-Lyn-Admin header")),
  )
  use <- bool.guard(
    !visitor.is_own_page(req),
    Error(fail(403, "Cross-site requests to Lyn Admin are not allowed")),
  )
  use <- bool.guard(
    visitor.has_foreign_origin(req),
    Error(fail(403, "Cross-origin requests to Lyn Admin are not allowed")),
  )
  Ok(Nil)
}

fn answered(action: fn() -> Answer) -> Response {
  case ffi.attempt(action) {
    Ok(Ok(res)) -> res
    Ok(Error(Refused(status, message))) -> fail(status, mask.message(message))
    Error(message) -> fail(500, crashed(message))
  }
}

/// What went wrong is for the log, and for the developer at this computer; without the
/// secrets that may stand in it.
fn crashed(message: String) -> String {
  let message = logged(message)
  case ffi.pdict_get(tells_key) {
    Ok(_) -> message
    Error(_) -> "Internal Server Error"
  }
}

const tells_key = "admin:tells"

fn logged(message: String) -> String {
  let message = mask.message(message)
  ffi.write_stderr("[lyn] Admin Console: " <> message <> "\n")
  message
}

fn forbidden_page(v: Visit, reason: String) -> Response {
  http.response_html(
    port_info.page("admin-forbidden.html", [
      #("__REASON__", html.escape(reason)),
      ..page_values(v)
    ]),
    403,
  )
}

fn access(v: Visit, is_api: Bool) -> Result(Nil, Response) {
  let forbidden = fn(reason) {
    case is_api {
      True -> fail(403, "Forbidden")
      False -> forbidden_page(v, reason)
    }
  }
  case v.cfg.guard, ability(v.cfg) {
    Some(guard), _ ->
      case ffi.attempt(fn() { guard(v.req) }) {
        Ok(True) -> Ok(Nil)
        answer -> {
          case answer {
            Error(why) -> {
              logged("the guard failed, so it lets nobody in: " <> why)
              Nil
            }
            _ -> Nil
          }
          Error(forbidden(
            "Your request was rejected by the configured admin guard.",
          ))
        }
      }
    None, "" ->
      case requires_login(v.cfg), v.console, env.is_production() {
        True, JNull, _ -> Error(login_needed(v, is_api))
        True, _, _ -> Ok(Nil)
        False, _, True -> Error(fail(403, "Forbidden"))
        False, _, False ->
          case visitor.is_local(v.req) {
            True -> Ok(Nil)
            False -> Error(not_local(v.req))
          }
      }
    None, needed ->
      case v.user, passes(v.cfg, v.user, needed) {
        JNull, _ -> Error(login_needed(v, is_api))
        _, True -> Ok(Nil)
        _, False ->
          Error(forbidden(
            "Signed-in account lacks the required '"
            <> needed
            <> "' permission.",
          ))
      }
  }
}

fn login_needed(v: Visit, is_api: Bool) -> Response {
  case is_api, v.cfg.built_in_login {
    True, _ -> fail(401, "Unauthenticated")
    False, True -> login_page(v)
    False, False -> http.response_redirect(auth.login_redirect(), 302)
  }
}

// --- The console's session ---

const session_key = "_lyn_admin_auth"

/// What the session holds to tell that it would still be let in: how it signed in, and
/// something of the password that changes with it.
const mark_key = "_lyn_admin_auth_mark"

/// Finds out who is there. For the rest of the request they are the user of the app,
/// too: a function with `@Auth` runs for whoever signed in to the console.
fn known(v: Visit) -> Visit {
  // (while the accounts can't be read nobody is signed in, but that doesn't end a sign-in)
  use <- bool.lazy_guard(
    auth.session_get(session_key) != JNull && can_sign_in(v) != Ok(Nil),
    fn() { Visit(..v, console: JNull, user: auth.user()) },
  )
  case session_account(v) {
    Error(_) -> {
      auth.session_forget(session_key)
      auth.session_forget(mark_key)
      Visit(..v, console: JNull, user: auth.user())
    }
    Ok(account) -> {
      case json.get_str(auth.session_get(session_key), "id", "") {
        "env-admin" -> permissions.without_limits(account)
        _ -> Nil
      }
      auth.set_user(account)
      Visit(..v, console: shown(account), user: account)
    }
  }
}

/// The account that this session signed in to the console with, as it is now.
fn session_account(v: Visit) -> Result(JVal, Nil) {
  let user = auth.session_get(session_key)
  let mark = auth.session_get_str(mark_key, "")
  let id = json.get_str(user, "id", "")
  use <- bool.guard(user == JNull, Error(Nil))
  case string.split_once(mark, ":") {
    Ok(#("env", rest)) -> {
      let salt = result.unwrap(string.split_once(rest, ":"), #(rest, "")).0
      let holds =
        v.cfg.authenticate == None
        && has_env_account()
        && crypto.constant_time_eq(mark, env_mark(salt))
      if_true(holds, user)
    }
    Ok(#("own", _)) -> if_true(v.cfg.authenticate != None, user)
    Ok(#("quick", rest)) -> {
      let still =
        list.find(quick_accounts(v), fn(a) {
          dev_json.same_id(json.get(a, "id"), json.get(user, "id"))
          && crypto.constant_time_eq(rest, password_mark(id))
        })
      case still {
        // (it was the app's sign-in too, and that ends with it)
        Error(_) -> auth.session_destroy()
        _ -> Nil
      }
      use account <- result.try(still)
      case accounts() {
        Ok(_) -> if_true(json.get_str(auth.user(), "id", "") == id, account)
        Error(_) -> Ok(account)
      }
    }
    Ok(#("account", rest)) -> {
      use <- bool.guard(
        v.cfg.authenticate != None || settings() != NoAccount,
        Error(Nil),
      )
      use account <- result.try(case accounts() {
        // the app itself keeps who is signed in
        Ok(_) -> {
          let u = auth.user()
          if_true(u != JNull && json.get_str(u, "id", "") == id, u)
        }
        Error(_) -> auth.find_account(id, "")
      })
      if_true(
        crypto.constant_time_eq(rest, password_mark(id))
          && { !needs_administrator(v.cfg) || is_admin(account) },
        account,
      )
    }
    // (a session from before there were marks)
    _ -> Error(Nil)
  }
}

fn if_true(yes: Bool, value: a) -> Result(a, Nil) {
  case yes {
    True -> Ok(value)
    False -> Error(Nil)
  }
}

/// Something of the account's password: another password, another mark. "none" for an
/// account that isn't in a `users` table.
fn password_mark(id: String) -> String {
  let row = case has_users_table() {
    True ->
      db.first("SELECT * FROM users WHERE CAST(id AS TEXT) = ?", [JStr(id)])
      |> result.unwrap(JNull)
    False -> JNull
  }
  case row {
    JNull -> "none"
    _ ->
      string.slice(crypto.sha256_hex("lyn-admin|" <> password_of(row)), 0, 32)
  }
}

fn password_of(row: JVal) -> String {
  case json.get_str(row, "password_hash", "") {
    "" -> json.get_str(row, "password", "")
    hash -> hash
  }
}

/// Salted and slow: who reads the session file must not guess the password from it.
fn env_mark(salt: String) -> String {
  let #(name, secret) = case settings() {
    WithHash(name, hash) -> #(name, hash)
    WithPassword(name, password) -> #(name, password)
    NoAccount | TooShort -> #("", "")
  }
  "env:"
  <> salt
  <> ":"
  <> ffi.pbkdf2_sha256_hex(name <> "|" <> secret, salt, 20_000, 32)
}

/// Only these four of an account go into the session and to the page.
fn shown(u: JVal) -> JVal {
  case u {
    JObj(_) -> {
      let name =
        list.find_map(
          ["name", "full_name", "fullName", "email", "username"],
          fn(k) {
            case json.get(u, k) {
              JStr(s) if s != "" -> Ok(JStr(s))
              _ -> Error(Nil)
            }
          },
        )
      let text = fn(k) {
        case json.get(u, k) {
          JNull -> JNull
          other -> JStr(json.as_str(other))
        }
      }
      JObj([
        #("id", dev_json.cell(json.get(u, "id"))),
        #("name", result.unwrap(name, JNull)),
        #("email", text("email")),
        #("role", text("role")),
      ])
    }
    _ -> JNull
  }
}

// --- Signing in ---

fn login(v: Visit) -> Answer {
  let address = http.network(v.req.remote_addr)
  use _ <- result.try(limited("admin-login:" <> address, 10, 60))
  use body <- result.try(dev_json.body(v.req))
  let field = case json.has_key(body, "email") {
    True -> "email"
    False -> "username"
  }
  use identity <- result.try(dev_json.trimmed(body, field))
  use password <- result.try(dev_json.text(body, "password"))
  use <- bool.guard(
    identity == "" || password == "",
    Error(Refused(422, "Email/username and password are required.")),
  )
  // Per account too: the address limit alone lets many addresses guess one password
  // between them. An address that has signed in to the account isn't held up by the
  // others, so they can't lock its owner out.
  let account = crypto.sha256_hex(string.lowercase(identity))
  let known_key = known_prefix <> account <> "|" <> address
  let is_known = case ffi.kv_get(known_key) {
    Ok(until) -> ffi.unsafe_coerce(until) > ffi.now_sec()
    Error(_) -> False
  }
  use _ <- result.try(case is_known {
    True -> Ok(Nil)
    False -> limited("admin-login-account:" <> account, 20, 300)
  })
  use _ <- result.try(can_sign_in(v))
  use #(user, kind) <- result.try(attempt(v, identity, password))
  use _ <- result.map(may_enter(v.cfg, user, kind))
  ffi.kv_put(known_key, ffi.now_sec() + 30 * 86_400)
  signed_in(v, user, kind)
}

fn limited(name: String, max: Int, window: Int) -> Result(Nil, Refused) {
  let hit = middleware.rate_limit_hit(name, max, window)
  case hit.allowed {
    True -> Ok(Nil)
    False ->
      Error(Refused(
        429,
        "Too many login attempts. Try again in "
          <> int.to_string(int.max(1, hit.retry_after))
          <> "s.",
      ))
  }
}

/// How somebody signed in.
type Kind {
  Own
  Env
  Account
  Quick
}

/// The first of these that there is: the app's `authenticate`, LYN_ADMIN_*, the app's
/// accounts.
fn attempt(
  v: Visit,
  identity: String,
  password: String,
) -> Result(#(JVal, Kind), Refused) {
  let denied = Error(Refused(401, "Invalid email/username or password."))
  let env_user = fn(name) {
    JObj([
      #("id", JStr("env-admin")),
      #("name", JStr(name)),
      #("email", JStr(name)),
      #("role", JStr("admin")),
    ])
  }
  let same_name = fn(name) {
    crypto.constant_time_eq(
      crypto.sha256_hex(string.lowercase(name)),
      crypto.sha256_hex(string.lowercase(identity)),
    )
  }
  case v.cfg.authenticate, settings(), accounts() {
    Some(check), _, _ ->
      case ffi.attempt(fn() { check(identity, password, v.req) }) {
        Ok(Ok(JObj(_) as u)) -> Ok(#(auth.without_secrets(u), Own))
        _ -> denied
      }
    None, TooShort, _ ->
      Error(Refused(
        400,
        "LYN_ADMIN_PASSWORD has less than 10 characters, so nobody can sign in with it. Set a longer one, or LYN_ADMIN_PASSWORD_HASH.",
      ))
    None, WithHash(name, hash), _ -> {
      let right = crypto.verify_password(password, hash)
      case same_name(name) && right {
        True -> Ok(#(env_user(name), Env))
        False -> denied
      }
    }
    None, WithPassword(name, secret), _ -> {
      let right =
        crypto.constant_time_eq(
          crypto.sha256_hex(password),
          crypto.sha256_hex(secret),
        )
      case same_name(name) && right {
        True -> Ok(#(env_user(name), Env))
        False -> denied
      }
    }
    None, NoAccount, Ok(app_accounts) ->
      case ffi.attempt(fn() { app_accounts.attempt(identity, password) }) {
        Ok(Ok(JObj(_) as u)) -> Ok(#(auth.without_secrets(u), Account))
        Ok(_) -> denied
        Error(message) -> Error(unavailable(message))
      }
    None, NoAccount, Error(_) ->
      case has_users_table() {
        True ->
          table_login(identity, password) |> result.lazy_or(fn() { denied })
        False ->
          Error(Refused(
            400,
            "No authentication backend configured. Connect a database with a users table, set LYN_ADMIN_PASSWORD_HASH, or call admin.use_accounts.",
          ))
      }
  }
}

fn table_login(
  identity: String,
  password: String,
) -> Result(#(JVal, Kind), Refused) {
  let columns =
    result.unwrap(db.columns("users"), []) |> list.map(fn(c) { c.name })
  let find = fn(column, sql) {
    case list.contains(columns, column) {
      True ->
        case db.first(sql, [JStr(identity)]) {
          Ok(JObj(_) as row) -> Ok(row)
          _ -> Error(Nil)
        }
      False -> Error(Nil)
    }
  }
  let row =
    find("email", "SELECT * FROM users WHERE lower(email) = lower(?) LIMIT 1")
    |> result.lazy_or(fn() {
      find("username", "SELECT * FROM users WHERE username = ? LIMIT 1")
    })
    |> result.unwrap(JNull)
  // Without an account a password hash's time is spent all the same: the answer mustn't
  // tell which accounts there are.
  let stored = case password_of(row) {
    "" -> no_password()
    hash -> hash
  }
  let right = crypto.verify_password(password, stored)
  case right && row != JNull {
    True -> Ok(#(auth.without_secrets(row), Account))
    False -> Error(Refused(401, "Invalid email/username or password."))
  }
}

/// The hash of a password that nobody knows.
fn no_password() -> String {
  case ffi.kv_get("admin:no-password") {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> {
      let hash = crypto.hash_password(ffi.random_hex(16))
      ffi.kv_put("admin:no-password", hash)
      hash
    }
  }
}

fn may_enter(cfg: AdminConfig, user: JVal, kind: Kind) -> Result(Nil, Refused) {
  let needed = ability(cfg)
  case kind, needed {
    Env, _ -> Ok(Nil)
    _, "" ->
      case needs_administrator(cfg) && !is_admin(user) {
        False -> Ok(Nil)
        True ->
          Error(Refused(
            403,
            "This account isn't an administrator's (a `role` of "
              <> string.join(admin_roles, ", ")
              <> ", or the permission admin.access). To let others in, set `ability` in admin.AdminConfig.",
          ))
      }
    _, _ ->
      case passes(cfg, user, needed) {
        True -> Ok(Nil)
        False ->
          Error(Refused(
            403,
            "Account does not have the required '" <> needed <> "' permission.",
          ))
      }
  }
}

/// A new session id, known to nobody before.
fn signed_in(v: Visit, user: JVal, kind: Kind) -> Response {
  let id = json.get_str(user, "id", "")
  let mark = case kind {
    Own -> "own:"
    Env -> env_mark(ffi.random_hex(8))
    Account -> "account:" <> password_mark(id)
    Quick -> "quick:" <> password_mark(id)
  }
  // The settings' account is nobody in the app: whoever was signed in before isn't
  case kind {
    Env -> auth.session_destroy()
    _ -> Nil
  }
  let _ = auth.session_regenerate(v.req)
  case kind, accounts() {
    Account, Ok(a) | Quick, Ok(a) -> a.sign_in(user)
    Account, _ | Quick, _ -> auth.session_put("_auth_user", user)
    Env, _ | Own, _ -> Nil
  }
  auth.session_put(session_key, shown(user))
  auth.session_put(mark_key, JStr(mark))
  let _ = auth.authenticate_from_request(v.req)
  http.response_json(JObj([#("ok", JBool(True)), #("user", shown(user))]), 200)
}

/// Where the console of v0.3.2 and before kept how somebody signed in.
const old_mark_key = "_lyn_admin"

/// A session that began with the quick sign-in is the app's sign-in too, so all of it ends
/// as soon as the visitor couldn't make it any more: elsewhere, or once something else
/// decides who gets in. Those of v0.3.2 and before end as well, unless a password was given.
pub fn end_quick_session(cfg: AdminConfig, req: Request) -> Nil {
  let quick = case auth.session_get_str(mark_key, "") {
    "quick:" <> _ -> !{ is_loopback_dev(cfg) && is_at_localhost(req) }
    _ -> False
  }
  let old = case auth.session_get_str(old_mark_key, "") {
    "" | "password:" <> _ -> False
    _ -> True
  }
  case quick || old {
    True -> auth.session_destroy()
    False -> Nil
  }
}

fn logout(_v: Visit) -> Answer {
  auth.session_destroy()
  ok([])
}

/// The accounts of the quick sign-in, which asks for no password: only for the developer
/// at this computer, when nothing else decides who gets in, and at a name of this
/// computer. A name in LYN_ADMIN_HOSTS doesn't count: it may be a tunnel's.
fn quick_accounts(v: Visit) -> List(JVal) {
  let open = is_loopback_dev(v.cfg) && is_at_localhost(v.req)
  case open, accounts() {
    False, _ -> []
    True, Ok(a) ->
      ffi.attempt(a.admins)
      |> result.unwrap([])
      |> list.map(auth.without_secrets)
      |> list.filter(is_admin)
    True, Error(_) -> list.filter(auth.accounts(50), has_admin_role)
  }
}

/// This computer, with a browser that was really sent to it: a website can give its own
/// name this computer's address, so the name counts too.
fn is_at_localhost(req: Request) -> Bool {
  visitor.is_local(req) && visitor.is_local_host(req.host)
}

fn dev_login(v: Visit) -> Answer {
  use <- bool.guard(
    !{ is_loopback_dev(v.cfg) && is_at_localhost(v.req) },
    Error(Refused(
      403,
      "Quick admin picker is only available on localhost in development"
        <> visitor.reason(v.req),
    )),
  )
  use body <- result.try(dev_json.body(v.req))
  use id <- result.try(dev_json.id(body, "id"))
  use <- bool.guard(
    id == JNull,
    Error(Refused(422, "Specify an admin account id")),
  )
  case
    list.find(quick_accounts(v), fn(a) {
      dev_json.same_id(json.get(a, "id"), id)
    })
  {
    Ok(account) -> Ok(signed_in(v, account, Quick))
    Error(_) ->
      Error(Refused(
        403,
        "Admin account not found or does not have an admin role",
      ))
  }
}

// --- The pages ---

fn title(v: Visit) -> String {
  case v.cfg.title {
    "" -> config.admin_title(v.project)
    t -> t
  }
}

fn page_values(v: Visit) -> List(#(String, String)) {
  [
    #("__BASE_JSON__", port_info.script_json(JStr(v.cfg.prefix))),
    #("__ADMIN_TITLE__", html.escape(title(v))),
    #("__ADMIN_PREFIX__", html.escape(v.cfg.prefix)),
  ]
}

/// Studio is for developers: no link to it in production.
fn studio_url(v: Visit) -> JVal {
  case env.is_production() {
    True -> JNull
    False -> dev_json.or_null(v.cfg.studio_url)
  }
}

fn login_page(v: Visit) -> Response {
  // (another site that opens the page isn't told who the administrators are)
  let offered = case http.is_cross_site(v.req) {
    True -> []
    False -> list.map(quick_accounts(v), shown)
  }
  // At a name such as myapp.test the quick sign-in works at localhost, and the page says so
  let elsewhere =
    is_loopback_dev(v.cfg)
    && visitor.is_local(v.req)
    && !visitor.is_local_host(v.req.host)
    && has_accounts()
  let values =
    list.append(
      [
        #("studioUrl", studio_url(v)),
        #("devAccounts", JArr(offered)),
      ],
      case elsewhere {
        True -> [#("openAtLocalhost", JBool(True))]
        False -> []
      },
    )
  http.response_html(
    port_info.page("admin-login.html", [
      #("__LOGIN_JSON__", port_info.script_json(JObj(values))),
      ..page_values(v)
    ]),
    200,
  )
}

// --- The API ---

fn api(action: String, v: Visit) -> Answer {
  let is_rbac = action == "rbac" || string.starts_with(action, "rbac/")
  use <- bool.guard(
    is_rbac && !may_use_rbac(v),
    Error(Refused(
      403,
      "Access Control is for administrators and accounts with the 'admin.rbac' permission.",
    )),
  )
  let method = v.req.method
  case action, method {
    "schema", _ -> schema(v)
    "docs", "GET" -> ok(json.get_pairs(port_info.admin_docs()))
    "docs", _ -> Ok(wrong_method("GET"))
    "invoke", "POST" -> invoke(v)
    "invoke", _ -> Ok(wrong_method("POST"))
    "rbac", "GET" -> access_control(v)
    "rbac/inspect", "GET" -> inspect(v)
    "rbac", _ | "rbac/inspect", _ -> Ok(wrong_method("GET"))
    "rbac/permissions", "POST" -> save_permission(v)
    "rbac/permissions", "DELETE" -> delete_permission(v)
    "rbac/roles", "POST" -> save_role(v)
    "rbac/roles", "DELETE" -> delete_role(v)
    "rbac/groups", "POST" -> save_group(v)
    "rbac/groups", "DELETE" -> delete_group(v)
    "rbac/permissions", _ | "rbac/roles", _ | "rbac/groups", _ ->
      Ok(wrong_method("POST, DELETE"))
    _, _ -> Error(Refused(404, "Unknown admin API endpoint"))
  }
}

fn schema(v: Visit) -> Answer {
  let #(items, groups) =
    discover(v, ability(v.cfg) != "" || v.cfg.guard != None)
  // (none while the database can't be read: the console's other pages go on)
  let number_of = fn(found) {
    case found {
      Ok(list) -> JInt(list.length(list))
      Error(_) -> JInt(0)
    }
  }
  let count = fn(kind) { list.count(items, fn(i) { i.kind == kind }) }
  let number = fn(n) { JInt(n) }
  let user = case v.console {
    JNull -> shown(v.user)
    u -> u
  }
  ok([
    #("title", JStr(title(v))),
    #("prefix", JStr(v.cfg.prefix)),
    #("framework", port_info.framework(v.project.extension)),
    #("features", dev_json.strings(port_info.admin_features)),
    #("text", port_info.admin_text()),
    #("rpcPath", JStr("/_lyn/rpc")),
    #("studioUrl", studio_url(v)),
    #(
      "mode",
      JStr(case is_guarded(v.cfg) {
        True -> "guarded"
        False -> "dev-loopback"
      }),
    ),
    #("loggedIn", JBool(user != JNull)),
    #(
      "loginAvailable",
      JBool(v.cfg.authenticate != None || has_env_account() || has_accounts()),
    ),
    #("user", user),
    #(
      "rbacSummary",
      JObj([
        #("permissions", number_of(rbac.catalog(permission_keys(v)))),
        #("roles", number_of(rbac.list_roles())),
        #("groups", number_of(rbac.list_groups())),
      ]),
    ),
    #(
      "counts",
      JObj([
        #("total", number(list.length(items))),
        #("groups", number(list.length(groups))),
        #("endpoints", number(count("endpoint"))),
        #("rpcs", number(count("rpc"))),
        #("adminRpcs", number(count("admin_rpc"))),
        #("byType", tally(list.map(items, fn(i) { i.panel_type }))),
      ]),
    ),
    #("groups", JArr(list.map(groups, group_json))),
    #("items", JArr(list.map(items, item_json))),
  ])
}

/// How often each of them is there.
fn tally(names: List(String)) -> JVal {
  list.fold(names, dict.new(), fn(all, n) {
    dict.upsert(all, n, fn(before) { option.unwrap(before, 0) + 1 })
  })
  |> dict.to_list
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  |> list.map(fn(p) { #(p.0, JInt(p.1)) })
  |> JObj
}

// --- What there is ---

type Item {
  Item(
    id: String,
    kind: String,
    group: String,
    group_slug: String,
    group_order: Option(Int),
    panel_type: String,
    title: String,
    description: String,
    icon: String,
    order: Int,
    ability: String,
    method: String,
    path: String,
    function: String,
    placeholders: List(String),
    columns: List(String),
    attributes: List(String),
    source: String,
    confirm: String,
    danger: Bool,
    auto_load: Bool,
    submit_label: String,
    discovery: String,
    params: List(Param),
    runs: Runs,
  )
}

type Param {
  Param(
    name: String,
    value_type: String,
    input: String,
    source: String,
    required: Bool,
    default: JVal,
    field: Field,
  )
}

/// What an item runs.
type Runs {
  Endpoint(EndpointRoute)
  Function(RpcSpec)
  Added(Handler)
  Panel(Handler)
}

type Group {
  Group(
    name: String,
    slug: String,
    icon: String,
    order: Int,
    description: String,
    types: List(String),
  )
}

/// `filter`: without what the visitor may not use.
fn discover(v: Visit, filter: Bool) -> #(List(Item), List(Group)) {
  let items =
    list.flatten([
      list.filter_map(v.routes.endpoints, endpoint_item(v, _)),
      list.filter_map(functions(v), function_item(v, _)),
      list.map(kept(added_key), added_item),
      list.map(all_panels(), panel_item),
    ])
    |> list.filter(fn(i) { !filter || may_use(v, i) })
    |> list.sort(fn(a, b) {
      int.compare(a.order, b.order)
      |> order.break_tie(string.compare(
        string.lowercase(a.title),
        string.lowercase(b.title),
      ))
      |> order.break_tie(string.compare(a.id, b.id))
    })
  let groups = groups_of(items)
  let slug_of = fn(i: Item) {
    list.find(groups, fn(g) {
      string.lowercase(g.name) == string.lowercase(i.group)
    })
    |> result.map(fn(g) { g.slug })
    |> result.unwrap("general")
  }
  #(list.map(items, fn(i) { Item(..i, group_slug: slug_of(i)) }), groups)
}

/// The tabs in their order. Two groups never share one: "R&D" and "R D", or two names
/// without a Latin letter, come to the same slug.
fn groups_of(items: List(Item)) -> List(Group) {
  let registered = all_groups()
  let key = fn(i: Item) { string.lowercase(i.group) }
  list.map(items, key)
  |> list.unique
  |> list.map(fn(k) {
    let own = list.filter(items, fn(i) { key(i) == k })
    let types = list.map(own, fn(i) { i.panel_type })
    let first_order = list.map(own, fn(i) { i.order }) |> list.reduce(int.min)
    let said_order =
      list.filter_map(own, fn(i) { option.to_result(i.group_order, Nil) })
      |> list.reduce(int.min)
    case list.find(registered, fn(g) { string.lowercase(g.name) == k }), own {
      Ok(g), _ ->
        Group(g.name, slug(g.name), g.icon, g.order, g.description, types)
      _, [first, ..] ->
        Group(
          first.group,
          slug(first.group),
          "",
          said_order |> result.or(first_order) |> result.unwrap(100),
          "",
          types,
        )
      _, [] -> Group(k, slug(k), "", 100, "", types)
    }
  })
  |> list.sort(fn(a, b) {
    int.compare(a.order, b.order)
    |> order.break_tie(string.compare(
      string.lowercase(a.name),
      string.lowercase(b.name),
    ))
  })
  |> list.fold(#([], ["overview", "rbac", "docs"]), fn(acc, g) {
    let free = free_slug(g.slug, 2, acc.1)
    #([Group(..g, slug: free), ..acc.0], [free, ..acc.1])
  })
  |> fn(done) { list.reverse(done.0) }
}

fn free_slug(base: String, n: Int, taken: List(String)) -> String {
  let numbered = base <> "-" <> int.to_string(n)
  case list.contains(taken, base), list.contains(taken, numbered) {
    False, _ -> base
    True, False -> numbered
    True, True -> free_slug(base, n + 1, taken)
  }
}

fn slug(text: String) -> String {
  let s =
    ffi.regex_replace_all(string.lowercase(text), "[^a-z0-9]+", "-")
    |> ffi.regex_replace_all("\\A-+|-+\\z", "")
  case s {
    "" -> "general"
    _ -> s
  }
}

/// "admin_list_users" and "users.list" as a title.
fn humanize(text: String) -> String {
  ffi.regex_replace_all(text, "([a-z])([A-Z])", "\\1 \\2")
  |> ffi.regex_replace_all("[_\\-.\\s]+", " ")
  |> string.lowercase
  |> string.split(" ")
  |> list.filter(fn(w) { w != "" })
  |> list.map(string.capitalise)
  |> string.join(" ")
}

fn may_use(v: Visit, item: Item) -> Bool {
  case item.ability, v.user {
    "", _ -> True
    _, JNull ->
      case is_guarded(v.cfg) {
        True -> False
        False -> !env.is_production()
      }
    needed, u -> permissions.allowed_for(needed, u) || is_env_admin(v)
  }
}

fn is_env_admin(v: Visit) -> Bool {
  json.get_str(v.console, "id", "") == "env-admin"
  && string.starts_with(auth.session_get_str(mark_key, ""), "env:")
}

/// The project's functions: those of its `.lyngl` files, and those registered in Gleam.
fn functions(v: Visit) -> List(admin_item.Function) {
  let own = admin_item.functions(v.project.root_dir)
  let in_gleam =
    rpc.all()
    |> list.filter(fn(s) { !source_file.is(s.source_file) })
    |> list.map(fn(s) { admin_item.Function(s, None, "", 0, True) })
  list.append(own, in_gleam)
}

fn function_item(v: Visit, f: admin_item.Function) -> Result(Item, Nil) {
  let name = f.spec.name
  let kind = case f.server && rpc.is_exposed(name) {
    True -> "rpc"
    False -> "admin_rpc"
  }
  let marked = option.or(f.options, described(name))
  use #(options, discovery) <- result.map(case marked {
    Some(o) -> if_true(!o.hidden, #(o, "attribute"))
    None ->
      if_true(
        v.cfg.include_all || { v.cfg.auto_discover && is_admin_function(f) },
        #(inferred(name, "", "", f.spec.params != []), "convention"),
      )
  })
  let params =
    list.map(f.spec.params, fn(p) {
      let field =
        list.key_find(options.fields, p.name)
        |> result.unwrap(admin_item.field)
      param(
        p.name,
        value_type(p.param_type),
        "arg",
        !p.optional,
        p.default,
        field,
      )
    })
  let file = project.rel_path(f.spec.source_file, v.project.root_dir)
  Item(
    ..base(options, name, params),
    id: kind <> ":" <> name,
    kind: kind,
    description: case options.description {
      "" -> f.doc
      d -> d
    },
    ability: case options.ability, f.spec.attrs.permissions {
      "", [first, ..] -> first
      a, _ -> a
    },
    attributes: rpc.describe(f.spec.attrs),
    source: case f.line {
      0 -> file
      line -> file <> ":" <> int.to_string(line)
    },
    discovery: discovery,
    runs: Function(f.spec),
  )
}

/// A name that begins with `admin_`, a file called admin, or a guard for admins.
fn is_admin_function(f: admin_item.Function) -> Bool {
  let file = source_file.name(f.spec.source_file) |> string.lowercase
  let guards = list.append(f.spec.attrs.abilities, f.spec.attrs.permissions)
  string.starts_with(string.lowercase(f.spec.name), "admin_")
  || {
    source_file.is(f.spec.source_file)
    && ffi.regex_match(file, "\\A(admin|admin_.*|.*_admin)\\z")
  }
  || list.any(guards, fn(g) { string.contains(string.lowercase(g), "admin") })
}

fn endpoint_item(v: Visit, ep: EndpointRoute) -> Result(Item, Nil) {
  let path = string.lowercase(ep.pattern)
  let by_path =
    path == "/admin"
    || string.starts_with(path, "/admin/")
    || path == "/api/admin"
    || string.contains(path, "/admin/")
  use #(options, discovery) <- result.map(
    case described(ep.method <> " " <> ep.pattern) {
      Some(o) -> if_true(!o.hidden, #(o, "attribute"))
      None ->
        if_true(v.cfg.include_all || { v.cfg.auto_discover && by_path }, #(
          inferred(ep.name, ep.method, ep.pattern, False),
          "convention",
        ))
    },
  )
  let from_path =
    list.filter_map(ep.segments, fn(s) {
      case s {
        ParamSeg(name, kind) -> Ok(#(name, value_type(kind)))
        CatchAllSeg(name) -> Ok(#(name, "string"))
        _ -> Error(Nil)
      }
    })
  let field = fn(name) {
    list.key_find(options.fields, name) |> result.unwrap(admin_item.field)
  }
  let takes_body = list.contains(["POST", "PUT", "PATCH"], ep.method)
  let params =
    list.append(
      list.map(from_path, fn(p) {
        param(p.0, p.1, "path", True, JNull, field(p.0))
      }),
      list.filter(options.fields, fn(f) {
        list.key_find(from_path, f.0) == Error(Nil)
      })
        |> list.map(fn(f) {
          let source = case string.lowercase({ f.1 }.input), takes_body {
            "file", _ -> "file"
            _, True -> "body"
            _, False -> "query"
          }
          param(f.0, type_of_input({ f.1 }.input), source, True, JNull, f.1)
        }),
    )
  Item(
    ..base(options, ep.name, params),
    id: "endpoint:" <> ep.method <> ":" <> ep.pattern,
    kind: "endpoint",
    description: options.description,
    ability: case options.ability, ep.attrs.permissions {
      "", [first, ..] -> first
      a, _ -> a
    },
    method: ep.method,
    path: string.replace(ep.pattern, "{...", "{"),
    placeholders: list.map(from_path, fn(p) { p.0 }),
    attributes: rpc.describe(ep.attrs),
    source: ep.source_file,
    discovery: discovery,
    runs: Endpoint(ep),
  )
}

fn added_item(a: #(String, Options, Handler)) -> Item {
  let #(id, options, handler) = a
  let params =
    list.map(options.fields, fn(f) {
      param(f.0, type_of_input({ f.1 }.input), "arg", True, JNull, f.1)
    })
  Item(
    ..base(options, id, params),
    id: "registered:" <> id,
    description: options.description,
    ability: options.ability,
    source: ffi.function_name(handler).0,
    runs: Added(handler),
  )
}

fn panel_item(p: AdminPanel) -> Item {
  let optional = fn(name) {
    #(name, admin_item.Field(..admin_item.field, required: Some(False)))
  }
  let options =
    Options(
      ..admin_item.options,
      group: p.group,
      panel_type: case p.panel_type {
        "metrics" -> "stats"
        other -> other
      },
      title: p.title,
      description: p.description,
      order: p.order,
      ability: p.permission,
      columns: p.columns,
      confirm: p.confirm,
      danger: p.danger,
      fields: case p.panel_type {
        "form" -> list.map(p.columns, optional)
        // the page puts the file's text into a parameter of this name
        "import" -> [optional("csv")]
        _ -> []
      },
    )
  Item(..added_item(#(p.id, options, p.handler)), runs: Panel(p.handler))
}

fn base(options: Options, name: String, params: List(Param)) -> Item {
  let known = list.contains(admin_item.types, options.panel_type)
  let panel_type = case options.panel_type, known {
    "", _ -> "action"
    t, True -> t
    _, False -> "custom"
  }
  let or = fn(value, usual) {
    case string.trim(value) {
      "" -> usual
      t -> t
    }
  }
  let reads =
    list.contains(["table", "stats", "chart", "log", "detail"], panel_type)
  let asks = list.any(params, fn(p) { p.required && p.default == JNull })
  Item(
    id: "",
    kind: "admin_rpc",
    group: or(options.group, "General"),
    group_slug: "",
    group_order: options.group_order,
    panel_type: panel_type,
    title: or(options.title, humanize(name)),
    description: "",
    icon: options.icon,
    order: options.order,
    ability: "",
    method: "POST",
    path: "",
    function: name,
    placeholders: [],
    columns: options.columns,
    attributes: [],
    source: "",
    confirm: options.confirm,
    danger: options.danger,
    auto_load: option.unwrap(options.auto_load, reads && !asks),
    submit_label: or(options.submit_label, case panel_type {
      "table" | "log" -> "Load"
      "stats" | "chart" | "detail" -> "Fetch"
      "form" -> "Submit"
      "action" -> "Run Action"
      "import" -> "Import CSV"
      _ -> "Execute"
    }),
    discovery: "registered",
    params: params,
    runs: Added(fn(_, _) { Error("Nothing to run") }),
  )
}

fn param(
  name: String,
  usual_type: String,
  source: String,
  required: Bool,
  default: JVal,
  field: Field,
) -> Param {
  let value_type = case
    list.contains(admin_item.value_types, field.value_type)
  {
    True -> field.value_type
    False -> usual_type
  }
  Param(
    name: name,
    value_type: value_type,
    input: case field.input, field.choices {
      "", [] -> input_of(name, value_type)
      "", _ -> "select"
      given, _ -> string.lowercase(given)
    },
    source: source,
    required: option.unwrap(field.required, required),
    default: case field.default {
      JNull -> default
      d -> d
    },
    field: field,
  )
}

/// A parameter's type as the page knows it.
fn value_type(kind: String) -> String {
  let k = string.lowercase(kind)
  let is = fn(names) { list.any(names, string.starts_with(k, _)) }
  case is(["int"]), is(["float", "double", "number"]), is(["bool"]) {
    True, _, _ -> "int"
    _, True, _ -> "float"
    _, _, True -> "bool"
    _, _, _ ->
      case is(["string"]), is(["array", "list", "object", "map"]) {
        True, _ -> "string"
        _, True -> "array"
        _, _ -> "mixed"
      }
  }
}

fn type_of_input(input: String) -> String {
  case string.lowercase(input) {
    "number" -> "float"
    "checkbox" -> "bool"
    "json" -> "array"
    _ -> "string"
  }
}

fn input_of(name: String, value_type: String) -> String {
  let like = ffi.regex_match(string.lowercase(name), _)
  case value_type {
    "bool" -> "checkbox"
    "int" | "float" -> "number"
    "array" -> "json"
    _ ->
      [
        #("(password|passwd|secret|token)", "password"),
        #("email", "email"),
        #("(\\Adate\\z|_date\\z)", "date"),
        #("(\\Aurl\\z|_url\\z|website|endpoint|webhook)", "url"),
        #(
          "(body|content|description|notes|bio|message|reason|sql|json|payload|markdown|html)",
          "textarea",
        ),
      ]
      |> list.find(fn(p) { like(p.0) })
      |> result.map(fn(p) { p.1 })
      |> result.unwrap("text")
  }
}

/// What the name (and an endpoint's method and path) says about something that isn't
/// marked.
fn inferred(
  name: String,
  method: String,
  path: String,
  has_params: Bool,
) -> Options {
  let lower = string.replace(string.lowercase(name), ".", "_")
  let like = ffi.regex_match(lower, _)
  let group =
    string.split(path, "/")
    |> list.filter(fn(s) {
      s != ""
      && !string.starts_with(s, "{")
      && !list.contains(["api", "admin"], string.lowercase(s))
    })
    |> list.first
    |> result.map(humanize)
    |> result.unwrap("General")
  let words =
    "\\A(admin_)?(delete|remove|purge|prune|clear|reset|flush|run|trigger|dispatch|revoke|suspend|ban)_"
  let kinds = [
    #(like("\\A(admin_)?(import_|csv_import|bulk_import)"), "import"),
    #(like("(stats|metrics|kpi|summary|overview|counts)"), "stats"),
    #(like("(audit|log|logs|activity|activities|events|feed|history)"), "log"),
    #(like("(chart|breakdown|series|trend|distribution)"), "chart"),
    #(like("(health|status|info|config|detail|inspect|get_|show_)"), "detail"),
    #(
      method == "GET"
        || like("\\A(admin_)?(list|all|search|find|browse|fetch)_"),
      "table",
    ),
    #(method == "DELETE" || like(words), "action"),
    #(has_params, "form"),
  ]
  let danger =
    method == "DELETE"
    || like(
      "(delete|remove|purge|prune|flush|revoke|reset|drop|destroy|(\\A|_)ban(_|\\z)|suspend)",
    )
  Options(
    ..admin_item.options,
    group: group,
    panel_type: list.find(kinds, fn(k) { k.0 })
      |> result.map(fn(k) { k.1 })
      |> result.unwrap("action"),
    danger: danger,
    confirm: case danger {
      True -> "Are you sure you want to run " <> humanize(name) <> "?"
      False -> ""
    },
  )
}

fn number_or_null(n: Option(Int)) -> JVal {
  case n {
    Some(n) -> JInt(n)
    None -> JNull
  }
}

fn group_json(g: Group) -> JVal {
  JObj([
    #("name", JStr(g.name)),
    #("slug", JStr(g.slug)),
    #("icon", JStr(g.icon)),
    #("order", JInt(g.order)),
    #("description", JStr(g.description)),
    #("count", JInt(list.length(g.types))),
    #("types", tally(g.types)),
  ])
}

fn item_json(i: Item) -> JVal {
  JObj([
    #("id", JStr(i.id)),
    #("kind", JStr(i.kind)),
    #("group", JStr(i.group)),
    #("groupSlug", JStr(i.group_slug)),
    #("groupOrder", number_or_null(i.group_order)),
    #("type", JStr(i.panel_type)),
    #("title", JStr(i.title)),
    #("description", JStr(i.description)),
    #("icon", JStr(i.icon)),
    #("order", JInt(i.order)),
    #("ability", dev_json.or_null(i.ability)),
    #("method", JStr(i.method)),
    #("path", dev_json.or_null(i.path)),
    #("fn", JStr(i.function)),
    #("placeholders", dev_json.strings(i.placeholders)),
    #("hasUpload", JBool(list.any(i.params, fn(p) { p.input == "file" }))),
    #("columns", dev_json.strings(i.columns)),
    #("attributes", dev_json.strings(i.attributes)),
    #("source", JStr(i.source)),
    #("confirm", dev_json.or_null(i.confirm)),
    #("danger", JBool(i.danger)),
    #("autoLoad", JBool(i.auto_load)),
    #("submitLabel", JStr(i.submit_label)),
    #("discovery", JStr(i.discovery)),
    #("params", JArr(list.map(i.params, param_json))),
  ])
}

fn param_json(p: Param) -> JVal {
  JObj([
    #("name", JStr(p.name)),
    #(
      "label",
      JStr(case p.field.label {
        "" -> humanize(p.name)
        l -> l
      }),
    ),
    #("valueType", JStr(p.value_type)),
    #("input", JStr(p.input)),
    #("source", JStr(p.source)),
    #("required", JBool(p.required)),
    #("nullable", JBool(False)),
    #("default", dev_json.cell(p.default)),
    #("placeholder", JStr(p.field.placeholder)),
    #("help", JStr(p.field.help)),
    #(
      "options",
      JArr(
        list.map(p.field.choices, fn(c) {
          JObj([#("value", JStr(c.0)), #("label", JStr(c.1))])
        }),
      ),
    ),
    #("min", bound(p.field.min)),
    #("max", bound(p.field.max)),
    #("step", case p.field.step, p.value_type {
      JNull, "int" -> JStr("1")
      JNull, "float" -> JStr("any")
      step, _ -> bound(step)
    }),
    #("rows", JInt(p.field.rows)),
  ])
}

fn bound(v: JVal) -> JVal {
  case v {
    JInt(_) | JFloat(_) | JStr(_) -> dev_json.cell(v)
    _ -> JNull
  }
}

// --- Running one ---

/// What came of it: a value, or a status with a message, the fields that are wrong, and
/// what else the target answered.
type Outcome =
  Result(JVal, #(Int, String, List(#(String, JVal))))

fn invoke(v: Visit) -> Answer {
  use body <- result.try(dev_json.body(v.req))
  use id <- result.try(dev_json.needed(
    body,
    "id",
    400,
    "Specify an admin item id",
  ))
  use args <- result.try(case json.get(body, "args") {
    JNull -> Ok(JObj([]))
    JObj(_) as given -> Ok(given)
    _ -> Error(Refused(422, "\"args\" must be an object"))
  })
  let #(items, _) = discover(v, False)
  use item <- result.try(
    list.find(items, fn(i) { i.id == id || i.id == "registered:" <> id })
    |> result.replace_error(Refused(
      404,
      "Unknown admin action '" <> string.slice(id, 0, 200) <> "'",
    )),
  )
  use <- bool.guard(!may_use(v, item), Error(Refused(403, "Forbidden")))
  let started = ffi.now_us()
  let outcome = case ffi.attempt(fn() { run(v, item, args) }) {
    Ok(done) -> done
    Error(message) -> Error(#(500, crashed(message), []))
  }
  let took = JFloat(profiler.ms(ffi.now_us() - started))
  Ok(case outcome {
    Ok(value) ->
      http.response_json(
        JObj([
          #("ok", JBool(True)),
          #("status", JInt(200)),
          #("result", dev_json.cell(value)),
          #("durationMs", took),
        ]),
        200,
      )
    Error(#(status, message, more)) ->
      http.response_json(
        JObj(list.append(
          [
            #("ok", JBool(False)),
            #("status", JInt(status)),
            #("error", JStr(mask.message(message))),
            #("durationMs", took),
          ],
          more,
        )),
        status,
      )
  })
}

fn run(v: Visit, item: Item, args: JVal) -> Outcome {
  let given = list.filter_map(item.params, given_value(_, args))
  case item.runs {
    Panel(handler) ->
      handler(
        JObj(
          list.fold(given, json.get_pairs(args), fn(all, p) {
            list.key_set(all, p.0, p.1)
          }),
        ),
        v.req,
      )
      |> result.map_error(fn(message) { #(400, message, []) })
    Added(handler) -> {
      use values <- result.try(typed(item.params, given))
      handler(JObj(values), v.req)
      |> result.map_error(fn(message) { #(422, message, []) })
    }
    Function(spec) ->
      rpc.call(spec, JObj(given), v.req)
      |> result.map_error(fn(f) {
        case f.field {
          "" -> #(f.status, f.message, [])
          field -> wrong_field(field, f.message)
        }
      })
    Endpoint(ep) -> run_endpoint(v, ep, item, given, args)
  }
}

fn wrong_field(
  field: String,
  message: String,
) -> #(Int, String, List(#(String, JVal))) {
  #(422, message, [
    #("errors", JObj([#(field, JArr([JStr(message)]))])),
  ])
}

/// A named argument. An optional field that was left empty has its default, or isn't
/// given at all.
fn given_value(p: Param, args: JVal) -> Result(#(String, JVal), Nil) {
  case json.get(args, p.name), p.default {
    JNull, JNull -> Error(Nil)
    JNull, default | JStr(""), default if default != JNull ->
      Ok(#(p.name, default))
    JStr(""), JNull if p.value_type != "string" && p.value_type != "mixed" ->
      Error(Nil)
    value, _ -> Ok(#(p.name, value))
  }
}

/// The values, when each has the type its field says.
fn typed(
  params: List(Param),
  given: List(#(String, JVal)),
) -> Result(List(#(String, JVal)), #(Int, String, List(#(String, JVal)))) {
  list.try_map(params, fn(p) {
    let kind = case p.value_type {
      "mixed" | "array" -> "any"
      t -> t
    }
    let spec = ParamSpec(p.name, kind, !p.required, JNull)
    let sent = case list.key_find(given, p.name) {
      Ok(value) -> [value]
      Error(_) -> []
    }
    case rpc.validate_typed_args([spec], sent) {
      Ok([value]) -> Ok(#(p.name, value))
      Ok(_) -> Ok(#(p.name, JNull))
      Error(message) -> Error(wrong_field(p.name, message))
    }
  })
}

/// The endpoint gets the request it would get at its own address: the values of its
/// path, a query or a JSON body, and not the console's own request.
fn run_endpoint(
  v: Visit,
  ep: EndpointRoute,
  item: Item,
  given: List(#(String, JVal)),
  args: JVal,
) -> Outcome {
  let from = fn(source) {
    list.filter(given, fn(g) {
      list.any(item.params, fn(p) { p.name == g.0 && p.source == source })
    })
  }
  let undeclared =
    list.filter(json.get_pairs(args), fn(a) {
      a.1 != JNull && !list.any(item.params, fn(p) { p.name == a.0 })
    })
  let in_path = from("path")
  use path_values <- result.try(
    list.filter_map(ep.segments, fn(s) {
      case s {
        ParamSeg(name, kind) -> Ok(#(name, kind))
        CatchAllSeg(name) -> Ok(#(name, "string"))
        _ -> Error(Nil)
      }
    })
    |> list.try_map(fn(p) {
      let #(name, kind) = p
      let sent =
        list.key_find(in_path, name)
        |> result.map(json.as_str)
        |> result.unwrap("")
      case sent, routing.cast_url_param(sent, kind) {
        "", _ -> Error(wrong_field(name, "'" <> name <> "' is required."))
        _, Ok(value) -> Ok(#(name, value))
        _, Error(_) ->
          Error(wrong_field(
            name,
            "'" <> name <> "' must be " <> a_type(kind) <> ".",
          ))
      }
    }),
  )
  let has_body = !list.contains(["GET", "HEAD", "DELETE"], ep.method)
  let as_text = fn(pairs: List(#(String, JVal))) {
    list.map(pairs, fn(p) {
      #(p.0, case p.1 {
        JArr(_) | JObj(_) -> json.encode(p.1)
        other -> json.as_str(other)
      })
    })
  }
  let query =
    as_text(case has_body {
      True -> from("query")
      False -> list.append(from("query"), undeclared)
    })
  let body = case has_body {
    True -> json.encode(JObj(list.append(from("body"), undeclared)))
    False -> ""
  }
  let path =
    list.fold(path_values, item.path, fn(path, p) {
      string.replace(path, "{" <> p.0 <> "}", html.url_encode(json.as_str(p.1)))
    })
  let own =
    list.filter(v.req.headers, fn(h) {
      !list.contains(["content-type", "content-length", "x-lyn-admin"], h.0)
    })
  let target =
    Request(
      ..v.req,
      method: ep.method,
      path: path,
      raw_target: case query {
        [] -> path
        _ ->
          path
          <> "?"
          <> string.join(
            list.map(query, fn(q) {
              html.url_encode(q.0) <> "=" <> html.url_encode(q.1)
            }),
            "&",
          )
      },
      query: query,
      headers: case has_body {
        True -> [#("content-type", "application/json"), ..own]
        False -> own
      },
      body: ffi.bin_from_utf8(body),
      fields: [],
      files: [],
    )
  let res = routing.run_endpoint(ep, target, path_values)
  let text = http.response_body_text(res)
  let value = case json.parse(text), http.response_header(res, "Location") {
    Ok(v), _ -> v
    Error(_), "" -> JStr(text)
    Error(_), to -> JObj([#("location", JStr(to))])
  }
  case res.status < 400 {
    True -> Ok(value)
    False -> {
      let message = case json.get(value, "error") {
        JStr(m) if m != "" -> m
        _ -> http.status_reason(res.status)
      }
      Error(
        #(res.status, message, case json.get(value, "errors") {
          JObj(_) as errors -> [#("errors", errors), #("data", value)]
          _ -> [#("data", value)]
        }),
      )
    }
  }
}

fn a_type(kind: String) -> String {
  case string.lowercase(kind) {
    "int" | "integer" -> "a whole number"
    "float" | "double" -> "a number"
    "bool" | "boolean" -> "true or false"
    _ -> "text"
  }
}

// --- Access Control ---

fn may_use_rbac(v: Visit) -> Bool {
  is_unlimited(v) || permissions.allowed_for("admin.rbac", v.user)
}

/// May change every role and group, not only hand out what they hold.
fn is_unlimited(v: Visit) -> Bool {
  case ability(v.cfg), v.cfg.guard, v.user {
    "", None, _ -> True
    _, guard, JNull -> guard != None
    _, _, u -> is_administrator(u)
  }
}

fn may_hand_out(v: Visit, keys: List(String)) -> Result(Nil, Refused) {
  use <- bool.guard(is_unlimited(v), Ok(Nil))
  let held = permissions.effective_permissions_for(v.user)
  list.try_each(keys, fn(k) {
    case list.any(held, permissions.matches_perm(_, k)) {
      True -> Ok(Nil)
      False ->
        Error(Refused(
          403,
          "This needs the '"
            <> k
            <> "' permission, which your account doesn't have.",
        ))
    }
  })
}

/// Where the app asks for permissions, for the list of permission objects.
fn permission_keys(v: Visit) -> List(#(String, JVal)) {
  let source = fn(tag, component, file, line) {
    JObj([
      #("kind", JStr("component_attr")),
      #("tag", JStr(tag)),
      #("component", JStr(component)),
      #("file", JStr(file)),
      #("line", JInt(line)),
    ])
  }
  let rel = project.rel_path(_, v.project.root_dir)
  let guards = fn(name, attrs: rpc.RouteAttrs, file) {
    list.map(attrs.permissions, fn(k) {
      #(k, source("@Permission(...)", name, rel(file), 0))
    })
  }
  let asked = fn(name, o: Option(Options), file, line) {
    case o {
      Some(Options(ability: a, ..)) if a != "" -> [
        #(a, source("@Admin(ability: ...)", name, rel(file), line)),
      ]
      _ -> []
    }
  }
  list.flatten([
    graph.permission_keys(v.project),
    list.flat_map(functions(v), fn(f) {
      let spec = f.spec
      list.append(
        // (those of `.lyngl` files are in the graph's list)
        case source_file.is(spec.source_file) {
          True -> []
          False -> guards(spec.name, spec.attrs, spec.source_file)
        },
        asked(
          spec.name,
          option.or(f.options, described(spec.name)),
          spec.source_file,
          f.line,
        ),
      )
    }),
    list.flat_map(v.routes.endpoints, fn(ep) {
      list.append(
        guards(ep.name, ep.attrs, ep.source_file),
        asked(
          ep.name,
          described(ep.method <> " " <> ep.pattern),
          ep.source_file,
          0,
        ),
      )
    }),
    list.map(kept(added_key), added_item)
      |> list.append(list.map(all_panels(), panel_item))
      |> list.filter(fn(i) { i.ability != "" })
      |> list.map(fn(i) {
        #(i.ability, source("admin.add(...)", i.function, i.source, 0))
      }),
  ])
}

fn access_control(v: Visit) -> Answer {
  use objects <- from_database(rbac.catalog(permission_keys(v)))
  use roles <- from_database(rbac.list_roles())
  use groups <- from_database(rbac.list_groups())
  // (nobody can be told from another without an id)
  let users =
    list.filter(auth.accounts(200), fn(u) { json.get_str(u, "id", "") != "" })
  ok([
    #("dbAvailable", JBool(db.is_configured())),
    #("permissions", JArr(objects)),
    #("roles", JArr(roles)),
    #("groups", JArr(groups)),
    #("users", JArr(list.map(users, listed_user))),
  ])
}

fn listed_user(u: JVal) -> JVal {
  let id = json.get_str(u, "id", "")
  let text = fn(k) { json.get_str(u, k, "") }
  JObj([
    #("id", JStr(id)),
    #(
      "name",
      JStr(
        [json.get_str(shown(u), "name", ""), text("email")]
        |> list.find(fn(n) { n != "" })
        |> result.unwrap("#" <> id),
      ),
    ),
    #("email", JStr(text("email"))),
    #("role", JStr(text("role"))),
  ])
}

/// A mistake in what was sent, or a database that fails.
fn from_database(
  done: Result(a, rbac.Problem),
  next: fn(a) -> Result(b, Refused),
) -> Result(b, Refused) {
  case done {
    Ok(value) -> next(value)
    Error(rbac.NotAllowed(message)) -> Error(Refused(422, message))
    Error(rbac.Broken(message)) -> Error(Refused(500, crashed(message)))
  }
}

/// What to delete: the body's field or, without a body, the query's.
fn to_delete(v: Visit, key: String) -> Result(JVal, Refused) {
  case ffi.bin_size(v.req.body), http.query_param(v.req, key, "") {
    0, asked if asked != "" -> Ok(JObj([#(key, JStr(asked))]))
    _, _ -> dev_json.body(v.req)
  }
}

fn save_permission(v: Visit) -> Answer {
  use body <- result.try(dev_json.body(v.req))
  use key <- result.try(dev_json.text(body, "key"))
  use label <- result.try(dev_json.text(body, "label"))
  use category <- result.try(dev_json.text(body, "category"))
  use description <- result.try(dev_json.text(body, "description"))
  use _ <- result.try(may_hand_out(v, [key]))
  use saved <- from_database(rbac.save_permission(
    key,
    label,
    category,
    description,
  ))
  ok([#("permission", saved)])
}

fn delete_permission(v: Visit) -> Answer {
  use body <- result.try(to_delete(v, "key"))
  use key <- result.try(dev_json.needed(
    body,
    "key",
    400,
    "Permission key is required",
  ))
  // (it is taken away from every role that has it)
  use _ <- result.try(may_hand_out(v, [key]))
  use gone <- from_database(rbac.delete_permission(key))
  ok([#("deleted", JBool(gone))])
}

fn an_id(n: Int) -> Option(Int) {
  case n {
    0 -> None
    _ -> Some(n)
  }
}

fn save_role(v: Visit) -> Answer {
  use body <- result.try(dev_json.body(v.req))
  use id <- result.try(dev_json.row_id(body, "id"))
  use name <- result.try(dev_json.text(body, "name"))
  use slug <- result.try(dev_json.text(body, "slug"))
  use description <- result.try(dev_json.text(body, "description"))
  use keys <- result.try(dev_json.texts(body, "permissions"))
  use before <- from_database(rbac.role_permissions(id))
  use _ <- result.try(may_hand_out(v, list.append(keys, before)))
  use saved <- from_database(rbac.save_role(
    an_id(id),
    name,
    slug,
    description,
    keys,
  ))
  ok([#("role", saved)])
}

fn delete_role(v: Visit) -> Answer {
  use body <- result.try(to_delete(v, "id"))
  use id <- result.try(dev_json.row_id(body, "id"))
  use <- bool.guard(id == 0, Error(Refused(400, "Role id is required")))
  use before <- from_database(rbac.role_permissions(id))
  use _ <- result.try(may_hand_out(v, before))
  use gone <- from_database(rbac.delete_role(id))
  ok([#("deleted", JBool(gone))])
}

fn save_group(v: Visit) -> Answer {
  use body <- result.try(dev_json.body(v.req))
  use id <- result.try(dev_json.row_id(body, "id"))
  use name <- result.try(dev_json.text(body, "name"))
  use slug <- result.try(dev_json.text(body, "slug"))
  use description <- result.try(dev_json.text(body, "description"))
  use role_ids <- result.try(dev_json.row_ids(body, "roleIds"))
  use members <- result.try(dev_json.texts(body, "memberIds"))
  use given <- from_database(list.try_map(role_ids, rbac.role_permissions))
  use before <- from_database(rbac.group_permissions(id))
  use _ <- result.try(may_hand_out(v, list.append(list.flatten(given), before)))
  use saved <- from_database(rbac.save_group(
    an_id(id),
    name,
    slug,
    description,
    role_ids,
    members,
  ))
  ok([#("group", saved)])
}

fn delete_group(v: Visit) -> Answer {
  use body <- result.try(to_delete(v, "id"))
  use id <- result.try(dev_json.row_id(body, "id"))
  use <- bool.guard(id == 0, Error(Refused(400, "User group id is required")))
  use before <- from_database(rbac.group_permissions(id))
  use _ <- result.try(may_hand_out(v, before))
  use gone <- from_database(rbac.delete_group(id))
  ok([#("deleted", JBool(gone))])
}

fn inspect(v: Visit) -> Answer {
  let id = string.trim(http.query_param(v.req, "userId", ""))
  use <- bool.guard(id == "", Error(Refused(400, "Specify userId")))
  let account = auth.find_account(id, "")
  let user = result.unwrap(account, JObj([#("id", JStr(id))]))
  use rbac.Membership(groups, roles) <- from_database(rbac.membership(
    id,
    json.get_str(user, "role", ""),
  ))
  // (without a list of accounts, whoever has a group or a role is somebody)
  let is_somebody =
    result.is_ok(account)
    || { !has_accounts() && { groups != [] || roles != [] } }
  use <- bool.guard(
    !is_somebody,
    Error(Refused(404, "No user has the id " <> string.slice(id, 0, 200))),
  )
  let check = case string.trim(http.query_param(v.req, "check", "")) {
    "" -> []
    key -> [
      #(
        "check",
        JObj([
          #("key", JStr(key)),
          #("allowed", JBool(permissions.allowed_for(key, user))),
        ]),
      ),
    ]
  }
  ok(list.append(
    [
      #("user", shown(user)),
      #("groups", JArr(groups)),
      #("roles", JArr(roles)),
      #(
        "permissions",
        permissions.effective_permissions_for(user)
          |> list.sort(string.compare)
          |> dev_json.strings,
      ),
    ],
    check,
  ))
}
