//// What a request doesn't do when nobody asks for it. In production a page, an endpoint or
//// a server function that needs neither the database nor the visitor sends no query, asks
//// nobody who the visitor is, and looks once whether the address is a file of `public/`.

import bench.{type Bench}
import gleam/list
import gleam/string
import gleeunit/should
import lyn/app
import lyn/auth
import lyn/crypto
import lyn/db
import lyn/env
import lyn/ffi
import lyn/http.{type Response}
import lyn/json.{type JVal, JInt, JNull, JObj, JStr}
import lyn/permissions
import lyn/rpc
import lyn/testing

@external(erlang, "lyn_test_ffi", "asked_during")
fn asked_during(work: fn() -> a) -> #(a, List(String))

const pages =
  "module app/pages

/// @Server
pub fn add_up(a: Int, b: Int) { return a + b }

// @Route(\"/plain\")
pub fn Plain() { return (<p>Plain</p>) }

// @Route(\"/adds\")
pub fn Adds() {
  let n = state(0)
  return (<button onClick={() => n = add_up(n, 1)}>{n}</button>)
}

// @Route(\"/asks\")
pub fn Asks() {
  let n = state(0)
  return (<button onClick={() => n = n + 1}>{n > 0 && allowed(\"tea.pour\") ? \"may\" : \"may not\"}</button>)
}

// @Route(\"/gated\")
pub fn Gated() {
  let n = state(0)
  return (<div><button onClick={() => n = n + 1}>{n}</button>{n > 0 ? <b permission=\"tea.pour\">Pour</b> : null}</div>)
}
"

const asked_for_user = "idle_test:user"

/// An app in production, with a database, roles and somebody who is signed in: who, the
/// database says.
fn in_production(test_it: fn(Bench) -> Nil) -> Nil {
  let prepare = fn(b: Bench) {
    env.set_var("APP_ENV", "production")
    db.connect("sqlite::memory:") |> should.be_ok
    db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, role TEXT)", [])
    |> should.be_ok
    db.execute("INSERT INTO users VALUES (7, 'pourer')", []) |> should.be_ok
    permissions.define_role("pourer", ["tea.pour"])
    auth.configure_resolver(fn() {
      ffi.kv_put(asked_for_user, True)
      case db.query("SELECT id, role FROM users WHERE id = 7", []) {
        Ok([row]) -> row
        _ -> JNull
      }
    })
    app.add_endpoint(
      b.app,
      "GET",
      "/api/ping",
      "ping",
      rpc.empty_attrs(),
      [],
      fn(_, _) { http.response_json(JObj([#("pong", JInt(1))]), 200) },
    )
  }
  let files = [#("ui/pages/all.lyngl", pages), #("public/app.css", "p{}")]
  bench.with("idle", files, prepare, test_it)
}

fn permissions_of(res: Response) -> Result(String, Nil) {
  case
    ffi.regex_find_all(
      testing.body_str(res),
      "<meta name=\"lyn-permissions\" content=\"([^\"]*)\">",
    )
  {
    [[content]] -> Ok(content)
    _ -> Error(Nil)
  }
}

pub fn a_request_asks_only_for_what_its_answer_needs_test() {
  use b <- in_production
  let requests = [
    #("/plain", "<p>Plain</p>", fn() { testing.get(b.tc, "/plain") }),
    #("/adds", "data-pe-id", fn() { testing.get(b.tc, "/adds") }),
    #("/api/ping", "{\"pong\":1}", fn() { testing.get(b.tc, "/api/ping") }),
    #("add_up", "3", fn() { testing.rpc(b.tc, "add_up", [JInt(1), JInt(2)]) }),
  ]
  // (the first page reads the browser's code from the disk)
  list.each(requests, fn(r) { r.2() })
  use #(what, expected, ask) <- list.each(requests)
  ffi.kv_del(asked_for_user)
  let #(res, asked) = asked_during(ask)
  bench.is(res, 200)
  bench.contains(testing.body_str(res), expected)
  // Is there such a file in public/? The files come first, so that has to be looked up
  let looks = case what {
    "add_up" -> []
    _ -> ["file:read_file_info"]
  }
  #(
    what,
    list.filter(asked, fn(call) { !string.starts_with(call, "prim_file:") }),
  )
  |> should.equal(#(what, looks))
  ffi.kv_keys_prefix(asked_for_user) |> should.equal([])
  permissions_of(res) |> should.equal(Error(Nil))
}

pub fn browser_code_that_asks_gets_the_visitors_permissions_test() {
  use b <- in_production
  use path <- list.each(["/asks", "/gated"])
  let #(res, asked) = asked_during(fn() { testing.get(b.tc, path) })
  permissions_of(res) |> should.equal(Ok("[&quot;tea.pour&quot;]"))
  list.contains(asked, "lyn_sqlite_ffi:run") |> should.be_true
}

/// Who the visitor is, is found out once in a request, and again in the next one.
pub fn the_visitor_is_looked_up_once_in_each_request_test() {
  use b <- in_production
  let seen = "idle_test:seen"
  ffi.kv_put(seen, 0)
  auth.configure_resolver(fn() {
    let assert Ok(n) = ffi.kv_get(seen)
    ffi.kv_put(seen, ffi.unsafe_coerce(n) + 1)
    JObj([#("id", JStr(crypto.random_hex(4)))])
  })
  let who = fn(_, _) { http.response_json(same(auth.user(), auth.user()), 200) }
  app.add_endpoint(b.app, "GET", "/api/who", "who", rpc.empty_attrs(), [], who)
  let first = testing.body_str(testing.get(b.tc, "/api/who"))
  let second = testing.body_str(testing.get(b.tc, "/api/who"))
  bench.contains(first, "\"id\"")
  { first == second } |> should.be_false
  ffi.kv_get(seen) |> should.equal(Ok(ffi.unsafe_coerce(2)))
}

fn same(a: JVal, b: JVal) -> JVal {
  a |> should.equal(b)
  a
}
