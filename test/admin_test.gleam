//// The Admin Console: who gets in and how long, what it lists and how it runs that, and
//// Access Control. (Whether a visitor is at this computer: test/visitor_test.)

import bench.{type Bench, Bench}
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/string
import gleeunit/should
import lyn/admin.{type AdminConfig, AdminConfig}
import lyn/admin_item.{type Options, Field, Options}
import lyn/app
import lyn/auth
import lyn/crypto
import lyn/db
import lyn/env
import lyn/ffi
import lyn/http
import lyn/json.{type JVal, JArr, JBool, JFloat, JInt, JNull, JObj, JStr}
import lyn/middleware
import lyn/permissions
import lyn/rpc.{ParamSpec, RouteAttrs, RpcSpec}
import lyn/testing

@external(erlang, "lyn_test_ffi", "log_of")
fn log_of(run: fn() -> a) -> String

@external(erlang, "file", "rename")
fn rename(from: String, to: String) -> Dynamic

@external(erlang, "lyn_test_ffi", "in_parallel")
fn in_parallel(n: Int, run: fn(Int) -> a) -> List(a)

const api = "/_lyn/admin/api/"

type Headers =
  List(#(String, String))

fn with_console(
  cfg: fn(AdminConfig) -> AdminConfig,
  test_it: fn(Bench) -> Nil,
) -> Nil {
  bench.with(
    "admin",
    [],
    fn(b) { app.configure_admin(b.app, cfg(admin.default_config())) },
    test_it,
  )
}

fn status(b: Bench, method: String, path: String, headers: Headers) -> Int {
  testing.request(b.tc, method, path, headers, <<>>).status
}

fn login(b: Bench, fields: List(#(String, String))) -> #(Int, JVal) {
  bench.admin(b, "login", JObj(list.map(fields, fn(f) { #(f.0, JStr(f.1)) })))
}

fn enter(b: Bench, name: String, password: String) -> Int {
  login(b, [#("email", name), #("password", password)]).0
}

fn inside(b: Bench) -> Int {
  bench.admin(b, "schema", JNull).0
}

fn set(vars: List(#(String, String)), run: fn() -> a) -> a {
  list.each(vars, fn(v) { env.set_var(v.0, v.1) })
  use <- bench.after_all(fn() { list.each(vars, fn(v) { env.unset_var(v.0) }) })
  run()
}

fn sql(text: String, values: List(JVal)) -> Nil {
  db.execute(text, values) |> should.be_ok
  Nil
}

fn users() -> Nil {
  db.connect("sqlite::memory:") |> should.be_ok
  sql(
    "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, username TEXT, password_hash TEXT, role TEXT)",
    [],
  )
  let hash = JStr(crypto.hash_password_iters("right password", 1000))
  sql(
    "INSERT INTO users VALUES (1, 'Ada', 'ada@example.com', 'ada', ?, 'admin'), (2, 'Bo', 'bo@example.com', 'bo', ?, 'member'), (3, 'Nobody', 'no@example.com', 'no', NULL, 'admin')",
    [hash, hash],
  )
}

fn upto(n: Int) -> List(Int) {
  case n {
    0 -> []
    _ -> list.append(upto(n - 1), [n])
  }
}

// --- Who gets in ---

pub fn a_call_comes_from_the_consoles_own_page_test() {
  use b <- with_console(fn(c) { c })
  let own = #("x-lyn-admin", "1")
  status(b, "GET", api <> "schema", [own]) |> should.equal(200)
  list.each(
    [
      [],
      [#("x-lyn-admin", "true")],
      [own, #("sec-fetch-site", "cross-site")],
      [own, #("sec-fetch-site", "same-site")],
      [own, #("origin", "https://evil.example")],
      [own, #("origin", "http://localhost.evil.example")],
      [own, #("origin", "http://localhost:8080")],
      [own, #("host", "evil.example")],
      [own, #("host", "localhost\u{0000}")],
    ],
    fn(headers) {
      list.each(
        ["schema", "invoke", "login", "logout", "dev-login"],
        fn(action) {
          let method = case action {
            "schema" -> "GET"
            _ -> "POST"
          }
          #(headers, action, status(b, method, api <> action, headers))
          |> should.equal(#(headers, action, 403))
        },
      )
    },
  )
}

pub fn methods_and_unknown_addresses_test() {
  use b <- with_console(fn(c) { c })
  let own = [#("x-lyn-admin", "1")]
  list.each(
    [
      #("GET", "invoke", "POST"),
      #("PUT", "invoke", "POST"),
      #("GET", "login", "POST"),
      #("GET", "logout", "POST"),
      #("POST", "docs", "GET"),
      #("POST", "rbac", "GET"),
      #("DELETE", "rbac/inspect", "GET"),
      #("GET", "rbac/roles", "POST, DELETE"),
      #("PUT", "rbac/groups", "POST, DELETE"),
    ],
    fn(c) {
      let res = testing.request(b.tc, c.0, api <> c.1, own, <<>>)
      #(c, res.status, http.response_header(res, "allow"))
      |> should.equal(#(c, 405, c.2))
    },
  )
  status(b, "GET", api <> "nothing", own) |> should.equal(404)
  status(b, "GET", "/_lyn/admin/nothing", []) |> should.equal(404)
  status(b, "POST", "/_lyn/admin", []) |> should.equal(405)
  status(b, "POST", "/_lyn/admin/login", []) |> should.equal(405)
  status(b, "HEAD", "/_lyn/admin/", []) |> should.equal(200)
  // Whatever it answers isn't kept or framed
  list.each(["/_lyn/admin", api <> "schema", "/_lyn/admin/nothing"], fn(path) {
    let res = testing.get(b.tc, path)
    http.response_header(res, "cache-control") |> should.equal("no-store")
    http.response_header(res, "x-frame-options") |> should.equal("DENY")
    http.response_header(res, "content-security-policy")
    |> should.equal("frame-ancestors 'none'")
  })
}

/// The console checks the Host while developing, with a password as well: a page of
/// another site that gives its name this computer's address could sign in with one it knows.
pub fn a_name_that_is_not_ours_is_refused_in_development_test() {
  use b <- with_console(fn(c) { AdminConfig(..c, allowed_hosts: ["mine.test"]) })
  use <- set([#("LYN_ADMIN_HOSTS", "named.test, other.test")])
  let ask = fn(host) {
    status(b, "GET", "/_lyn/admin/login", [#("host", host)])
  }
  list.each(
    [
      "localhost", "localhost:8080", "app.localhost:1", "127.0.0.1", "[::1]:80",
      "MINE.test", "named.test:8080", "192.168.1.5",
      // (every browser sends one: a request without it isn't a page's)
      "",
    ],
    fn(host) { #(host, ask(host)) |> should.equal(#(host, 200)) },
  )
  list.each(
    [
      "evil.example", "localhost.evil.example", "[::1].evil.example",
      "localhost:80@evil.example", "mine.test.evil.example",
      "evil.example\u{0000}localhost",
    ],
    fn(host) { #(host, ask(host)) |> should.equal(#(host, 403)) },
  )
}

pub fn the_host_counts_with_a_password_too_test() {
  use b <- with_console(fn(c) { c })
  use <- set([#("LYN_ADMIN_PASSWORD", "a long password")])
  let at = fn(host) {
    testing.request(
      b.tc,
      "POST",
      api <> "login",
      [
        #("host", host),
        #("x-lyn-admin", "1"),
        #("content-type", "application/json"),
      ],
      <<"{\"email\":\"admin\",\"password\":\"a long password\"}":utf8>>,
    ).status
  }
  at("evil.example") |> should.equal(403)
  at("localhost") |> should.equal(200)
}

pub fn in_production_only_with_a_rule_test() {
  use b <- with_console(fn(c) { c })
  users()
  let with = fn(change: fn(AdminConfig) -> AdminConfig) {
    app.configure_admin(b.app, change(admin.default_config()))
    middleware.rate_limit_reset()
    testing.clear_cookies(b.tc)
  }
  use <- set([#("APP_ENV", "production")])
  // Without one: the permission admin.access, which an administrator has. No quick
  // sign-in, and accounts without it stay out
  inside(b) |> should.equal(401)
  bench.is(testing.get(b.tc, "/_lyn/admin"), 200)
  bench.admin(b, "dev-login", JObj([#("id", JInt(1))])).0 |> should.equal(403)
  bench.error_of(
    login(b, [#("email", "bo@example.com"), #("password", "right password")]),
  )
  |> should.equal(
    "Account does not have the required 'admin.access' permission.",
  )
  inside(b) |> should.equal(401)
  enter(b, "ada@example.com", "right password") |> should.equal(200)
  inside(b) |> should.equal(200)
  // (no link to Studio, and what fails is not told)
  json.get(bench.admin(b, "schema", JNull).1, "studioUrl")
  |> should.equal(JNull)
  admin.add("fails", admin_item.options, fn(_, _) { panic as "secret path" })
  let run = bench.admin(b, "invoke", JObj([#("id", JStr("fails"))]))
  #(run.0, bench.error_of(run)) |> should.equal(#(500, "Internal Server Error"))

  // A guard decides alone, and one that fails lets nobody in
  let guard = fn(g) { with(fn(c) { AdminConfig(..c, guard: Some(g)) }) }
  guard(fn(_) { True })
  inside(b) |> should.equal(200)
  guard(fn(_) { False })
  inside(b) |> should.equal(403)
  status(b, "GET", "/_lyn/admin", []) |> should.equal(403)
  guard(fn(_) { panic as "no" })
  inside(b) |> should.equal(403)

  // A permission
  permissions.define_role("member", ["console.see"])
  with(fn(c) { AdminConfig(..c, ability: "console.see") })
  login(b, [#("username", "bo"), #("password", "right password")]).0
  |> should.equal(200)
  inside(b) |> should.equal(200)
  // It is asked for at each request
  permissions.reset()
  inside(b) |> should.equal(403)
  bench.contains(
    testing.body_str(testing.get(b.tc, "/_lyn/admin")),
    "Signed-in account lacks the required &#39;console.see&#39; permission.",
  )

  // Without accounts, a rule or a password there is no way in
  with(fn(c) { c })
  db.disconnect()
  inside(b) |> should.equal(401)
  bench.error_of(login(b, [#("email", "a"), #("password", "b")]))
  |> bench.contains("No authentication backend configured")
  with(fn(c) { AdminConfig(..c, built_in_login: False) })
  let res = testing.get(b.tc, "/_lyn/admin")
  #(res.status, http.response_header(res, "location"))
  |> should.equal(#(302, auth.login_redirect()))
}

pub fn an_app_that_asks_nobody_to_sign_in_stays_closed_in_production_test() {
  use b <- with_console(fn(c) { AdminConfig(..c, require_login: Some(False)) })
  inside(b) |> should.equal(200)
  use <- set([#("APP_ENV", "production")])
  inside(b) |> should.equal(401)
}

// --- Signing in ---

pub fn the_accounts_of_the_users_table_test() {
  use b <- with_console(fn(c) { c })
  users()
  let wrong = "Invalid email/username or password."
  inside(b) |> should.equal(401)
  let refused = fn(fields, status, says) {
    let answer = login(b, fields)
    #(fields, answer.0, bench.error_of(answer))
    |> should.equal(#(fields, status, says))
  }
  let missing = "Email/username and password are required."
  refused([], 422, missing)
  refused([#("email", " "), #("password", "x")], 422, missing)
  refused([#("email", "ada@example.com"), #("password", "")], 422, missing)
  refused([#("email", "ada@example.com"), #("password", "wrong")], 401, wrong)
  refused([#("email", "none@example.com"), #("password", "wrong")], 401, wrong)
  // An account without a password can't sign in with an empty or any other one
  refused([#("email", "no@example.com"), #("password", " ")], 401, wrong)
  middleware.rate_limit_reset()
  let #(status, body) =
    login(b, [#("email", "bo@example.com"), #("password", "right password")])
  status |> should.equal(403)
  bench.contains(json.get_str(body, "error", ""), "isn't an administrator's")
  let assert #(200, body) =
    login(b, [#("email", " ADA@example.com "), #("password", "right password")])
  // Of the account only these four, never its hash
  json.get(body, "user")
  |> should.equal(
    JObj([
      #("id", JInt(1)),
      #("name", JStr("Ada")),
      #("email", JStr("ada@example.com")),
      #("role", JStr("admin")),
    ]),
  )
  inside(b) |> should.equal(200)
  bench.admin(b, "logout", JObj([])).0 |> should.equal(200)
  inside(b) |> should.equal(401)

  // Wrong types and bodies
  list.each(
    [
      #("{\"email\": [\"a\"], \"password\": \"b\"}", 422),
      #("{\"email\": \"a\", \"password\": true}", 422),
      #("[]", 400),
      #("{\"email\": ", 400),
    ],
    fn(c) {
      middleware.rate_limit_reset()
      testing.request(
        b.tc,
        "POST",
        api <> "login",
        [#("x-lyn-admin", "1")],
        ffi.bin_from_utf8(c.0),
      ).status
      |> should.equal(c.1)
    },
  )
}

pub fn a_password_column_and_no_role_test() {
  use b <- with_console(fn(c) { AdminConfig(..c, ability: "x") })
  db.connect("sqlite::memory:") |> should.be_ok
  sql("CREATE TABLE users (id TEXT PRIMARY KEY, email TEXT, password TEXT)", [])
  sql("INSERT INTO users VALUES ('user-é', 'a@example.com', ?)", [
    JStr(crypto.hash_password_iters("right password", 1000)),
  ])
  permissions.grant_user("user-é", "x")
  permissions.grant_user("user-é", "x")
  enter(b, "a@example.com", "right password") |> should.equal(200)
  inside(b) |> should.equal(200)
}

/// A session is asked again at every request: it ends when the account is gone, is no
/// administrator any more or has another password.
pub fn a_session_ends_with_what_let_it_in_test() {
  use b <- with_console(fn(c) { c })
  let again = fn(change) {
    db.disconnect()
    users()
    testing.clear_cookies(b.tc)
    middleware.rate_limit_reset()
    enter(b, "ada@example.com", "right password") |> should.equal(200)
    inside(b) |> should.equal(200)
    change()
    inside(b) |> should.equal(401)
  }
  again(fn() { sql("DELETE FROM users WHERE id = 1", []) })
  again(fn() { sql("UPDATE users SET role = 'member' WHERE id = 1", []) })
  again(fn() {
    sql("UPDATE users SET password_hash = 'other' WHERE id = 1", [])
  })
  again(fn() { env.set_var("LYN_ADMIN_PASSWORD", "a long password") })
  env.unset_var("LYN_ADMIN_PASSWORD")
  // The session's cookie changed, or of another server
  again(fn() {
    list.each(testing.cookies(b.tc), fn(c) {
      testing.set_cookie(b.tc, c.0, string.reverse(c.1))
    })
  })
  again(fn() { auth.session_reset() })
}

/// A session ends some time after its last request: the cookie is still sent then.
pub fn a_session_ends_with_time_test() {
  use b <- with_console(fn(c) { c })
  users()
  middleware.rate_limit_reset()
  ffi.env_set("LYN_SESSION_LIFETIME", "3")
  use <- ffi.ensure(_, fn() { ffi.env_unset("LYN_SESSION_LIFETIME") })
  enter(b, "ada@example.com", "right password") |> should.equal(200)
  inside(b) |> should.equal(200)
  ffi.sleep_ms(4100)
  testing.cookies(b.tc) |> should.not_equal([])
  inside(b) |> should.equal(401)
}

pub fn the_account_of_the_settings_test() {
  use b <- with_console(fn(c) { c })
  let in_with = fn(vars, name, password) {
    use <- set(vars)
    middleware.rate_limit_reset()
    testing.clear_cookies(b.tc)
    let status = enter(b, name, password)
    #(status, inside(b))
  }
  let secret = "a long password"
  let hash = crypto.hash_password_iters(secret, 1000)
  let password = #("LYN_ADMIN_PASSWORD", secret)
  let hashed = #("LYN_ADMIN_PASSWORD_HASH", hash)
  in_with([password], "admin", secret) |> should.equal(#(200, 200))
  in_with([password], "ADMIN", secret) |> should.equal(#(200, 200))
  in_with([password], "admin", "wrong") |> should.equal(#(401, 401))
  in_with([password], "root", secret) |> should.equal(#(401, 401))
  in_with([password, #("LYN_ADMIN_USER", "root")], "root", secret)
  |> should.equal(#(200, 200))
  let mail = #("LYN_ADMIN_EMAIL", "a@example.com")
  in_with([hashed, mail], "a@example.com", secret) |> should.equal(#(200, 200))
  in_with([hashed, mail], "admin", secret) |> should.equal(#(401, 401))
  in_with([hashed], "admin", "wrong") |> should.equal(#(401, 401))
  // The hash itself is no password, and a short password lets nobody in
  in_with([hashed], "admin", hash) |> should.equal(#(401, 401))
  let short = [#("LYN_ADMIN_PASSWORD", "123456789")]
  in_with(short, "admin", "123456789") |> should.equal(#(400, 401))

  // Its session ends with the password, and is an administrator's while it lasts
  env.set_var("LYN_ADMIN_PASSWORD", secret)
  middleware.rate_limit_reset()
  enter(b, "admin", secret) |> should.equal(200)
  admin.add("guarded", Options(..admin_item.options, ability: "a.b"), fn(_, _) {
    Ok(JBool(permissions.allowed("anything.at.all")))
  })
  json.get(
    bench.admin(b, "invoke", JObj([#("id", JStr("guarded"))])).1,
    "result",
  )
  |> should.equal(JBool(True))
  bench.admin(b, "rbac", JNull).0 |> should.equal(200)
  env.set_var("LYN_ADMIN_PASSWORD", secret <> "!")
  inside(b) |> should.equal(401)
  env.unset_var("LYN_ADMIN_PASSWORD")
}

pub fn the_apps_own_check_test() {
  use b <- with_console(fn(c) {
    AdminConfig(
      ..c,
      authenticate: Some(fn(name, password, _) {
        case name, password {
          "crash", _ -> panic as "database is away"
          "list", _ -> Ok(JArr([]))
          _, "open sesame" ->
            Ok(
              JObj([
                #("id", JStr(name)),
                #("fullName", JStr("Name")),
                #("password_hash", JStr("secret")),
              ]),
            )
          _, _ -> Error(Nil)
        }
      }),
    )
  })
  enter(b, "x", "wrong") |> should.equal(401)
  enter(b, "crash", "open sesame") |> should.equal(401)
  enter(b, "list", "open sesame") |> should.equal(401)
  let answer = login(b, [#("username", "x"), #("password", "open sesame")])
  json.encode(answer.1)
  |> should.equal(
    "{\"ok\":true,\"user\":{\"id\":\"x\",\"name\":\"Name\",\"email\":null,\"role\":null}}",
  )
  inside(b) |> should.equal(200)
  // Its sessions end when the app checks no more itself
  app.configure_admin(b.app, admin.default_config())
  users()
  inside(b) |> should.equal(401)
}

pub fn guessing_is_held_up_test() {
  use b <- with_console(fn(c) { c })
  use <- set([#("LYN_ADMIN_PASSWORD", "a long password")])
  let from = fn(address, password) {
    enter(
      Bench(..b, tc: testing.with_remote_addr(b.tc, address)),
      "admin",
      password,
    )
  }
  // One address: 10 a minute
  list.each(upto(10), fn(_) { enter(b, "admin", "wrong") |> should.equal(401) })
  let late = login(b, [#("email", "admin"), #("password", "a long password")])
  late.0 |> should.equal(429)
  bench.contains(bench.error_of(late), "Too many login attempts. Try again in ")
  // One account from many addresses: 20 in five minutes. One that was in before isn't
  // held up by the others
  middleware.rate_limit_reset()
  from("10.0.0.99", "a long password") |> should.equal(200)
  list.each(upto(19), fn(n) {
    from("10.0.0." <> int.to_string(n), "wrong") |> should.equal(401)
  })
  from("10.0.0.50", "a long password") |> should.equal(429)
  from("10.0.0.99", "a long password") |> should.equal(200)
}

// --- What it lists ---

fn answer(req: http.Request, params: List(#(String, JVal))) -> http.Response {
  http.response_json(
    JObj([
      #("params", JObj(params)),
      #("query", JObj(list.map(req.query, fn(q) { #(q.0, JStr(q.1)) }))),
      #("body", case json.parse(http.body_text(req)) {
        Ok(v) -> v
        Error(_) -> JNull
      }),
      #("path", JStr(req.raw_target)),
      #("type", JStr(http.header(req, "content-type", ""))),
      #("own", JStr(http.header(req, "x-lyn-admin", ""))),
    ]),
    200,
  )
}

fn an_app(b: Bench) -> Nil {
  app.enable_admin(b.app, "")
  let on = fn(method, path, name, attrs, types, handler) {
    app.add_endpoint(b.app, method, path, name, attrs, types, handler)
  }
  let open = rpc.empty_attrs()
  let say = fn(text, status) { fn(_, _) { http.response_text(text, status) } }
  on(
    "GET",
    "/api/admin/teams/{team}/{n}",
    "list_teams",
    open,
    [#("n", "int")],
    answer,
  )
  on("POST", "/api/admin/teams/{team}", "save_team", open, [], answer)
  on("GET", "/api/admin/files/{...path}", "files", open, [], answer)
  on(
    "DELETE",
    "/api/admin/teams/{n}",
    "drop_team",
    open,
    [#("n", "float")],
    answer,
  )
  on("GET", "/api/admin/away", "away", open, [], fn(_, _) {
    http.response_redirect("/there", 302)
  })
  on("GET", "/api/admin/text", "plain_text", open, [], say("just text", 200))
  on("GET", "/api/admin/missing", "missing", open, [], say("", 404))
  on("POST", "/api/admin/invalid", "invalid", open, [], fn(_, _) {
    http.response_json(
      JObj([
        #("error", JStr("Look again")),
        #("errors", JObj([#("name", JArr([JStr("Too short")]))])),
      ]),
      422,
    )
  })
  on(
    "GET",
    "/api/admin/secret",
    "secret",
    RouteAttrs(..open, permissions: ["secrets.read"]),
    [],
    say("42", 200),
  )
  on("GET", "/api/hidden", "hidden", open, [], say("no", 200))
  on("GET", "/api/public", "public", open, [], say("no", 200))
  let hidden = Options(..admin_item.options, hidden: True)
  admin.endpoint("get", "api/hidden/", hidden)
}

fn invoke(b: Bench, id: String, args: List(#(String, JVal))) -> #(Int, JVal) {
  bench.admin(b, "invoke", JObj([#("id", JStr(id)), #("args", JObj(args))]))
}

fn result_of(answer: #(Int, JVal)) -> JVal {
  #(answer.0, bench.error_of(answer)) |> should.equal(#(200, ""))
  json.get(answer.1, "result")
}

pub fn an_endpoint_gets_the_request_it_would_get_test() {
  use b <- bench.with("admin-endpoints", [], an_app)
  let args = [
    #("team", JStr("a/b é?&#")),
    #("n", JStr("7")),
    #("q", JStr("x&y=é")),
    #("list", JArr([JInt(1)])),
    #("none", JNull),
  ]
  let got =
    result_of(invoke(b, "endpoint:GET:/api/admin/teams/{team}/{n}", args))
  // (its function gets the values of the query with those of the address)
  json.get(got, "params")
  |> should.equal(
    JObj([
      #("team", JStr("a/b é?&#")),
      #("n", JInt(7)),
      #("q", JStr("x&y=é")),
      #("list", JStr("[1]")),
    ]),
  )
  json.get(got, "query")
  |> should.equal(JObj([#("q", JStr("x&y=é")), #("list", JStr("[1]"))]))
  json.get_str(got, "path", "")
  |> bench.contains("/api/admin/teams/a%2Fb%20%C3%A9%3F%26%23/7?q=")
  // The console's own header isn't the endpoint's
  #(json.get(got, "own"), json.get(got, "type"))
  |> should.equal(#(JStr(""), JStr("")))

  let got =
    result_of(
      invoke(b, "endpoint:POST:/api/admin/teams/{team}", [
        #("team", JStr("x")),
        #("name", JStr("</script> 😀")),
        #("n", JInt(9_007_199_254_740_993)),
      ]),
    )
  json.get(got, "body")
  |> should.equal(
    JObj([#("name", JStr("</script> 😀")), #("n", JStr("9007199254740993"))]),
  )
  json.get(got, "type") |> should.equal(JStr("application/json"))
  let got =
    result_of(
      invoke(b, "endpoint:GET:/api/admin/files/{...path}", [
        #("path", JStr("a.txt")),
      ]),
    )
  json.get(got, "params") |> should.equal(JObj([#("path", JStr("a.txt"))]))

  // Values of an address that are missing or of another type
  let bad = fn(id, args, says) {
    let answer = invoke(b, id, args)
    #(answer.0, bench.error_of(answer)) |> should.equal(#(422, says))
    let assert [#(field, JArr([JStr(text)]))] =
      json.get_pairs(json.get(answer.1, "errors"))
    text |> should.equal(says)
    bench.contains(says, "'" <> field <> "'")
  }
  let teams = "endpoint:GET:/api/admin/teams/{team}/{n}"
  bad(teams, [#("n", JInt(1))], "'team' is required.")
  bad(
    teams,
    [#("team", JStr("a")), #("n", JStr("x"))],
    "'n' must be a whole number.",
  )
  bad(
    "endpoint:DELETE:/api/admin/teams/{n}",
    [#("n", JStr("x"))],
    "'n' must be a number.",
  )

  // What it answers besides JSON
  result_of(invoke(b, "endpoint:GET:/api/admin/away", []))
  |> should.equal(JObj([#("location", JStr("/there"))]))
  result_of(invoke(b, "endpoint:GET:/api/admin/text", []))
  |> should.equal(JStr("just text"))
  let missing = invoke(b, "endpoint:GET:/api/admin/missing", [])
  #(missing.0, bench.error_of(missing)) |> should.equal(#(404, "Not Found"))
  let invalid = invoke(b, "endpoint:POST:/api/admin/invalid", [])
  #(invalid.0, bench.error_of(invalid)) |> should.equal(#(422, "Look again"))
  json.encode(json.get(invalid.1, "errors"))
  |> should.equal("{\"name\":[\"Too short\"]}")
}

pub fn what_is_hidden_or_not_marked_is_not_there_test() {
  use b <- bench.with("admin-hidden", [], an_app)
  let ids = fn() {
    json.get_arr(bench.admin(b, "schema", JNull).1, "items")
    |> list.map(json.get_str(_, "id", ""))
  }
  let there = ids()
  list.contains(there, "endpoint:GET:/api/hidden") |> should.be_false
  list.contains(there, "endpoint:GET:/api/public") |> should.be_false
  list.contains(there, "endpoint:GET:/api/admin/secret") |> should.be_true
  invoke(b, "endpoint:GET:/api/hidden", []).0 |> should.equal(404)
  let unknown = invoke(b, string.repeat("é", 500), [])
  unknown.0 |> should.equal(404)
  { string.length(bench.error_of(unknown)) < 250 } |> should.be_true
  bench.admin(b, "invoke", JObj([#("id", JStr("x")), #("args", JArr([]))])).0
  |> should.equal(422)
  bench.admin(b, "invoke", JObj([])).0 |> should.equal(400)
  bench.admin(b, "invoke", JObj([#("id", JArr([]))])).0 |> should.equal(422)
  // include_all shows every one, except what is hidden
  app.configure_admin(
    b.app,
    AdminConfig(..admin.default_config(), include_all: True),
  )
  let all = ids()
  list.contains(all, "endpoint:GET:/api/public") |> should.be_true
  list.contains(all, "endpoint:GET:/api/hidden") |> should.be_false
  app.configure_admin(
    b.app,
    AdminConfig(..admin.default_config(), auto_discover: False),
  )
  ids() |> should.equal([])
  // An endpoint's own guard counts here too, and for whom it refuses it isn't listed
  permissions.define_role("clerk", ["console"])
  auth.configure_resolver(fn() {
    JObj([#("id", JInt(5)), #("role", JStr("clerk"))])
  })
  app.configure_admin(
    b.app,
    AdminConfig(..admin.default_config(), ability: "console"),
  )
  list.contains(ids(), "endpoint:GET:/api/admin/secret") |> should.be_false
  invoke(b, "endpoint:GET:/api/admin/secret", []).0 |> should.equal(403)
  permissions.define_role("clerk", ["console", "secrets.*"])
  list.contains(ids(), "endpoint:GET:/api/admin/secret") |> should.be_true
  result_of(invoke(b, "endpoint:GET:/api/admin/secret", []))
  |> should.equal(JInt(42))
}

fn item(b: Bench, id: String) -> JVal {
  let assert Ok(found) =
    json.get_arr(bench.admin(b, "schema", JNull).1, "items")
    |> list.find(fn(i) { json.get(i, "id") == JStr(id) })
  found
}

/// What the name, method and path of something that isn't marked say about it.
pub fn kinds_are_told_by_the_name_test() {
  use b <- bench.with("admin-names", [], fn(b) { app.enable_admin(b.app, "") })
  let param = fn(name, kind) { ParamSpec(name, kind, False, JNull) }
  let cases = [
    #("admin_import_users", [], "import"),
    #("admin_user_stats", [], "stats"),
    #("admin_audit_log", [], "log"),
    #("admin_sales_chart", [], "chart"),
    #("admin_health", [], "detail"),
    #("admin_list_orders", [], "table"),
    #("admin_delete_user", [param("id", "int")], "action"),
    #("admin_save", [param("name", "string")], "form"),
    #("admin_go", [], "action"),
  ]
  list.each(cases, fn(c) {
    rpc.register(
      RpcSpec(c.0, c.1, rpc.empty_attrs(), "src/shop.gleam", fn(_, _) {
        Ok(JNull)
      }),
    )
  })
  list.each(cases, fn(c) {
    let i = item(b, "admin_rpc:" <> c.0)
    #(c.0, json.get(i, "type"), json.get(i, "discovery"))
    |> should.equal(#(c.0, JStr(c.2), JStr("convention")))
  })
  let drop = item(b, "admin_rpc:admin_delete_user")
  #(
    json.get(drop, "danger"),
    json.get(drop, "confirm"),
    json.get(drop, "title"),
  )
  |> should.equal(#(
    JBool(True),
    JStr("Are you sure you want to run Admin Delete User?"),
    JStr("Admin Delete User"),
  ))
  // The kind of input is told by the parameter
  let params = [
    #("flag", "bool", "checkbox", "bool"),
    #("n", "Int", "number", "int"),
    #("x", "Float", "number", "float"),
    #("rows", "List", "json", "array"),
    #("password", "string", "password", "string"),
    #("work_email", "string", "email", "string"),
    #("start_date", "string", "date", "string"),
    #("site_url", "string", "url", "string"),
    #("notes", "string", "textarea", "string"),
    #("name", "string", "text", "string"),
    #("anything", "", "text", "mixed"),
  ]
  rpc.register(
    RpcSpec(
      "admin_all_types",
      list.map(params, fn(p) { param(p.0, p.1) }),
      rpc.empty_attrs(),
      "",
      fn(_, _) { Ok(JNull) },
    ),
  )
  json.get_arr(item(b, "admin_rpc:admin_all_types"), "params")
  |> list.map(fn(p) {
    #(
      json.get_str(p, "name", ""),
      json.get_str(p, "input", ""),
      json.get_str(p, "valueType", ""),
      json.get(p, "step"),
    )
  })
  |> should.equal(
    list.map(params, fn(p) {
      #(p.0, p.2, p.3, case p.3 {
        "int" -> JStr("1")
        "float" -> JStr("any")
        _ -> JNull
      })
    }),
  )
}

/// Two groups never share a tab: their names may come to the same address.
pub fn each_group_has_its_own_address_test() {
  use b <- bench.with("admin-groups", [], fn(b) { app.enable_admin(b.app, "") })
  let run = fn(_, _) { Ok(JNull) }
  list.index_map(
    ["R&D", "R D", "r d", "R-D", "日本", "東京", "Docs", "Overview", "</script>"],
    fn(name, i) {
      admin.add(
        "g" <> int.to_string(i),
        Options(..admin_item.options, group: name, order: i),
        run,
      )
    },
  )
  admin.group("東京", "map", -5, "First")
  let groups = json.get_arr(bench.admin(b, "schema", JNull).1, "groups")
  list.map(groups, fn(g) {
    #(
      json.get_str(g, "name", ""),
      json.get_str(g, "slug", ""),
      json.get_int(g, "count", 0),
    )
  })
  |> should.equal([
    #("東京", "general", 1),
    #("R&D", "r-d", 1),
    #("R D", "r-d-2", 2),
    #("R-D", "r-d-3", 1),
    #("日本", "general-2", 1),
    #("Docs", "docs-2", 1),
    #("Overview", "overview-2", 1),
    #("</script>", "script", 1),
  ])
}

pub fn a_handler_gets_values_of_the_right_type_test() {
  use b <- bench.with("admin-handlers", [], fn(b) {
    app.enable_admin(b.app, "")
  })
  let field = admin_item.field
  let optional = Some(False)
  admin.add(
    "typed",
    Options(..admin_item.options, panel_type: "unheard of", fields: [
      #("name", field),
      #(
        "n",
        Field(
          ..field,
          input: "number",
          value_type: "int",
          required: optional,
          min: JInt(1),
        ),
      ),
      #(
        "x",
        Field(
          ..field,
          input: "Number",
          required: optional,
          default: JFloat(1.5),
        ),
      ),
      #("on", Field(..field, input: "checkbox", required: optional)),
      #(
        "data",
        Field(..field, input: "json", required: optional, max: JArr([])),
      ),
      #("kind", Field(..field, required: optional, choices: [#("a", "First")])),
    ]),
    fn(args, _) {
      case json.get_str(args, "name", "") {
        "no" -> Error("Not this name")
        "crash" -> panic as "on purpose"
        _ -> Ok(args)
      }
    },
  )
  // Registered again, it is there once
  admin.add("twice", admin_item.options, fn(_, _) { Ok(JInt(1)) })
  admin.add("twice", admin_item.options, fn(_, _) { Ok(JInt(2)) })
  result_of(invoke(b, "twice", [])) |> should.equal(JInt(2))
  list.count(json.get_arr(bench.admin(b, "schema", JNull).1, "items"), fn(i) {
    json.get(i, "id") == JStr("registered:twice")
  })
  |> should.equal(1)
  let i = item(b, "registered:typed")
  #(json.get(i, "type"), json.get(i, "submitLabel"))
  |> should.equal(#(JStr("custom"), JStr("Execute")))
  list.map(json.get_arr(i, "params"), fn(p) {
    #(json.get_str(p, "input", ""), json.get(p, "min"), json.get(p, "max"))
  })
  |> should.equal([
    #("text", JNull, JNull),
    #("number", JInt(1), JNull),
    #("number", JNull, JNull),
    #("checkbox", JNull, JNull),
    #("json", JNull, JNull),
    #("select", JNull, JNull),
  ])

  json.encode(result_of(invoke(b, "typed", [#("name", JStr("é\u{0000}😀"))])))
  |> should.equal(
    "{\"name\":\"é\\u0000😀\",\"n\":null,\"x\":1.5,\"on\":null,\"data\":null,\"kind\":null}",
  )
  // An empty field is one that wasn't filled in
  json.encode(
    result_of(
      invoke(b, "typed", [
        #("name", JStr("a")),
        #("n", JStr("")),
        #("x", JStr("")),
        #("on", JBool(True)),
        #("data", JObj([#("deep", JArr([JNull]))])),
        #("kind", JStr("a")),
      ]),
    ),
  )
  |> should.equal(
    "{\"name\":\"a\",\"n\":null,\"x\":1.5,\"on\":true,\"data\":{\"deep\":[null]},\"kind\":\"a\"}",
  )
  list.each(
    [
      #("name", []),
      #("name", [#("name", JArr([]))]),
      #("n", [#("name", JStr("a")), #("n", JStr("7x"))]),
      #("n", [#("name", JStr("a")), #("n", JFloat(1.5))]),
      #("on", [#("name", JStr("a")), #("on", JStr("maybe"))]),
    ],
    fn(c) {
      let answer = invoke(b, "typed", c.1)
      #(c, answer.0) |> should.equal(#(c, 422))
      list.map(json.get_pairs(json.get(answer.1, "errors")), fn(p) { p.0 })
      |> should.equal([c.0])
    },
  )
  let no = invoke(b, "typed", [#("name", JStr("no"))])
  #(no.0, bench.error_of(no)) |> should.equal(#(422, "Not this name"))
  // While developing, what went wrong is told
  let crash = invoke(b, "typed", [#("name", JStr("crash"))])
  crash.0 |> should.equal(500)
  bench.contains(bench.error_of(crash), "on purpose")
}

pub fn a_function_of_a_page_keeps_its_guards_test() {
  let files = [
    #(
      "ui/admin/tools.lyngl",
      "module app/admin

/// Adds two numbers
/// @Admin(title: \"Add\", fields: {b: {label: \"Second\", help: \"A number\", required: False, default: 2}})
/// @RateLimit(2, 60)
pub fn add_up(a: Int, b: Int = 1, name: String = \"\") {
  return { sum: a + b, name: name }
}

/// @Admin(ability: \"tools.break\")
/// @Permission(\"tools.use\")
pub fn use_tool() {
  return \"used\"
}

/// @Admin(hidden: True)
pub fn hidden_one() {
  return 1
}
",
    ),
  ]
  use b <- bench.with("admin-functions", files, fn(b) {
    app.enable_admin(b.app, "")
  })
  let i = item(b, "admin_rpc:add_up")
  #(
    json.get(i, "description"),
    json.get(i, "source"),
    json.get(i, "attributes"),
  )
  |> should.equal(#(
    JStr("Adds two numbers"),
    JStr("ui/admin/tools.lyngl:6"),
    JArr([JStr("@RateLimit(2, 60)")]),
  ))
  json.encode(result_of(invoke(b, "admin_rpc:add_up", [#("a", JInt(1))])))
  |> should.equal("{\"sum\":3,\"name\":\"\"}")
  let wrong = invoke(b, "admin_rpc:add_up", [#("a", JStr("x"))])
  wrong.0 |> should.equal(422)
  list.map(json.get_pairs(json.get(wrong.1, "errors")), fn(p) { p.0 })
  |> should.equal(["a"])
  invoke(b, "admin_rpc:add_up", [#("a", JInt(1))]).0 |> should.equal(429)
  // No page can call it: it isn't a server function
  bench.is(testing.rpc(b.tc, "add_up", [JInt(1), JInt(1)]), 404)
  invoke(b, "admin_rpc:hidden_one", []).0 |> should.equal(404)
  // Its own @Permission is asked for besides the ability
  item(b, "admin_rpc:use_tool")
  |> json.get("ability")
  |> should.equal(JStr("tools.break"))
  invoke(b, "admin_rpc:use_tool", []).0 |> should.equal(401)
}

// --- `@Admin(...)` ---

pub fn what_stands_in_admin_test() {
  let assert Ok(o) =
    admin_item.parse(
      "group: \"Büro\", type: \"form\", title: \"T\", description: \"D\", icon: \"i\", order: 1, group_order: 2, ability: \"a.b\", confirm: \"Sure?\", danger: True, auto_load: False, submit_label: \"Go\", hidden: True, columns: [\"a\", 1], fields: {r: {label: \"L\", type: \"select\", value_type: \"int\", required: True, default: 1, placeholder: \"P\", help: \"H\", options: [\"x\", {value: 1, label: \"One\"}, {value: \"z\"}], min: 1, max: 1.5, step: \"any\", rows: 9}, s: {options: {a: \"First\"}}}",
    )
  o
  |> should.equal(
    Options(
      group: "Büro",
      panel_type: "form",
      title: "T",
      description: "D",
      icon: "i",
      order: 1,
      group_order: Some(2),
      ability: "a.b",
      confirm: "Sure?",
      danger: True,
      auto_load: Some(False),
      submit_label: "Go",
      hidden: True,
      columns: ["a", "1"],
      fields: [
        #(
          "r",
          Field(
            label: "L",
            input: "select",
            value_type: "int",
            required: Some(True),
            default: JInt(1),
            placeholder: "P",
            help: "H",
            choices: [#("x", "x"), #("1", "One"), #("z", "z")],
            min: JInt(1),
            max: JFloat(1.5),
            step: JStr("any"),
            rows: 9,
          ),
        ),
        #("s", Field(..admin_item.field, choices: [#("a", "First")])),
      ],
    ),
  )
  let title: fn(String) -> Result(Options, String) = fn(t) {
    Ok(Options(..admin_item.options, title: t))
  }
  admin_item.parse("") |> should.equal(Ok(admin_item.options))
  admin_item.parse("\"All Users\"") |> should.equal(title("All Users"))
  admin_item.parse("title: 5") |> should.equal(title("5"))
  admin_item.parse("title: 1.5") |> should.equal(title("1.5"))
  admin_item.parse("title: True") |> should.equal(title("true"))
  admin_item.parse("title: False") |> should.equal(title("false"))
}

/// A misspelled or wrong key is an error that names it: a guard isn't lost in silence.
pub fn what_is_wrong_in_admin_is_named_test() {
  list.each(
    [
      #("abilty: \"x\"", "`abilty` isn't known. Known are group, type, title"),
      #("ability: \"  \"", "`ability` must name a permission"),
      #("ability: [\"a\"]", "`ability` must be a text"),
      #("type: \"tabel\"", "`type` must be one of table, stats"),
      #("type: 5", "`type` must be one of table, stats"),
      #("order: \"1\"", "`order` must be a whole number"),
      #("danger: 1", "`danger` must be True or False"),
      #("columns: \"a\"", "`columns` must be a list of texts"),
      #("columns: [[]]", "`columns` must be a text"),
      #("fields: [\"a\"]", "`fields` must be a record"),
      #("fields: {a: 1}", "field a must be a record"),
      #("fields: {a: {typ: 1}}", "field a: `typ` isn't known. Known are label"),
      #("fields: {a: {type: \"x\"}}", "field a: `type` must be one of text"),
      #("fields: {a: {min: True}}", "field a: `min` must be a number or a text"),
      #("fields: {a: {options: 5}}", "field a: `options` must be a list"),
      #(
        "fields: {a: {options: [{label: \"L\"}]}}",
        "field a: `options` must be a list",
      ),
      #("\"A\", title: \"B\"", "the title is there twice"),
      #("\"A\", \"B\"", "only the title can stand without a name"),
      #("5", "only the title can stand without a name"),
    ],
    fn(c) {
      let assert Error(why) = admin_item.parse(c.0)
      bench.contains(why, c.1)
    },
  )
}

// --- Without its database ---

/// Whether anybody has to sign in is written in the database: when that can't be read, the
/// console doesn't take it for an app without accounts. What doesn't need them goes on.
pub fn closed_while_the_accounts_cant_be_read_test() {
  use b <- with_console(fn(c) { c })
  let file = b.dir <> "/app.db"
  let down = fn() {
    ffi.write_file_utf8(file, string.repeat("no database ", 100))
    |> should.be_ok
    db.set_default("sqlite:" <> file)
  }
  let with = fn(change: fn(AdminConfig) -> AdminConfig) {
    app.configure_admin(b.app, change(admin.default_config()))
    middleware.rate_limit_reset()
    testing.clear_cookies(b.tc)
  }
  let closed = "The database can't be read, so Lyn can't check"
  let refuses = fn(action) {
    let body = case action {
      "schema" | "docs" | "rbac" | "rbac/inspect?userId=1" -> JNull
      _ ->
        JObj([
          #("email", JStr("ada@example.com")),
          #("password", JStr("right password")),
          #("id", JInt(1)),
        ])
    }
    let answer = bench.admin(b, action, body)
    #(action, answer.0, json.get(answer.1, "ok"))
    |> should.equal(#(action, 503, JBool(False)))
    bench.contains(bench.error_of(answer), closed)
    string.contains(bench.error_of(answer), "not a database")
    |> should.be_false
  }
  let everybody_stays_out = fn() {
    list.each(["", "/", "/login"], fn(path) {
      let res = testing.get(b.tc, "/_lyn/admin" <> path)
      #(path, res.status) |> should.equal(#(path, 403))
      let page = testing.body_str(res)
      bench.contains(page, "The database can&#39;t be read")
      string.contains(page, "not a database") |> should.be_false
    })
    list.each(
      ["schema", "rbac", "docs", "rbac/inspect?userId=1", "invoke", "login"],
      refuses,
    )
  }
  down()
  everybody_stays_out()
  refuses("dev-login")
  with(fn(c) { AdminConfig(..c, require_login: Some(True)) })
  everybody_stays_out()
  // (who has the permission is an account, too)
  with(fn(c) {
    AdminConfig(..c, ability: "console.see", require_login: Some(False))
  })
  everybody_stays_out()
  {
    use <- set([#("APP_ENV", "production")])
    with(fn(c) { c })
    everybody_stays_out()
  }

  // What needs no accounts: the overview counts none, and Access Control says what is
  // wrong instead of showing that nobody has a role
  let goes_on = fn() {
    bench.is(testing.get(b.tc, "/_lyn/admin"), 200)
    let schema = bench.admin(b, "schema", JNull)
    #(schema.0, json.get(schema.1, "rbacSummary"))
    |> should.equal(#(
      200,
      JObj([
        #("permissions", JInt(0)),
        #("roles", JInt(0)),
        #("groups", JInt(0)),
      ]),
    ))
    bench.admin(b, "docs", JNull).0 |> should.equal(200)
  }
  {
    use <- set([#("LYN_ADMIN_PASSWORD", "a long password")])
    with(fn(c) { c })
    enter(b, "admin", "a long password") |> should.equal(200)
    goes_on()
    list.each(["rbac", "rbac/inspect?userId=1"], fn(action) {
      let answer = bench.admin(b, action, JNull)
      #(action, answer.0) |> should.equal(#(action, 500))
      bench.contains(bench.error_of(answer), "not a database")
    })
    let role = rbac(b, "roles", named("R", []))
    role.0 |> should.equal(500)
    bench.contains(bench.error_of(role), "not a database")
    // (that is for the developer at this computer)
    let asked =
      testing.request(
        b.tc,
        "GET",
        api <> "rbac",
        [#("x-lyn-admin", "1"), #("x-forwarded-for", "192.0.2.7")],
        <<>>,
      )
    #(asked.status, testing.body_str(asked))
    |> should.equal(#(500, "{\"ok\":false,\"error\":\"Internal Server Error\"}"))
  }
  with(fn(c) { AdminConfig(..c, guard: Some(fn(_) { True })) })
  goes_on()
  // (but signing in still needs them)
  refuses("login")
  with(fn(c) { AdminConfig(..c, guard: Some(fn(_) { False })) })
  inside(b) |> should.equal(403)
  with(fn(c) { AdminConfig(..c, require_login: Some(False)) })
  goes_on()
  let own = JObj([#("id", JStr("own"))])
  with(fn(c) { AdminConfig(..c, authenticate: Some(fn(_, _, _) { Ok(own) })) })
  enter(b, "a", "b") |> should.equal(200)
  goes_on()
  // The app's own way to its accounts
  with(fn(c) { c })
  admin.use_accounts(
    admin.Accounts(
      attempt: fn(_, _) { panic as "secret path" },
      admins: fn() { [] },
      sign_in: fn(_) { Nil },
    ),
  )
  let answer = login(b, [#("email", "a"), #("password", "b")])
  answer.0 |> should.equal(503)
  bench.contains(bench.error_of(answer), closed)
  admin.reset()

  // Nobody has a permission from it, and once it is back everything is as before
  permissions.allowed_for("x", JObj([#("id", JInt(1))])) |> should.be_false
  ffi.rm_rf(file)
  inside(b) |> should.equal(200)
  sql("CREATE TABLE users (id INTEGER PRIMARY KEY, role TEXT)", [])
  inside(b) |> should.equal(401)
}

/// A message may hold an address with a password, whoever wrote it.
pub fn errors_have_no_secrets_in_them_test() {
  use b <- with_console(fn(c) { AdminConfig(..c, require_login: Some(False)) })
  let address = "postgres://app:S3cr/et@1@db.example/x"
  let fails = fn(id, handler) { admin.add(id, admin_item.options, handler) }
  fails("says", fn(_, _) { Error("can't reach " <> address) })
  fails("crashes", fn(_, _) { panic as { "can't reach " <> address } })
  list.each(["says", "crashes"], fn(id) {
    let answer =
      bench.admin(b, "invoke", JObj([#("id", JStr("registered:" <> id))]))
    { answer.0 >= 400 } |> should.be_true
    bench.contains(bench.error_of(answer), "db.example/x")
    string.contains(json.encode(answer.1), "S3cr") |> should.be_false
    string.contains(json.encode(answer.1), "et@1") |> should.be_false
  })
}

// --- Access Control ---

fn rbac(b: Bench, action: String, body: List(#(String, JVal))) -> #(Int, JVal) {
  bench.admin(b, "rbac/" <> action, JObj(body))
}

fn delete(b: Bench, action: String, body: JVal) -> #(Int, JVal) {
  bench.ask(b.tc, api <> "rbac/" <> action, "x-lyn-admin", "DELETE", body)
}

fn named(name: String, more: List(#(String, JVal))) -> List(#(String, JVal)) {
  [#("name", JStr(name)), ..more]
}

fn texts(items: List(String)) -> JVal {
  JArr(list.map(items, JStr))
}

/// Without a sign-in, at this computer.
fn open_console(test_it: fn(Bench) -> Nil) -> Nil {
  use b <- with_console(fn(c) { AdminConfig(..c, require_login: Some(False)) })
  users()
  test_it(b)
}

pub fn roles_and_groups_test() {
  use b <- open_console
  let assert #(200, role) =
    rbac(
      b,
      "roles",
      named("Büro \"x\" </script> 😀", [
        #("permissions", texts([" Tasks.EDIT ", "tasks.edit", "", "tasks.*"])),
      ]),
    )
  let role = json.get(role, "role")
  #(json.get(role, "id"), json.get(role, "slug"), json.get(role, "permissions"))
  |> should.equal(#(
    JInt(1),
    JStr("b_ro_x_script"),
    texts(["tasks.*", "tasks.edit"]),
  ))
  let assert #(200, group) =
    rbac(
      b,
      "groups",
      named("東京", [
        #("roleIds", JArr([JInt(1), JStr("1")])),
        #(
          "memberIds",
          JArr([JInt(2), JStr("2"), JStr(" "), JStr("9007199254740993")]),
        ),
      ]),
    )
  let group = json.get(group, "group")
  #(
    json.get(group, "slug"),
    json.get(group, "roleIds"),
    json.get(group, "memberIds"),
  )
  |> should.equal(#(
    JStr("custom"),
    JArr([JInt(1)]),
    texts(["2", "9007199254740993"]),
  ))
  json.get(group, "effectivePermissions")
  |> should.equal(texts(["tasks.*", "tasks.edit"]))
  // The member has it, and asked for whom it is told
  permissions.allowed_for("tasks.delete", JObj([#("id", JInt(2))]))
  |> should.be_true
  let assert #(200, who) =
    bench.admin(b, "rbac/inspect?userId=2&check=tasks.x", JNull)
  json.encode(json.get(who, "check"))
  |> should.equal("{\"key\":\"tasks.x\",\"allowed\":true}")
  let assert #(200, who) =
    bench.admin(b, "rbac/inspect?userId=1&check=x", JNull)
  json.get(json.get(who, "check"), "allowed") |> should.equal(JBool(False))
  bench.admin(b, "rbac/inspect?userId=77", JNull).0 |> should.equal(404)
  bench.admin(b, "rbac/inspect", JNull).0 |> should.equal(400)
  // Changed, with the same short name and with that of another
  rbac(b, "roles", named("Other", [])).0 |> should.equal(200)
  let id = #("id", JInt(1))
  rbac(b, "roles", named("Büro", [id, #("slug", JStr("Büro 2"))])).0
  |> should.equal(200)
  let taken = rbac(b, "roles", named("x", [id, #("slug", JStr("other"))]))
  #(taken.0, bench.error_of(taken))
  |> should.equal(#(422, "Role slug 'other' is already in use."))
  let twice = rbac(b, "roles", named("Other", []))
  bench.error_of(twice) |> should.equal("Role slug 'other' already exists.")
  let gone = rbac(b, "roles", named("x", [#("id", JStr("99"))]))
  bench.error_of(gone) |> should.equal("Role #99 not found.")

  // Taken away by a body or by the address
  delete(b, "roles?id=1", JNull) |> json_of |> should.equal(#(200, JBool(True)))
  delete(b, "roles", JObj([id]))
  |> json_of
  |> should.equal(#(200, JBool(False)))
  permissions.allowed_for(
    "tasks.delete",
    JObj([#("id", JInt(2)), #("again", JInt(1))]),
  )
  |> should.be_false
  delete(b, "groups", JObj([#("id", JInt(1))]))
  |> json_of
  |> should.equal(#(200, JBool(True)))
  list.each(["roles", "groups", "permissions"], fn(what) {
    #(what, delete(b, what, JObj([])).0) |> should.equal(#(what, 400))
  })
}

fn json_of(answer: #(Int, JVal)) -> #(Int, JVal) {
  #(answer.0, json.get(answer.1, "deleted"))
}

/// A group can't get a role that isn't there: a later one could take its id.
pub fn a_role_that_is_not_there_is_refused_test() {
  use b <- open_console
  let refused = rbac(b, "groups", named("G", [#("roleIds", JArr([JInt(7)]))]))
  #(refused.0, bench.error_of(refused))
  |> should.equal(#(422, "Role #7 not found."))
  // Nothing of the group is left, and an old group stays as it was
  json.get(bench.admin(b, "rbac", JNull).1, "groups") |> should.equal(JArr([]))
  rbac(b, "roles", named("R", [])).0 |> should.equal(200)
  rbac(b, "groups", named("G", [#("roleIds", JArr([JInt(1)]))])).0
  |> should.equal(200)
  rbac(
    b,
    "groups",
    named("H", [#("id", JInt(1)), #("roleIds", JArr([JInt(1), JInt(8)]))]),
  ).0
  |> should.equal(422)
  let assert [group] = json.get_arr(bench.admin(b, "rbac", JNull).1, "groups")
  #(json.get(group, "name"), json.get(group, "roleIds"))
  |> should.equal(#(JStr("G"), JArr([JInt(1)])))
}

pub fn wrong_values_in_access_control_test() {
  use b <- open_console
  let some = #("name", JStr("a"))
  list.each(
    [
      #("roles", [#("name", JStr("  "))]),
      #("roles", [#("name", JArr([]))]),
      #("roles", [some, #("id", JStr("1x"))]),
      #("roles", [some, #("id", JInt(-1))]),
      #("roles", [some, #("id", JFloat(1.5))]),
      #("roles", [some, #("permissions", JStr("a.b"))]),
      #("roles", [some, #("permissions", JArr([JNull]))]),
      #("groups", [#("description", JStr("no name"))]),
      #("groups", [some, #("roleIds", JInt(1))]),
      #("groups", [some, #("roleIds", texts(["admin"]))]),
      #("groups", [some, #("roleIds", JArr([JInt(0)]))]),
      #("groups", [some, #("memberIds", JObj([]))]),
      #("permissions", []),
      #("permissions", [#("key", JStr("with space"))]),
      #("permissions", [#("key", JStr("é"))]),
      #("permissions", [#("key", JStr("a\u{0000}b"))]),
      #("permissions", [#("key", JStr(string.repeat("a", 200)))]),
      #("permissions", [#("key", JBool(True))]),
    ],
    fn(c) {
      let answer = rbac(b, c.0, c.1)
      #(c, answer.0) |> should.equal(#(c, 422))
      bench.error_of(answer) |> should.not_equal("")
    },
  )
  let assert #(200, all) = bench.admin(b, "rbac", JNull)
  #(json.get(all, "roles"), json.get(all, "groups"))
  |> should.equal(#(JArr([]), JArr([])))
}

pub fn permission_objects_test() {
  let page =
    "module app/pages\n\n/// @Permission(\"staff|office.see\")\npub fn Home() {\n  return <div permission=\"*\"><p permission=\"staff\">x</p></div>\n}\n"
  use b <- bench.with("rbac", [#("ui/pages/index.lyngl", page)], fn(b) {
    app.configure_admin(
      b.app,
      AdminConfig(..admin.default_config(), require_login: Some(False)),
    )
  })
  let list_of = fn() {
    let assert #(200, all) = bench.admin(b, "rbac", JNull)
    list.map(json.get_arr(all, "permissions"), fn(p) {
      #(
        json.get_str(p, "key", ""),
        json.get_str(p, "label", ""),
        json.get_str(p, "category", ""),
        json.get(p, "isCustom") == JBool(True),
        list.length(json.get_arr(p, "sources")),
      )
    })
  }
  // Without a database those of the code, and nothing can be made
  json.get(bench.admin(b, "rbac", JNull).1, "dbAvailable")
  |> should.equal(JBool(False))
  let of_code = [
    #("staff", "Staff", "General", False, 2),
    #("office.see", "Office — See", "Office", False, 1),
    #("*", "Full Access (All Permissions)", "System", False, 1),
  ]
  list_of() |> should.equal(of_code)
  let no_db = rbac(b, "roles", named("a", []))
  no_db.0 |> should.equal(422)
  bench.contains(bench.error_of(no_db), "No database connected.")

  db.connect("sqlite::memory:") |> should.be_ok
  let save = fn(fields: List(#(String, String))) {
    rbac(b, "permissions", list.map(fields, fn(f) { #(f.0, JStr(f.1)) })).0
    |> should.equal(200)
  }
  save([#("key", " STAFF "), #("label", "Our <b>staff</b> 😀")])
  save([#("key", "stock:move-in_now")])
  save([#("key", "stock:move-in_now"), #("category", "Goods")])
  list_of()
  |> should.equal([
    #("staff", "Our <b>staff</b> 😀", "General", True, 3),
    #("stock:move-in_now", "Stock — Move In Now", "Goods", True, 1),
    #("office.see", "Office — See", "Office", False, 1),
    #("*", "Full Access (All Permissions)", "System", False, 1),
  ])
  // A key that is gone is gone from the roles, too
  rbac(b, "roles", named("R", [#("permissions", texts(["staff", "x"]))])).0
  |> should.equal(200)
  delete(b, "permissions?key=staff", JNull)
  |> json_of
  |> should.equal(#(200, JBool(True)))
  let assert [role] = json.get_arr(bench.admin(b, "rbac", JNull).1, "roles")
  json.get(role, "permissions") |> should.equal(texts(["x"]))
  // Without accounts whoever has a role is somebody
  rbac(
    b,
    "groups",
    named("G", [#("roleIds", JArr([JInt(1)])), #("memberIds", texts(["u-1"]))]),
  ).0
  |> should.equal(200)
  let assert #(200, who) = bench.admin(b, "rbac/inspect?userId=u-1", JNull)
  let assert [held] = json.get_arr(who, "roles")
  json.get(held, "sources") |> should.equal(texts(["group: G"]))
  bench.admin(b, "rbac/inspect?userId=u-2", JNull).0 |> should.equal(404)
}

/// Who isn't an administrator, but may use Access Control, hands out only what they have.
pub fn nobody_gives_more_than_they_have_test() {
  use b <- with_console(fn(c) { AdminConfig(..c, ability: "console") })
  users()
  permissions.define_role("member", ["console"])
  auth.configure_resolver(fn() {
    JObj([#("id", JInt(2)), #("role", JStr("member"))])
  })
  bench.admin(b, "rbac", JNull).0 |> should.equal(403)
  permissions.define_role("member", ["console", "admin.rbac", "tasks.*"])
  bench.admin(b, "rbac", JNull).0 |> should.equal(200)
  let role = fn(name, keys) {
    rbac(b, "roles", named(name, [#("permissions", texts(keys))]))
  }
  role("Own", ["tasks.edit"]).0 |> should.equal(200)
  let refused = role("More", ["tasks.edit", "money.move"])
  #(refused.0, bench.error_of(refused))
  |> should.equal(#(
    403,
    "This needs the 'money.move' permission, which your account doesn't have.",
  ))
  role("All", ["*"]).0 |> should.equal(403)
  // Nor a role of others: change it, delete it, give it to a group
  let assert Ok(_) =
    db.execute("INSERT INTO lyn_roles (slug, name) VALUES ('rich', 'Rich')", [])
  sql(
    "INSERT INTO lyn_role_permissions (role_id, permission_key) VALUES (2, 'money.move')",
    [],
  )
  rbac(b, "roles", named("Rich", [#("id", JInt(2))])).0 |> should.equal(403)
  delete(b, "roles?id=2", JNull).0 |> should.equal(403)
  rbac(b, "groups", named("G", [#("roleIds", JArr([JInt(2)]))])).0
  |> should.equal(403)
  rbac(b, "permissions", [#("key", JStr("money.move"))]).0 |> should.equal(403)
  delete(b, "permissions?key=money.move", JNull).0 |> should.equal(403)
  // An administrator of the app may
  auth.configure_resolver(fn() {
    JObj([#("id", JInt(1)), #("role", JStr("Owner"))])
  })
  permissions.define_role("Owner", ["console"])
  role("All", ["*"]).0 |> should.equal(200)
}

pub fn the_same_twice_at_once_test() {
  use b <- open_console
  let made =
    in_parallel(6, fn(_) { rbac(b, "roles", named("Same", [])).0 })
    |> list.sort(int.compare)
  made |> should.equal([200, 422, 422, 422, 422, 422])
  let gone = in_parallel(6, fn(_) { json_of(delete(b, "roles?id=1", JNull)).1 })
  list.count(gone, fn(d) { d == JBool(True) }) |> should.equal(1)
}

/// Rows that a deleted group or role left behind, or that somebody wrote by hand: not
/// listed, and nobody has a permission from them.
pub fn what_belongs_to_nothing_gives_nothing_test() {
  use b <- open_console
  rbac(b, "roles", named("R", [#("permissions", texts(["a.b"]))])).0
  |> should.equal(200)
  rbac(b, "groups", named("G", [#("roleIds", JArr([JInt(1)]))])).0
  |> should.equal(200)
  let add = fn(table, columns, values) {
    sql("INSERT INTO " <> table <> " (" <> columns <> ") VALUES " <> values, [])
  }
  add("lyn_group_roles", "group_id, role_id", "(9, 1), (1, 8)")
  add("lyn_user_group_members", "group_id, user_id", "(9, '2'), (1, '3')")
  add("lyn_user_roles", "user_id, role_id", "('2', 8)")
  add("lyn_role_permissions", "role_id, permission_key", "(8, 'secret.key')")
  let assert #(200, all) = bench.admin(b, "rbac", JNull)
  let assert [role] = json.get_arr(all, "roles")
  #(json.get(role, "groupIds"), json.get(role, "groupCount"))
  |> should.equal(#(JArr([JInt(1)]), JInt(1)))
  let assert [group] = json.get_arr(all, "groups")
  #(json.get(group, "roleIds"), json.get(group, "effectivePermissions"))
  |> should.equal(#(JArr([JInt(1)]), texts(["a.b"])))
  let may = fn(user, key) {
    permissions.allowed_for(key, JObj([#("id", JInt(user))]))
  }
  #(may(2, "a.b"), may(2, "secret.key"), may(3, "a.b"), may(3, "secret.key"))
  |> should.equal(#(False, False, True, False))
  let assert #(200, who) = bench.admin(b, "rbac/inspect?userId=2", JNull)
  #(json.get(who, "groups"), json.get(who, "roles"))
  |> should.equal(#(JArr([]), JArr([])))
}

/// `id` is what the app finds an account by, whatever the table's key is called; and an
/// account without one is nobody.
pub fn the_id_that_accounts_are_found_by_test() {
  use b <- open_console
  sql("DROP TABLE users", [])
  sql(
    "CREATE TABLE users (user_id INTEGER PRIMARY KEY, id TEXT, name TEXT, email TEXT, role TEXT)",
    [],
  )
  sql(
    "INSERT INTO users VALUES (1, 'b-2', 'Ada', 'a@example.com', 'admin'), (2, '1', 'Bo', 'b@example.com', 'x'), (3, NULL, 'No', 'n@example.com', 'x')",
    [],
  )
  let assert #(200, all) = bench.admin(b, "rbac", JNull)
  json.get_arr(all, "users")
  |> list.map(fn(u) {
    #(json.get_str(u, "id", ""), json.get_str(u, "name", ""))
  })
  |> should.equal([#("1", "Bo"), #("b-2", "Ada")])
  rbac(b, "roles", named("R", [#("permissions", texts(["a.b"]))])).0
  |> should.equal(200)
  rbac(
    b,
    "groups",
    named("G", [
      #("roleIds", JArr([JInt(1)])),
      #("memberIds", texts(["1"])),
    ]),
  ).0
  |> should.equal(200)
  // Bo's: the group's 1 isn't Ada's `user_id`
  let has = fn(id) {
    let assert Ok(account) = auth.find_account(id, "")
    #(
      json.get_str(account, "name", ""),
      permissions.allowed_for("a.b", account),
    )
  }
  has("1") |> should.equal(#("Bo", True))
  has("b-2") |> should.equal(#("Ada", False))
}

/// Roles given to one user, and the role that `role` of the account names.
pub fn why_a_user_has_a_role_test() {
  use b <- open_console
  rbac(b, "roles", named("Member", [#("permissions", texts(["a"]))])).0
  |> should.equal(200)
  sql("INSERT INTO lyn_user_roles (user_id, role_id) VALUES ('2', 1)", [])
  let assert #(200, who) = bench.admin(b, "rbac/inspect?userId=2", JNull)
  let assert [role] = json.get_arr(who, "roles")
  json.get(role, "sources")
  |> should.equal(texts(["direct assignment", "user.role (member)"]))
  permissions.assign_role("9", "extra")
  permissions.assign_role("9", "extra")
  permissions.define_role("extra", ["b"])
  permissions.define_role("resolved", ["c"])
  let user = JObj([#("id", JInt(9)), #("role", JStr("member"))])
  permissions.effective_permissions_for(user)
  |> list.sort(string.compare)
  |> should.equal(["a", "b"])
  permissions.configure_role_resolver(fn(_) { ["resolved"] })
  permissions.effective_permissions_for(
    JObj([#("id", JInt(9)), #("n", JInt(1))]),
  )
  |> list.sort(string.compare)
  |> should.equal(["b", "c"])
  permissions.effective_permissions_for(JNull) |> should.equal([])
}

/// A database that is gone for a while: a guard of the app's own goes on, the log says that
/// roles count for nobody and why a guard failed, and nobody has to sign in again after it.
pub fn an_outage_test() {
  use b <- with_console(fn(c) { c })
  let file = b.dir <> "/app.db"
  let with = fn(change: fn(AdminConfig) -> AdminConfig) {
    app.configure_admin(b.app, change(admin.default_config()))
  }
  let guarded = fn(guard) {
    with(fn(c) { AdminConfig(..c, guard: Some(fn(_) { guard() })) })
  }
  db.connect("sqlite:" <> file) |> should.be_ok
  let hash = JStr(crypto.hash_password_iters("right password", 1000))
  sql(
    "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, password_hash TEXT, role TEXT)",
    [],
  )
  sql("INSERT INTO users VALUES (1, 'Ada', 'ada@example.com', ?, 'admin')", [
    hash,
  ])
  enter(b, "ada@example.com", "right password") |> should.equal(200)
  inside(b) |> should.equal(200)

  rename(file, file <> ".good")
  ffi.write_file_utf8(file, string.repeat("no database ", 100))
  |> should.be_ok
  log_of(fn() { inside(b) |> should.equal(503) })
  |> bench.contains("[lyn] Admin Console: file is not a database")
  let may = fn() {
    permissions.allowed_for("cards.view", JObj([#("id", JInt(1))]))
  }
  ffi.kv_clear_prefix("notice:")
  let log =
    log_of(fn() {
      guarded(fn() { True })
      inside(b) |> should.equal(200)
      guarded(may)
      list.each([1, 2, 3], fn(_) { inside(b) |> should.equal(403) })
    })
  string.split(log, "the roles of the Admin Console give nobody a permission")
  |> list.length
  |> should.equal(2)
  bench.contains(log, "file is not a database")
  let log =
    log_of(fn() {
      guarded(fn() { panic as "no way to redis://app:S3cr3t@host" })
      inside(b) |> should.equal(403)
    })
  bench.contains(log, "the guard failed, so it lets nobody in: no way to redis")
  string.contains(log, "S3cr3t") |> should.be_false

  rename(file <> ".good", file)
  with(fn(c) { c })
  inside(b) |> should.equal(200)
}
