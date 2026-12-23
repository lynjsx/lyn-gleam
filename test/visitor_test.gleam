//// Who counts as the developer at this computer. A tunnel (ngrok, cloudflared) connects from 127.0.0.1 for visitors
//// anywhere: they get neither Studio, hot reloading and source maps, nor the console's quick sign-in.

import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import lyn/admin
import lyn/app
import lyn/auth
import lyn/env
import lyn/ffi
import lyn/http.{type Request}
import lyn/json.{JNull, JObj, JStr}
import lyn/permissions
import lyn/server
import lyn/testing.{type TestClient}
import lyn/visitor

@external(erlang, "lyn_test_ffi", "raw_to")
fn raw_to(address: String, port: Int, bytes: BitArray) -> BitArray

@external(erlang, "lyn_test_ffi", "own_address")
fn own_address() -> Result(String, Nil)

type Headers =
  List(#(String, String))

/// What visitors of a tunnel or proxy send: each case is somebody elsewhere.
fn elsewhere() -> List(Headers) {
  let single = [
    #("X-Forwarded-For", "203.0.113.9"),
    #("X-Real-IP", "203.0.113.9"),
    #("CF-Connecting-IP", "203.0.113.9"),
    #("True-Client-IP", "203.0.113.9"),
    #("X-Client-IP", "203.0.113.9"),
    #("X-Cluster-Client-IP", "203.0.113.9"),
    #("Fly-Client-IP", "203.0.113.9"),
    #("X-Original-Forwarded-For", "203.0.113.9"),
    #("X_Forwarded_For", "203.0.113.9"),
    #("X.Real.IP", "203.0.113.9"),
    // one address of several
    #("X-Forwarded-For", "127.0.0.1, 203.0.113.9"),
    #("X-Forwarded-For", "203.0.113.9:4000, 127.0.0.1"),
    #("X-Forwarded-For", "2001:db8::7"),
    #("X-Forwarded-For", "[2001:db8::7]:4711"),
    // nothing that can be read as one address
    #("X-Forwarded-For", "unknown"),
    #("X-Forwarded-For", "127.0.0.1:80 203.0.113.9"),
    #("X-Forwarded-For", "127.0.0.1 203.0.113.9"),
    #("X-Forwarded-For", "127.0.0.1.example.com"),
    #("X-Forwarded-For", "127.1"),
    #("X-Forwarded-For", "[127.0.0.1"),
    #("X-Forwarded-For", "\""),
    #("X-Forwarded-For", "\u{1F600}"),
    #("Forwarded", "for=203.0.113.9"),
    #("Forwarded", "For = \"203.0.113.9\" ; Proto=https"),
    #("Forwarded", "for=127.0.0.1, for=\"[2001:db8::7]:4711\";proto=https"),
    #("Forwarded", "proto=https;for=203.0.113.9"),
    #("Forwarded", "for=_hidden"),
    // a quote that the visitor left open, before what the proxy added
    #("Forwarded", "for=\"127.0.0.1:, for=\"203.0.113.9:4711\""),
    #("Forwarded", "for=\"127.0.0.1:, for=203.0.113.9"),
    #("Forwarded", "for=\"[::1], for=\"[2001:db8::7]:4711\""),
    #("Forwarded", "by=\"x, for=203.0.113.9"),
    // more than an address
    #("Forwarded", "for=127.0.0.1 for=203.0.113.9;proto=https"),
    #("Forwarded", "for=\"127.0.0.1\"203.0.113.9"),
    #("Forwarded", "for=\"\" 203.0.113.9"),
    #("Forwarded", "for=\",\""),
    #("Forwarded", "for=\"127.0.0.1"),
    #("Forwarded", "for=127.0.0.1;ext=\"a, for=203.0.113.9"),
    // no pairs, a separator that is missing, no address
    #("Forwarded", "garbage"),
    #("Forwarded", "127.0.0.1"),
    #("Forwarded", "for"),
    #("Forwarded", "for="),
    #("Forwarded", "for=\"\""),
    #("Forwarded", "for=127.0.0.1, for=\" \""),
    #("Forwarded", "proto=https for=203.0.113.9"),
    // names that a service gives them
    #("Fastly-Client-IP", "203.0.113.9"),
    #("X-Envoy-Real-Ip", "203.0.113.9"),
    #("DO-Connecting-IP", "203.0.113.9"),
    // a tunnel that asks for localhost, and says which name the visitor used
    #("X-Forwarded-Host", "abc.example-tunnel.dev"),
    #("X-Forwarded-Host", "localhost, abc.example-tunnel.dev"),
    #("X-Forwarded-Host", "\"abc.example-tunnel.dev\""),
    #("X-Forwarded-Host", "[::1].evil.example"),
    #("X-Forwarded-Host", "localhost:80@evil.example"),
    #("Forwarded", "host=abc.example-tunnel.dev"),
    #("Forwarded", "for=127.0.0.1;host=\"abc.example-tunnel.dev:443\""),
  ]
  // what the visitor sends doesn't hide what the tunnel adds
  let both =
    list.flat_map(["X-Real-IP", "CF-Connecting-IP", "Forwarded"], fn(name) {
      let theirs = case name {
        "Forwarded" -> "for=203.0.113.9"
        _ -> "203.0.113.9"
      }
      [
        [#("X-Forwarded-For", "127.0.0.1"), #(name, theirs)],
        [#(name, theirs), #("X-Forwarded-For", "127.0.0.1")],
      ]
    })
  list.append(list.map(single, fn(h) { [h] }), both)
}

/// The developer, also behind a proxy of this computer that passes on who connected.
fn here() -> List(Headers) {
  [
    [],
    [#("X-Forwarded-For", "127.0.0.1"), #("X-Forwarded-Host", "localhost:80")],
    [#("X-Forwarded-For", "127.0.0.1:5000, , ::1"), #("X-Real-IP", "::1")],
    [#("X-Forwarded-For", ""), #("X-Real-IP", " ")],
    [#("X-Forwarded-Host", " , \"127.0.0.1:8080\", app.localhost, [::1]:80")],
    [#("Forwarded", "for=\"[::1]:4711\";proto=http;by=203.0.113.1")],
    [#("Forwarded", "for=127.0.0.1;host=\"localhost:80\", host=[::1]")],
    [
      #("Forwarded", "For = \"127.0.0.1\" ; proto=http , for=127.0.0.1"),
    ],
    [#("Forwarded", "")],
    [
      #(
        "Forwarded",
        "ext=\"a\\\"b, for=203.0.113.9\";FOR = \"127.0.0.\\1\" , ,for=\"[::1]:80\";by=203.0.113.9;",
      ),
    ],
    [#("Forwarded", "proto=http"), #("Via", "1.1 Caddy")],
    // headers that name nobody's address
    [#("X-Forwarded-Proto", "203.0.113.9"), #("Referer", "http://localhost/")],
  ]
}

fn ask(host: String, headers: Headers, peer: String) -> Request {
  http.new_request("GET", "/", [#("Host", host), ..headers], <<>>, peer)
}

// --- The rule ---

pub fn addresses_and_names_of_this_computer_test() {
  ["127.0.0.1", "127.8.9.10", "::1", "0:0:0:0:0:0:0:1", "::ffff:127.0.0.1"]
  |> list.each(fn(a) {
    #(a, visitor.is_loopback(a)) |> should.equal(#(a, True))
  })
  [
    "", "unknown", "0.0.0.0", "::", "::2", "10.0.0.1", "128.0.0.1", "127.1",
    "2130706433", "0177.0.0.1", "0x7f.0.0.1", "127.0.0.1/8", "::1%lo",
    "::ffff:10.0.0.1", "::127.0.0.1", "127.0.0.1.example.com",
  ]
  |> list.each(fn(a) {
    #(a, visitor.is_loopback(a)) |> should.equal(#(a, False))
  })
  [
    "localhost", "LOCALHOST:8080", "app.localhost", "127.0.0.1:80", "[::1]",
    "[::1]:80",
  ]
  |> list.each(fn(h) {
    #(h, visitor.is_local_host(h)) |> should.equal(#(h, True))
  })
  [
    "", ":80", "[::1", "[]", "example.com", "[::1].evil.example",
    "[::1]evil.example:80", "[127.0.0.1]", "localhost:80@evil.example",
    "localhost:", "localhost:evil.example", "localhost/x", "localhost\u{0000}",
    "localhost, evil.example", "localhost:123456", "localhost.example.com",
    "evillocalhost", "127.example.com", "192.168.1.5", "0.0.0.0",
    "[2001:db8::1]:80",
  ]
  |> list.each(fn(h) {
    #(h, visitor.is_local_host(h)) |> should.equal(#(h, False))
  })
}

/// An Origin is this site's when its scheme, host and port are; anything unreadable is
/// somebody else's.
pub fn origins_of_this_site_test() {
  let foreign = fn(host, origins) {
    ask(host, list.map(origins, fn(o) { #("Origin", o) }), "127.0.0.1")
    |> visitor.has_foreign_origin
  }
  [
    #("localhost", []),
    #("localhost", ["null"]),
    #("localhost", [""]),
    #("localhost", ["http://localhost"]),
    #("localhost", [" HTTP://LOCALHOST:80 "]),
    #("LocalHost:8080", ["http://localhost:8080"]),
    #("shop.example", ["https://shop.example"]),
    #("shop.example:443", ["https://shop.example"]),
    #("[::1]", ["http://[::1]"]),
    #("[::1]:81", ["http://[::1]:81"]),
  ]
  |> list.each(fn(c) { #(c, foreign(c.0, c.1)) |> should.equal(#(c, False)) })
  [
    #("localhost", ["http://localhost:81"]),
    #("localhost:81", ["http://localhost"]),
    #("localhost", ["https://localhost.evil.example"]),
    #("localhost:8080", ["http://evil.example:8080"]),
    #("localhost", ["http://localhost", "http://evil.example"]),
    #("localhost", ["localhost"]),
    #("localhost", ["http://localhost/"]),
    #("localhost", ["http://x@localhost"]),
    #("localhost", ["http://localhost http://evil.example"]),
    #("localhost", ["http://localhost\u{0000}"]),
    #("[::1]", ["http://[::1]:81"]),
    #("", ["http://localhost"]),
  ]
  |> list.each(fn(c) { #(c, foreign(c.0, c.1)) |> should.equal(#(c, True)) })
}

/// Sec-Fetch-Site: what no browser sends counts as another site, and so does one value of
/// several.
pub fn what_the_browser_says_of_the_sender_test() {
  let says = fn(values) {
    let req =
      ask(
        "localhost",
        list.map(values, fn(v) { #("Sec-Fetch-Site", v) }),
        "127.0.0.1",
      )
    #(
      visitor.is_cross_site(req),
      visitor.is_own_page(req),
      visitor.is_same_origin(req),
    )
  }
  says([]) |> should.equal(#(False, True, False))
  says([" Same-Origin "]) |> should.equal(#(False, True, True))
  says(["none"]) |> should.equal(#(False, True, False))
  says(["same-site"]) |> should.equal(#(False, False, False))
  list.each(
    [
      ["cross-site"],
      ["evil"],
      ["same-origin\u{0000}"],
      ["same-origin, cross-site"],
      ["same-origin", "cross-site"],
    ],
    fn(v) { says(v) |> should.equal(#(True, False, False)) },
  )
  says(["same-origin", "same-origin"]) |> should.equal(#(False, True, False))
}

pub fn headers_only_make_a_visitor_less_local_test() {
  list.each(elsewhere(), fn(h) {
    #(h, visitor.is_local(ask("localhost", h, "127.0.0.1")))
    |> should.equal(#(h, False))
  })
  list.each(here(), fn(h) {
    list.each(["127.0.0.1", "::1", "::ffff:127.0.0.1"], fn(peer) {
      #(h, visitor.is_local(ask("localhost", h, peer)))
      |> should.equal(#(h, True))
    })
    // from the network, and a connection that is gone: it has no address any more
    list.each(["192.168.1.20", "2001:db8::7", "0.0.0.0", ""], fn(peer) {
      #(h, visitor.is_local(ask("localhost", h, peer)))
      |> should.equal(#(h, False))
    })
  })
  // the name the app is known by, passed on by a proxy of this computer
  let known =
    ask("myapp.test", [#("X-Forwarded-Host", "MyApp.test:443")], "::1")
  visitor.is_local(known) |> should.be_true
}

pub fn a_refusal_says_which_header_told_test() {
  visitor.reason(ask("localhost", [], "192.168.1.20")) |> should.equal("")
  let told = ask("localhost", [#("X_Real_IP", "203.0.113.9")], "127.0.0.1")
  visitor.reason(told)
  |> string.contains("(x-real-ip: 203.0.113.9)")
  |> should.be_true
  let long = [#("X-Real-IP", string.repeat("9", 5000))]
  { string.length(visitor.reason(ask("localhost", long, "::1"))) < 400 }
  |> should.be_true
}

// --- An app in development ---

fn with_env(vars: List(#(String, String)), run: fn() -> a) -> a {
  list.each(vars, fn(v) { env.set_var(v.0, v.1) })
  ffi.ensure(run, fn() { list.each(vars, fn(v) { env.unset_var(v.0) }) })
}

fn person(id: String, role: String) -> json.JVal {
  JObj([
    #("id", JStr(id)),
    #("name", JStr("Maya " <> id)),
    #("role", JStr(role)),
  ])
}

/// An app with a console whose accounts are the app's own.
fn dev_app(run: fn(String) -> a) -> a {
  auth.reset()
  permissions.reset()
  admin.reset()
  let dir = ffi.cwd() <> "/build/visitor"
  [
    #("lyn.json", "{\"sources\":[\"ui\"]}"),
    #(
      "ui/pages/index.lyngl",
      "pub fn Counter() { let n = state(0) return <button onClick={() => n = n + 1}>{n}</button> }\n",
    ),
  ]
  |> list.each(fn(f) {
    ffi.write_file_utf8(dir <> "/" <> f.0, f.1) |> should.be_ok
  })
  let id = app.create(dir)
  app.boot(id) |> should.equal(Ok(Nil))
  app.hot(id) |> should.be_ok
  app.enable_studio(id) |> should.be_ok
  app.enable_admin(id, "Visitors")
  admin.use_accounts(
    admin.Accounts(
      attempt: fn(name, password) {
        case password {
          "right" -> Ok(person(name, "admin"))
          _ -> Error(Nil)
        }
      },
      admins: fn() { [person("1", "admin"), person("2", "member")] },
      sign_in: fn(u) { auth.session_put("_auth_user", u) },
    ),
  )
  ffi.ensure(fn() { run(id) }, fn() {
    admin.reset()
    auth.reset()
    permissions.reset()
  })
}

const tools = [
  "/_lyn/studio", "/_lyn/studio/api/env", "/_lyn/hmr",
  "/_lyn/map/Counter.js.map",
]

fn statuses(tc: TestClient, headers: Headers) -> List(Int) {
  list.map(tools, fn(path) { testing.get_headers(tc, path, headers).status })
}

fn all(status: Int) -> List(Int) {
  list.map(tools, fn(_) { status })
}

pub fn studio_reloading_and_source_maps_stay_here_test() {
  use id <- dev_app
  let tc = testing.client(id)
  use <- with_env([#("LYN_ALLOWED_HOSTS", "abc.example-tunnel.dev,myapp.test")])
  list.each(here(), fn(h) {
    #(h, statuses(tc, h)) |> should.equal(#(h, all(200)))
  })
  list.each(elsewhere(), fn(h) {
    #(h, statuses(tc, h)) |> should.equal(#(h, all(403)))
  })
  testing.get_headers(tc, "/_lyn/studio", [#("X-Real-IP", "203.0.113.9")])
  |> testing.body_str
  |> string.contains("x-real-ip: 203.0.113.9")
  |> should.be_true
  // an allowed name is good for the developer, not for a tunnel's visitors
  statuses(tc, [#("Host", "myapp.test")]) |> should.equal(all(200))
  statuses(tc, [
    #("Host", "abc.example-tunnel.dev"),
    #("X-Forwarded-For", "203.0.113.9"),
  ])
  |> should.equal(all(403))
  // names that anybody can point at this computer
  list.each(["evil.example", "127.evil.example"], fn(name) {
    #(name, statuses(tc, [#("Host", name)])) |> should.equal(#(name, all(403)))
  })
  // a debugger may fetch a source map as another site; the rest is for our own pages
  statuses(tc, [#("Sec-Fetch-Site", "cross-site")])
  |> should.equal([403, 403, 403, 200])
}

/// `LYN_TRUSTED_PROXIES` says whose X-Forwarded-For names the visitor, for limits and logs. It makes nobody the developer:
/// whoever is in such a network could write 127.0.0.1 there.
pub fn a_trusted_proxy_makes_nobody_the_developer_test() {
  use id <- dev_app
  let from = fn(ip) { testing.with_remote_addr(testing.client(id), ip) }
  let claims = [#("X-Forwarded-For", "127.0.0.1")]
  list.each(["192.168.0.0/16", "127.0.0.1,192.168.1.20", "0.0.0.0/0"], fn(t) {
    use <- with_env([#("LYN_TRUSTED_PROXIES", t)])
    #(t, statuses(from("192.168.1.20"), claims)) |> should.equal(#(t, all(403)))
    #(t, quick(from("192.168.1.20"), claims)) |> should.equal(#(t, 403))
    // and takes it from nobody
    #(t, statuses(from("127.0.0.1"), claims)) |> should.equal(#(t, all(200)))
    #(t, statuses(from("127.0.0.1"), [#("X-Forwarded-For", "203.0.113.9")]))
    |> should.equal(#(t, all(403)))
  })
}

// --- The console's quick sign-in ---

fn quick(tc: TestClient, headers: Headers) -> Int {
  let given = [#("X-Lyn-Admin", "1"), #("Content-Type", "application/json")]
  testing.request(
    tc,
    "POST",
    "/_lyn/admin/api/dev-login",
    list.append(given, headers),
    <<"{\"id\":\"1\"}":utf8>>,
  ).status
}

fn is_offered(tc: TestClient, headers: Headers) -> Bool {
  testing.get_headers(tc, "/_lyn/admin/login", headers)
  |> testing.body_str
  |> string.contains("\"devAccounts\":[{\"id\":\"1\"")
}

fn inside(tc: TestClient, headers: Headers) -> Int {
  testing.get_headers(tc, "/_lyn/admin/api/schema", [
    #("X-Lyn-Admin", "1"),
    ..headers
  ]).status
}

pub fn the_quick_sign_in_is_for_this_computer_test() {
  use id <- dev_app
  let at = fn(h) {
    #(is_offered(testing.client(id), h), quick(testing.client(id), h))
  }
  use <- with_env([#("LYN_ADMIN_HOSTS", "abc.example-tunnel.dev,myapp.test")])
  list.each(here(), fn(h) { #(h, at(h)) |> should.equal(#(h, #(True, 200))) })
  list.each(["127.0.0.1:8080", "[::1]:8080", "app.localhost"], fn(name) {
    #(name, at([#("Host", name)])) |> should.equal(#(name, #(True, 200)))
  })
  list.each(elsewhere(), fn(h) {
    #(h, at(h)) |> should.equal(#(h, #(False, 403)))
  })
  // a name that is allowed for the console may be a tunnel's, one that passes on no address
  list.each(
    ["abc.example-tunnel.dev", "myapp.test", "evil.example", "127.evil.example"],
    fn(name) {
      #(name, at([#("Host", name)])) |> should.equal(#(name, #(False, 403)))
    },
  )
  // another site that opens the page isn't told who the admins are
  is_offered(testing.client(id), [#("Sec-Fetch-Site", "cross-site")])
  |> should.be_false
  let far = testing.with_remote_addr(testing.client(id), "192.168.1.20")
  #(is_offered(far, []), quick(far, [])) |> should.equal(#(False, 403))
}

/// Also one too short to be an account's: whoever set it wants to be asked.
pub fn a_password_ends_the_quick_sign_in_test() {
  use id <- dev_app
  list.each(["a-long-password", "short"], fn(password) {
    let tc = testing.client(id)
    quick(tc, []) |> should.equal(200)
    inside(tc, []) |> should.equal(200)
    use <- with_env([#("LYN_ADMIN_PASSWORD", password)])
    inside(tc, []) |> should.equal(401)
    is_offered(tc, []) |> should.be_false
    quick(tc, []) |> should.equal(403)
  })
  let tc = testing.client(id)
  use <- with_env([#("LYN_ADMIN_PASSWORD", "a-long-password")])
  // the password itself works through a tunnel, in any session
  testing.admin_login(tc, "admin", "a-long-password").status
  |> should.equal(200)
  inside(tc, [#("X-Forwarded-For", "203.0.113.9")]) |> should.equal(200)
}

pub fn a_quick_session_stays_at_this_computer_test() {
  use id <- dev_app
  let signed_in = fn() {
    let tc = testing.client(id)
    quick(tc, []) |> should.equal(200)
    inside(tc, []) |> should.equal(200)
    tc
  }
  let user = fn() { json.get_str(auth.user(), "name", "") }
  let tc = signed_in()
  let cookies = testing.cookies(tc)
  testing.get(tc, "/")
  user() |> should.equal("Maya 1")
  // a link on another site leads there too
  inside(tc, []) |> should.equal(200)
  testing.get_headers(tc, "/_lyn/admin", [#("Sec-Fetch-Site", "cross-site")]).status
  |> should.equal(200)

  // elsewhere it ends, for the app's own pages too, and doesn't come back
  testing.get_headers(tc, "/", [#("CF-Connecting-IP", "203.0.113.9")])
  user() |> should.equal("")
  list.each(cookies, fn(c) { testing.set_cookie(tc, c.0, c.1) })
  inside(tc, []) |> should.equal(401)
  testing.get(tc, "/")
  user() |> should.equal("")
  // (without a password or a rule, the console answers nobody elsewhere)
  let far = signed_in()
  inside(testing.with_remote_addr(far, "192.168.1.20"), [])
  |> should.equal(403)
  inside(far, []) |> should.equal(401)
  let far = signed_in()
  inside(far, [#("Host", "myapp.test")]) |> should.equal(403)
  inside(far, []) |> should.equal(401)
  let tc = signed_in()
  let in_production = {
    use <- with_env([#("APP_ENV", "production")])
    inside(tc, [])
  }
  in_production |> should.equal(401)

  // whoever is signed in to the app only, as somebody else, isn't in the console
  let tc = signed_in()
  auth.session_put("_auth_user", person("9", "admin"))
  inside(tc, []) |> should.equal(401)

  // v0.3.2 and v0.3.1 wrote down who signed in without a password, v0.3.0 kept only the account's id
  list.each(["quick:1", "1"], fn(mark) {
    let tc = signed_in()
    auth.session_put("_lyn_admin", JStr(mark))
    inside(tc, []) |> should.equal(401)
    testing.get(tc, "/")
    user() |> should.equal("")
  })
  // with a password it stays
  let tc = testing.client(id)
  testing.admin_login(tc, "1", "right").status |> should.equal(200)
  auth.session_put("_lyn_admin", JStr("password:1"))
  testing.get(tc, "/")
  user() |> should.equal("Maya 1")
}

pub fn a_session_with_a_password_outlives_a_visit_from_elsewhere_test() {
  use id <- dev_app
  let tc = testing.client(id)
  testing.admin_login(tc, "9", "wrong").status |> should.equal(401)
  testing.admin_login(tc, "9", "right").status |> should.equal(200)
  // (while developing without a rule the console answers only this computer; the session
  // stays)
  inside(tc, [#("X-Forwarded-For", "203.0.113.9")]) |> should.equal(403)
  inside(tc, []) |> should.equal(200)
  use <- with_env([#("APP_ENV", "production")])
  inside(tc, [#("Host", "shop.example")]) |> should.equal(200)
  testing.admin_api(tc, "POST", "/logout", JNull).status |> should.equal(200)
  inside(tc, []) |> should.equal(401)
}

// --- Over a socket, as `lyngl dev --host 0.0.0.0` listens ---

fn status(address: String, port: Int, lines: List(String)) -> String {
  let request = string.join(lines, "\r\n") <> "\r\n\r\n"
  let assert Ok(out) =
    ffi.utf8_from_bin(raw_to(address, port, ffi.bin_from_utf8(request)))
  string.slice(out, 9, 3)
}

pub fn the_real_server_answers_only_this_computer_test() {
  use id <- dev_app
  let assert Ok(handle) = app.serve(id, "0.0.0.0", 0)
  use <- fn(run) { ffi.ensure(run, fn() { server.stop(handle) }) }
  let port = handle.port
  let host = "Host: localhost:" <> int.to_string(port)
  let get = fn(address, path, lines) {
    status(address, port, ["GET " <> path <> " HTTP/1.1", host, ..lines])
  }
  let sign_in = fn(address, lines) {
    let head = [
      "POST /_lyn/admin/api/dev-login HTTP/1.1",
      host,
      "X-Lyn-Admin: 1",
    ]
    let body = ["Content-Length: 10", "", "{\"id\":\"1\"}"]
    status(address, port, list.flatten([head, lines, body]))
  }
  let expect = fn(address, lines, wanted) {
    list.each(tools, fn(path) {
      #(path, lines, get(address, path, lines))
      |> should.equal(#(path, lines, wanted))
    })
    #(lines, sign_in(address, lines)) |> should.equal(#(lines, wanted))
  }
  expect("127.0.0.1", [], "200")
  expect("127.0.0.1", ["X-Forwarded-For: 127.0.0.1"], "200")
  [
    ["X-Forwarded-For: 203.0.113.9"],
    ["X-Real-IP: 203.0.113.9"],
    ["CF-Connecting-IP: 203.0.113.9"],
    ["Forwarded: for=203.0.113.9;proto=https"],
    ["X-Forwarded-Host: abc.example-tunnel.dev"],
    // sent twice, in both orders and in another spelling
    ["X-Forwarded-For: 127.0.0.1", "X-Forwarded-For: 203.0.113.9"],
    ["X-Forwarded-For: 203.0.113.9", "X-Forwarded-For: 127.0.0.1"],
    ["X_Forwarded_For: 127.0.0.1", "X-Forwarded-For: 203.0.113.9"],
    ["X-Forwarded-For: 203.0.113.9", "x_forwarded_for: 127.0.0.1"],
  ]
  |> list.each(fn(lines) { expect("127.0.0.1", lines, "403") })
  // the network's address of this computer: somebody in the network, for the server
  case own_address() {
    Ok(address) -> {
      expect(address, [], "403")
      expect(address, ["X-Forwarded-For: 127.0.0.1"], "403")
      get(address, "/", []) |> should.equal("200")
    }
    Error(_) -> Nil
  }
  // a Host that isn't text, or holds a NUL, is a bad request
  [<<255, 254>>, <<"localhost":utf8, 0>>]
  |> list.each(fn(name) {
    let request =
      ffi.bin_concat([
        <<"GET /_lyn/studio HTTP/1.1\r\nHost: ":utf8>>,
        name,
        <<"\r\n\r\n":utf8>>,
      ])
    let assert Ok(out) = ffi.utf8_from_bin(raw_to("127.0.0.1", port, request))
    string.slice(out, 9, 3) |> should.equal("400")
  })
}
