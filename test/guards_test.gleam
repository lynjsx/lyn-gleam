//// What guards a page or a server function, from the annotation in a `.lyngl` file to the answer.

import bench
import gleam/list
import gleam/string
import gleeunit/should
import lyn/admin
import lyn/app
import lyn/auth
import lyn/compiler
import lyn/env
import lyn/ffi
import lyn/http
import lyn/json.{type JVal, JInt, JNull, JObj, JStr}
import lyn/middleware
import lyn/permissions
import lyn/project
import lyn/rpc
import lyn/testing

const who = "guards_test:user"

fn be(user: JVal) -> Nil {
  ffi.kv_put(who, user)
}

fn person(role: String) -> JVal {
  JObj([#("id", JInt(7)), #("role", JStr(role))])
}

fn write(dir: String, name: String, text: String) -> Nil {
  ffi.write_file_utf8(dir <> "/" <> name, text) |> should.be_ok
  Nil
}

fn fresh(name: String) -> String {
  auth.reset()
  permissions.reset()
  be(JNull)
  auth.configure_resolver(fn() {
    case ffi.kv_get(who) {
      Ok(v) -> ffi.unsafe_coerce(v)
      Error(_) -> JNull
    }
  })
  let dir = ffi.cwd() <> "/build/" <> name
  write(dir, "lyn.json", "{\"sources\":[\"ui\"],\"pages\":\"ui/pages\"}")
  dir
}

/// A page whose buttons call the functions, so that they answer at all.
fn caller(names: List(String)) -> String {
  "pub fn Home() { let x = state(0) return (<div>{x}"
  <> string.concat(
    list.map(names, fn(n) {
      "<button onClick={() => x = " <> n <> "()}>" <> n <> "</button>"
    }),
  )
  <> "</div>) }\n"
}

fn errors(source: String) -> String {
  case compiler.compile_source(source, "x.lyngl") {
    Ok(_) -> ""
    Error(e) -> e.message
  }
}

pub fn each_guard_refuses_whom_it_should_test() {
  let dir = fresh("guards")
  auth.define_gate("guards_lead", fn(u, _) {
    json.get_str(u, "role", "") == "lead"
  })
  middleware.register_named("guards_closed", fn(_, _) {
    http.response_text("closed today", 503)
  })
  permissions.define_role("lead", ["tea.pour"])
  write(
    dir,
    "ui/pages/index.lyngl",
    "/// @Server\npub fn gOpen() { return 1 }\n"
      <> "// @Server\n// @Auth\npub fn gUser() { return 2 }\n"
      <> "/// @Server\n/// @Can(\"guards_lead\")\npub fn gLead() { return 3 }\n"
      <> "/// @Server\n/// @Permission(\"tea.pour\")\npub fn gPour() { return 4 }\n"
      <> "/// @Server\n/// @Middleware(\"guards_closed\")\npub fn gClosed() { return 5 }\n"
      <> "/// @Server\npub fn gNobodyCalls() { return 6 }\n"
      <> "/// @Server\npub fn gBreaks() { let o = null return o.private_detail }\n"
      <> caller(["gOpen", "gUser", "gLead", "gPour", "gClosed", "gBreaks"]),
  )
  write(
    dir,
    "ui/pages/secret.lyngl",
    "/// @Auth\npub fn Secret() { return <p>the secret</p> }\n",
  )
  let aid = app.create(dir)
  app.boot(aid) |> should.equal(Ok(Nil))
  let tc = testing.client(aid)
  let status = fn(name) { testing.rpc(tc, name, []).status }
  let all = fn() { list.map(["gOpen", "gUser", "gLead", "gPour"], status) }

  all() |> should.equal([200, 401, 401, 401])
  testing.get(tc, "/secret")
  |> testing.body_str
  |> string.contains("the secret")
  |> should.be_false

  be(person("member"))
  all() |> should.equal([200, 200, 403, 403])
  testing.get(tc, "/secret").status |> should.equal(200)

  be(person("lead"))
  all() |> should.equal([200, 200, 200, 200])
  status("gClosed") |> should.equal(503)

  // one that no page calls is the same as one that isn't there
  let uncalled = testing.rpc(tc, "gNobodyCalls", [])
  let missing = testing.rpc(tc, "gNotThere", [])
  uncalled.status |> should.equal(404)
  testing.body_str(uncalled) |> should.equal(testing.body_str(missing))

  // what went wrong inside is for the log
  testing.rpc(tc, "gBreaks", []).status |> should.equal(500)
  env.set_var("APP_ENV", "production")
  let hidden = testing.rpc(tc, "gBreaks", [])
  env.unset_var("APP_ENV")
  hidden.status |> should.equal(500)
  testing.body_str(hidden)
  |> string.contains("private_detail")
  |> should.be_false
  auth.reset()
  permissions.reset()
}

pub fn a_guard_that_is_not_defined_is_an_error_and_refuses_test() {
  let dir = fresh("guards-unknown")
  write(
    dir,
    "ui/pages/index.lyngl",
    "/// @Middleware(\"guards_mispelt\")\npub fn Home() { return <p>x</p> }\n",
  )
  let assert Error([e, ..]) = project.check(project.load_config(dir))
  string.contains(e.message, "guards_mispelt") |> should.be_true

  write(
    dir,
    "ui/pages/index.lyngl",
    "/// @Can(\"guards_nogate\")\npub fn Home() { return <p>x</p> }\n",
  )
  let assert Error([e, ..]) = project.check(project.load_config(dir))
  string.contains(e.message, "guards_nogate") |> should.be_true
  auth.reset()
}

/// Names are read from the Gleam code. When it makes them up, as here in a loop, nobody can say which are missing.
pub fn names_that_are_computed_are_not_missing_test() {
  let dir = fresh("names-computed")
  write(
    dir,
    "ui/pages/index.lyngl",
    "pub fn Home() { return <p>{call(\"computed_b\")}</p> }\n",
  )
  write(dir, "src/app.gleam", "ssr.register_fn(\"computed_a\", f)\n")
  let assert Error([e, ..]) = project.check(project.load_config(dir))
  string.contains(e.message, "computed_b") |> should.be_true
  write(
    dir,
    "src/app.gleam",
    "list.each(names, fn(n) { ssr.register_fn(n, f) })\n",
  )
  project.check(project.load_config(dir)) |> should.be_ok
}

/// Whoever writes a guard in another way hears about it.
pub fn annotations_count_or_are_errors_test() {
  let page = "pub fn Home() { return <p>x</p> }\n"
  let attrs = fn(above) {
    let assert Ok(f) = compiler.compile_source(above <> page, "x.lyngl")
    let assert [c] = f.components
    c.attrs.require_auth
  }
  [
    "/// @Auth\n", "// @Auth\n", "//@Auth\n", "//// @Auth\n", "/// @Auth\r\n",
    "/// @Auth\n\n/// Says x.\n", "/// @Auth\n/* why */\n",
  ]
  |> list.each(fn(above) { attrs(above) |> should.be_true })

  [
    "/// @auth\n" <> page,
    "/// @Auht\n" <> page,
    "/// @Auth:\n" <> page,
    "/// @Auth()x\n" <> page,
    "/// @Can(admin)\n" <> page,
    "/// @Can()\n" <> page,
    "/* @Auth */\n" <> page,
    "/**\n * @Auth\n */\n" <> page,
    page <> "/// @Auth\n",
    "pub fn Home() { // @Auth\n return <p>x</p> }\n",
    "pub fn Home() {\n // @Auth\n return <p>x</p> }\n",
    "pub fn Home() { return <p>x</p> } // @Auth\n",
  ]
  |> list.each(fn(src) { #(src, errors(src)) |> should.not_equal(#(src, "")) })
}

/// A guard in a place where nobody asks it looks as if it protected something.
pub fn a_guard_that_guards_nothing_is_an_error_test() {
  [
    "/// @Auth\npub fn helper(x) { return x }\n",
    "/// @Server\n/// @Route(\"/x\")\npub fn api() { return 1 }\n",
    "/// @Server\npub fn Home() { return <p>x</p> }\n",
    "/// @Route(\"POST\", \"/x\")\npub fn Home() { return <p>x</p> }\n",
  ]
  |> list.each(fn(src) { #(src, errors(src)) |> should.not_equal(#(src, "")) })

  let dir = fresh("guards-idle")
  let checked = fn() {
    case project.check(project.load_config(dir)) {
      Ok(_) -> []
      Error(errs) -> list.map(errs, fn(e) { string.slice(e.message, 0, 6) })
    }
  }
  write(dir, "ui/pages/index.lyngl", "/// @Auth\npub fn Home() { <Part /> }\n")
  write(
    dir,
    "ui/parts/part.lyngl",
    "/// @Auth\n/// @Route(\"/part\")\npub fn Part() { return <p>x</p> }\n",
  )
  write(dir, "ui/pages/layout.lyngl", "pub fn Frame() { return <p>x</p> }\n")
  checked() |> should.equal([])
  write(
    dir,
    "ui/parts/part.lyngl",
    "/// @Auth\npub fn Part() { return <p>x</p> }\n",
  )
  write(
    dir,
    "ui/pages/layout.lyngl",
    "/// @Auth\npub fn Frame() { return <p>x</p> }\n",
  )
  checked() |> list.sort(string.compare) |> should.equal(["Frame ", "Part i"])
}

pub fn a_name_is_there_once_test() {
  let f = "/// @Server\npub fn twice() { return 1 }\n"
  string.contains(errors(f <> f), "twice") |> should.be_true
}

/// The console asks who you are, and then each panel asks again.
pub fn admin_panels_ask_for_their_permission_test() {
  let dir = fresh("guards-admin")
  write(dir, "ui/pages/index.lyngl", "pub fn Home() { return <p>x</p> }\n")
  let aid = app.create(dir)
  app.boot(aid) |> should.equal(Ok(Nil))
  admin.reset()
  app.enable_admin(aid, "Guards")
  admin.group("G", "", 1, "")
  admin.register(
    admin.AdminPanel(
      "g_wipe",
      "G",
      "action",
      "Wipe",
      "",
      1,
      [],
      "data.wipe",
      True,
      "",
      fn(_, _) { Ok(JStr("wiped")) },
    ),
  )
  permissions.define_role("helper", ["admin.access"])
  permissions.define_role("owner", ["admin.access", "data.wipe"])
  env.set_var("APP_ENV", "production")
  let tc = testing.client(aid)
  let wipe = fn() {
    testing.admin_api(
      tc,
      "POST",
      "/invoke",
      JObj([#("id", JStr("g_wipe")), #("args", JObj([]))]),
    ).status
  }
  // the password was right, but a member may not come in
  admin.use_accounts(admin.Accounts(
    attempt: fn(name, _) { Ok(person(name)) },
    admins: fn() { [] },
    sign_in: be,
  ))
  let visitor = wipe()
  let found =
    list.map(["member", "helper", "owner"], fn(name) {
      be(JNull)
      #(testing.admin_login(tc, name, "x").status, wipe())
    })
  env.unset_var("APP_ENV")
  admin.reset()
  auth.reset()
  permissions.reset()
  visitor |> should.equal(401)
  found |> should.equal([#(403, 401), #(200, 403), #(200, 200)])
}

/// A page of another site can't make a visitor's browser change something here.
pub fn endpoints_refuse_other_sites_test() {
  let dir = fresh("guards-csrf")
  auth.reset()
  write(dir, "ui/pages/index.lyngl", "pub fn Home() { return <p>x</p> }\n")
  let aid = app.create(dir)
  app.boot(aid) |> should.equal(Ok(Nil))
  app.add_endpoint(aid, "POST", "/buy", "buy", rpc.empty_attrs(), [], fn(_, _) {
    auth.session_put("cart", JInt(1))
    http.response_text(auth.csrf_token(), 200)
  })
  let tc = testing.client(aid)
  let post = fn(headers) { testing.request(tc, "POST", "/buy", headers, <<>>) }
  let token = testing.body_str(post([#("sec-fetch-site", "same-origin")]))
  let status = fn(headers) { post(headers).status }
  status([#("origin", "http://localhost")]) |> should.equal(200)
  status([#("sec-fetch-site", "cross-site")]) |> should.equal(403)
  status([#("sec-fetch-site", "same-site")]) |> should.equal(403)
  status([#("origin", "https://evil.example")]) |> should.equal(403)
  status([#("origin", "null")]) |> should.equal(403)
  status([#("origin", "https://evil.example"), #("x-csrf-token", "wrong")])
  |> should.equal(403)
  // a page of ours under another name may send the token it was given
  status([#("sec-fetch-site", "same-site"), #("x-csrf-token", token)])
  |> should.equal(200)
}

/// LYN_ADMIN_PASSWORD gives the console an account of its own, and the app none.
pub fn the_account_of_the_settings_test() {
  let dir = fresh("guards-env-admin")
  write(dir, "ui/pages/index.lyngl", "pub fn Home() { return <p>x</p> }\n")
  let aid = app.create(dir)
  app.boot(aid) |> should.equal(Ok(Nil))
  admin.reset()
  auth.reset()
  // (sign-ins of other tests count for the limit too)
  middleware.rate_limit_reset()
  app.enable_admin(aid, "Settings")
  admin.group("G", "", 1, "")
  admin.register(
    admin.AdminPanel(
      "e_wipe",
      "G",
      "action",
      "Wipe",
      "",
      1,
      [],
      "data.wipe",
      True,
      "",
      fn(_, _) { Ok(JStr("wiped")) },
    ),
  )
  env.set_var("APP_ENV", "production")
  let tc = testing.client(aid)
  let wipe = fn() {
    testing.admin_api(
      tc,
      "POST",
      "/invoke",
      JObj([#("id", JStr("e_wipe")), #("args", JObj([]))]),
    ).status
  }
  let sign_in = fn(name, password) {
    testing.admin_login(tc, name, password).status
  }
  env.set_var("LYN_ADMIN_PASSWORD", "short")
  let too_short = sign_in("admin", "short")
  env.set_var("LYN_ADMIN_PASSWORD", "a-long-password")
  env.set_var("LYN_ADMIN_USER", "boss")
  let wrong = [
    sign_in("boss", "another-password"),
    sign_in("admin", "a-long-password"),
    sign_in("boss", ""),
    wipe(),
  ]
  let before = testing.cookies(tc)
  let right = sign_in("boss", "a-long-password")
  let inside = [testing.get(tc, "/_lyn/admin").status, wipe()]
  let new_session = testing.cookies(tc) != before
  testing.get(tc, "/")
  let nobody = auth.user()
  env.set_var("LYN_ADMIN_PASSWORD", "a-new-password")
  let after_change = wipe()
  let _ = sign_in("boss", "a-new-password")
  let again = wipe()
  testing.admin_api(tc, "POST", "/logout", JNull)
  let signed_out = wipe()
  env.unset_var("APP_ENV")
  env.unset_var("LYN_ADMIN_PASSWORD")
  env.unset_var("LYN_ADMIN_USER")
  admin.reset()
  auth.reset()
  too_short |> should.equal(400)
  wrong |> should.equal([401, 401, 422, 401])
  right |> should.equal(200)
  inside |> should.equal([200, 200])
  new_session |> should.be_true
  nobody |> should.equal(JNull)
  [after_change, again, signed_out] |> should.equal([401, 200, 401])
}

/// An IPv6 visitor has a whole network of addresses and may use another one each time.
pub fn limits_count_a_network_test() {
  list.each(
    [
      #("2001:db8:1:2:3:4:5:6", "2001:db8:1:2::/64"),
      #("2001:DB8:1:2::1", "2001:db8:1:2::/64"),
      #("2001:db8:1:3::1", "2001:db8:1:3::/64"),
      #("::ffff:192.0.2.7", "192.0.2.7"),
      #("::1", "::1"),
      #("192.0.2.7", "192.0.2.7"),
      #("fe80::1%en0", "fe80::/64"),
      #("unknown", "unknown"),
      #("", ""),
    ],
    fn(c) { #(c.0, http.network(c.0)) |> should.equal(c) },
  )
  bench.clean()
  let from = fn(address) { http.new_request("GET", "/", [], <<>>, address) }
  let limited = middleware.rate_limit_middleware("net", 2, 60)(_, fn(_) {
    http.response_text("ok", 200)
  })
  let ask = fn(address) { limited(from(address)).status }
  list.map(
    ["2001:db8::1", "2001:db8::2", "2001:db8::3", "2001:db8:0:1::3"],
    ask,
  )
  |> should.equal([200, 200, 429, 200])
  list.each(list.repeat(Nil, 20), fn(_) {
    auth.signin_failed("a", from("2001:db8::1"))
  })
  auth.signin_allowed("b", from("2001:db8::ffff")) |> should.be_false
  auth.signin_allowed("b", from("2001:db8:0:9::1")) |> should.be_true
  bench.clean()
}
