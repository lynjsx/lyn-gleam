//// Studio's API: who may ask, and what comes of odd questions, odd data and of nothing
//// being there. (That the answers have the shapes of the contract: contract_test. The
//// UI kit, the CRUD generator, the profiler and the demos have tests of their own.)

import bench.{type Bench}
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import gleeunit/should
import lyn/app
import lyn/auth
import lyn/batteries
import lyn/db
import lyn/env
import lyn/ffi
import lyn/html
import lyn/http
import lyn/json.{type JVal, JArr, JBool, JInt, JNull, JObj, JStr}
import lyn/rpc
import lyn/testing

@external(erlang, "lyn_test_ffi", "in_parallel")
fn in_parallel(n: Int, run: fn(Int) -> a) -> List(a)

fn with(
  files: List(#(String, String)),
  prepare: fn(Bench) -> Nil,
  test_it: fn(Bench) -> Nil,
) -> Nil {
  use b <- bench.with("studio é", files, fn(b) {
    app.enable_studio(b.app) |> should.be_ok
    prepare(b)
  })
  test_it(b)
}

fn memory(_: Bench) -> Nil {
  db.connect("sqlite::memory:") |> should.be_ok
  Nil
}

fn sql(text: String) -> Nil {
  db.execute(text, []) |> should.be_ok
  Nil
}

fn read(b: Bench, action: String) -> JVal {
  let #(status, answer) = bench.studio(b, action, JNull)
  #(action, status) |> should.equal(#(action, 200))
  answer
}

fn post(
  b: Bench,
  action: String,
  fields: List(#(String, JVal)),
) -> #(Int, JVal) {
  bench.studio(b, action, JObj(fields))
}

fn refused(answer: #(Int, JVal), status: Int, says: String) -> Nil {
  bench.contains(bench.error_of(answer), says)
  answer.0 |> should.equal(status)
}

fn first(v: JVal, key: String) -> JVal {
  json.get_arr(v, key) |> list.first |> result.unwrap(JNull)
}

const reads = [
  "overview", "routes", "graph", "services", "middlewares", "impersonation",
  "db/tables", "migrations", "queue", "cache", "profiler", "ui/catalog",
  "diagnostics", "schedules", "schedule", "env",
]

const mutations = [
  "impersonation/start", "impersonation/stop", "env/reveal", "db/query",
  "migrations/run", "migrations/rollback", "queue/work", "queue/retry",
  "queue/forget", "cache/forget", "cache/flush", "profiler/clear", "live/send",
  "schedules/run", "mail/clear", "ui/remote/install", "ui/add", "ui/crud",
  "ui/export", "ui/install",
]

// --- Who may ask ---

/// Each mutation needs POST, Studio's header and a page of Studio's own; nothing happens
/// before that is clear.
pub fn mutations_come_from_studios_own_page_test() {
  use b <- with([], memory)
  batteries.cache_put("kept", JInt(1), 60, [])
  let send = fn(action, method, headers) {
    testing.request(b.tc, method, "/_lyn/studio/api/" <> action, headers, <<
      "{}",
    >>)
  }
  let header = #("x-lyn-studio", "1")
  use action <- list.each(mutations)
  list.each(["GET", "PUT", "DELETE", "HEAD"], fn(method) {
    let res = send(action, method, [header])
    #(action, res.status) |> should.equal(#(action, 405))
    http.response_header(res, "allow") |> should.equal("POST")
  })
  list.each(
    [
      [],
      [#("x-lyn-studio", "0")],
      [#("x-lyn-studio", "1, 1")],
      [#("x-lyn-admin", "1")],
      [header, #("sec-fetch-site", "cross-site")],
      [header, #("sec-fetch-site", "same-site")],
      [header, #("origin", "https://evil.example")],
      [header, #("origin", "http://localhost:1")],
      [header, #("host", "evil.example")],
      [header, #("x-forwarded-for", "203.0.113.9")],
    ],
    fn(headers) {
      #(action, headers, send(action, "POST", headers).status)
      |> should.equal(#(action, headers, 403))
    },
  )
  batteries.cache_get("kept") |> should.equal(Ok(JInt(1)))
}

/// Looking something up at GitHub, and what the app sent to people, is a call of Studio's
/// page too, though it is a GET.
pub fn github_and_mail_are_for_studio_only_test() {
  use b <- with([], fn(_) { Nil })
  use action <- list.each([
    "ui/remote", "ui/remote/preview?file=a.lyngl", "live", "mail",
    "mail/message?id=1",
  ])
  let get = fn(headers) {
    testing.get_headers(b.tc, "/_lyn/studio/api/" <> action, headers).status
  }
  get([]) |> should.equal(403)
  get([#("x-lyn-studio", "1"), #("sec-fetch-site", "same-site")])
  |> should.equal(403)
}

pub fn the_page_and_unknown_addresses_test() {
  use b <- with([], fn(_) { Nil })
  let ask = fn(method, path) { testing.request(b.tc, method, path, [], <<>>) }
  let page = ask("GET", "/_lyn/studio")
  page.status |> should.equal(200)
  http.response_header(page, "content-security-policy")
  |> should.equal("frame-ancestors 'none'")
  http.response_header(page, "x-frame-options") |> should.equal("DENY")
  http.response_header(page, "cache-control") |> should.equal("no-store")
  ask("HEAD", "/_lyn/studio/").status |> should.equal(200)
  let res = ask("POST", "/_lyn/studio")
  // (a form of another kind of page is stopped before Studio sees it)
  list.contains([403, 405], res.status) |> should.be_true
  ask("GET", "/_lyn/studio/other").status |> should.equal(404)
  list.each(["", "nope", "overview/x", "db", "OVERVIEW", "ui/remote%00"], fn(a) {
    ask("GET", "/_lyn/studio/api/" <> a).status |> should.equal(404)
  })
}

/// With a guard of the app's own, the guard decides, also in production.
pub fn a_guard_decides_test() {
  use b <- with([], fn(b) {
    app.guard_studio(
      b.app,
      fn(req) {
        case http.header(req, "x-key", "") {
          "right" -> True
          "crash" -> panic as "guard"
          _ -> False
        }
      },
      True,
    )
  })
  let ask = fn(headers) {
    testing.get_headers(b.tc, "/_lyn/studio/api/overview", headers).status
  }
  let all = fn() {
    ask([]) |> should.equal(403)
    ask([#("x-key", "crash")]) |> should.equal(403)
    ask([#("x-key", "right")]) |> should.equal(200)
    // (without names of its own it answers at any; another site stays out)
    ask([#("x-key", "right"), #("host", "team.example")]) |> should.equal(200)
    ask([#("x-key", "right"), #("sec-fetch-site", "cross-site")])
    |> should.equal(403)
  }
  all()
  env.set_var("APP_ENV", "production")
  all()
  // Only the names that are allowed, when there are some
  app.allow_studio_hosts(b.app, ["studio.example"])
  ask([#("x-key", "right"), #("host", "team.example")]) |> should.equal(403)
  ask([#("x-key", "right"), #("host", "studio.example")]) |> should.equal(200)
  ask([#("x-key", "right"), #("host", "localhost")]) |> should.equal(403)
}

pub fn no_studio_in_production_test() {
  use b <- with([], fn(_) { Nil })
  env.set_var("APP_ENV", "production")
  list.each(reads, fn(a) {
    let #(status, _) = bench.studio(b, a, JNull)
    { status == 403 || status == 404 } |> should.be_true
  })
  list.each(mutations, fn(a) {
    let #(status, _) = post(b, a, [])
    { status == 403 || status == 404 } |> should.be_true
  })
}

/// A body that isn't an object of fields is an error everywhere, and does nothing.
pub fn bodies_that_are_no_objects_test() {
  use b <- with([], fn(b) {
    memory(b)
    sql("CREATE TABLE t (a)")
  })
  let send = fn(action, bytes) {
    testing.request(
      b.tc,
      "POST",
      "/_lyn/studio/api/" <> action,
      [
        #("x-lyn-studio", "1"),
        #("content-type", "application/json"),
        #("sec-fetch-site", "same-origin"),
      ],
      bytes,
    ).status
  }
  let with_body = [
    "impersonation/start", "env/reveal", "db/query", "queue/work", "queue/retry",
    "queue/forget", "cache/forget", "ui/remote/install", "ui/add", "ui/crud",
    "ui/export", "ui/install",
  ]
  use action <- list.each(with_body)
  use body <- list.each([
    <<"[]">>,
    <<"null">>,
    <<"5">>,
    <<"\"x\"">>,
    <<"{">>,
    <<"{\"a\":">>,
    <<255, 254>>,
    <<0>>,
  ])
  #(action, send(action, body)) |> should.equal(#(action, 400))
}

// --- Nothing there ---

pub fn an_empty_project_test() {
  use b <- with([], fn(_) { Nil })
  list.each(reads, read(b, _))
  let overview = read(b, "overview")
  json.get(overview, "dbConnected") |> should.equal(JBool(False))
  json.get(overview, "dbDriver") |> should.equal(JNull)
  json.get(overview, "filesCount") |> should.equal(JInt(0))
  json.get(overview, "env") |> should.equal(JArr([]))
  list.each(["db/tables", "migrations", "queue"], fn(a) {
    json.get(read(b, a), "connected") |> should.equal(JBool(False))
  })
  list.each(
    [
      #("db/query", [#("sql", JStr("SELECT 1"))]),
      #("migrations/run", []),
      #("migrations/rollback", []),
      #("queue/work", []),
      #("queue/retry", [#("all", JBool(True))]),
      #("queue/forget", [#("id", JInt(1))]),
    ],
    fn(a) { refused(post(b, a.0, a.1), 400, "Database is not connected") },
  )
  refused(bench.studio(b, "db/rows?table=x", JNull), 400, "not connected")
  // No accounts to try the app as
  json.get(read(b, "impersonation"), "accounts") |> should.equal(JArr([]))
}

// --- Routes ---

pub fn where_a_function_is_and_what_it_takes_test() {
  use b <- with(
    [
      #(
        "src/shop.gleam",
        "// é\npub fn boot() {\n  rpc.register(\"find_tea\")\n}\n",
      ),
      #(
        "ui/pages/index.lyngl",
        "module app/pages\n\npub fn Home() {\n  return <p>x</p>\n}\n",
      ),
      #(
        "ui/pages/layout.lyngl",
        "module app/pages\n\npub fn Layout(children: String = \"\") {\n  return <div>{children}</div>\n}\n",
      ),
    ],
    fn(b) {
      let open = rpc.empty_attrs()
      let spec = fn(name, file) {
        rpc.RpcSpec(
          name: name,
          params: [
            rpc.ParamSpec("q", "", False, JNull),
            rpc.ParamSpec("limit", "Int", True, JInt(5)),
          ],
          attrs: open,
          source_file: file,
          handler: fn(_, _) { Ok(JNull) },
        )
      }
      rpc.register(spec("find_tea", "src/shop.gleam"))
      rpc.register(spec("find_cup", "src/shop.gleam"))
      rpc.register(spec("find_pot", "src/gone.gleam"))
      app.add_endpoint(
        b.app,
        "GET",
        "/files/{...path}",
        "files",
        open,
        [],
        fn(_, _) { http.response_text("x", 200) },
      )
    },
  )
  let routes = read(b, "routes")
  let function = fn(name) {
    json.get_arr(routes, "serverFunctions")
    |> list.find(fn(f) { json.get(f, "function") == JStr(name) })
    |> result.unwrap(JNull)
  }
  json.get(function("find_tea"), "line") |> should.equal(JInt(3))
  json.get(function("find_cup"), "line") |> should.equal(JInt(0))
  json.get(function("find_pot"), "line") |> should.equal(JInt(0))
  json.get(function("find_tea"), "path") |> should.equal(JStr("src/shop.gleam"))
  json.get(function("find_tea"), "signature")
  |> should.equal(JStr("find_tea(q: Any, limit: Int = 5)"))
  first(first(routes, "endpoints"), "params")
  |> json.get("name")
  |> should.equal(JStr("path"))
  json.get_arr(first(routes, "pages"), "layouts")
  |> list.length
  |> should.equal(1)
}

pub fn the_apps_own_middlewares_have_names_test() {
  let anonymous = fn(x: Int) {
    fn(req, next: fn(http.Request) -> http.Response) {
      http.set_header(next(req), "x-n", int.to_string(x))
    }
  }
  use b <- with([], fn(b) {
    app.use_middleware(b.app, a_middleware)
    app.use_middleware(b.app, anonymous(1))
  })
  let names =
    json.get_arr(read(b, "middlewares"), "global") |> list.map(json.as_str)
  let assert [named, unnamed] = names
  named |> should.equal("studio_test.a_middleware")
  bench.contains(unnamed, "studio_test")
}

pub fn a_middleware(
  req: http.Request,
  next: fn(http.Request) -> http.Response,
) -> http.Response {
  next(req)
}

// --- Another account, .env ---

pub fn trying_the_app_as_somebody_test() {
  use b <- with([], fn(b) {
    memory(b)
    sql(
      "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, password_hash TEXT)",
    )
    sql(
      "INSERT INTO users VALUES (1, 'Al', 'al@example.com', 'the-hash'), (9007199254740993, 'Zoë </script>', NULL, NULL)",
    )
  })
  let start = fn(fields) { post(b, "impersonation/start", fields) }
  refused(start([]), 400, "Specify an account id or email")
  refused(start([#("id", JInt(77))]), 404, "No account with the id '77'")
  refused(
    start([#("email", JStr("no@example.com"))]),
    404,
    "No account with the email 'no@example.com'",
  )
  refused(start([#("id", JArr([]))]), 422, "\"id\"")
  refused(start([#("id", JStr("1 OR 1=1"))]), 404, "No account")
  json.get(read(b, "impersonation"), "isImpersonating")
  |> should.equal(JBool(False))
  // An id with more digits than the browser's numbers have
  let #(status, answer) = start([#("id", JStr("9007199254740993"))])
  status |> should.equal(200)
  json.get_str(json.get(answer, "currentUser"), "name", "")
  |> should.equal("Zoë </script>")
  json.get(json.get(answer, "currentUser"), "id")
  |> should.equal(JStr("9007199254740993"))
  start([#("email", JStr("AL@example.com"))]).0 |> should.equal(200)
  let who = read(b, "impersonation")
  string.contains(json.encode(who), "the-hash") |> should.be_false
  post(b, "impersonation/stop", []).0 |> should.equal(200)
  post(b, "impersonation/stop", []).0 |> should.equal(200)
  json.get(read(b, "impersonation"), "isImpersonating")
  |> should.equal(JBool(False))
}

/// Of .env the page has the names, and one value after a click.
pub fn values_of_env_are_covered_test() {
  use b <- with(
    [#(".env", "KEY=abcdefgh12345\r\nEMPTY=\r\nNAME=\"Zoë </script>\"\r\n")],
    fn(_) { Nil },
  )
  list.each(["overview", "env"], fn(a) {
    let text = json.encode(read(b, a))
    bench.contains(text, "KEY")
    string.contains(text, "abcdefgh12345") |> should.be_false
  })
  let reveal = fn(key) { post(b, "env/reveal", [#("key", key)]) }
  json.get(reveal(JStr("KEY")).1, "value")
  |> should.equal(JStr("abcdefgh12345"))
  json.get(reveal(JStr("NAME")).1, "value")
  |> should.equal(JStr("Zoë </script>"))
  json.get(reveal(JStr("EMPTY")).1, "value") |> should.equal(JStr(""))
  // Only what the file has: not this computer's environment
  list.each(
    [JStr("PATH"), JStr("HOME"), JStr(""), JNull, JStr("KEY\u{0000}")],
    fn(k) { refused(reveal(k), 404, "Unknown .env variable") },
  )
  refused(reveal(JArr([])), 422, "\"key\" must be text")
}

// --- Tables ---

const odd = "t \"é'`;-- 🙂"

pub fn tables_with_odd_names_and_data_test() {
  use b <- with([], fn(b) {
    memory(b)
    sql(
      "CREATE TABLE "
      <> db.quote_ident(odd)
      <> " (\"a b\" TEXT, \"</script>\" BLOB, big INTEGER)",
    )
    sql(
      "INSERT INTO "
      <> db.quote_ident(odd)
      <> " VALUES ('x' || char(0) || 'y', x'fffe00', 9007199254740993), (NULL, NULL, NULL)",
    )
    sql("CREATE TABLE empty_one (id INTEGER PRIMARY KEY)")
    sql("CREATE VIEW not_a_table AS SELECT 1 AS one")
  })
  let tables = json.get_arr(read(b, "db/tables"), "tables")
  list.map(tables, json.get_str(_, "name", ""))
  |> should.equal(["empty_one", odd])
  let path = fn(name, more) {
    "db/rows?table=" <> html.url_encode(name) <> more
  }
  let page = read(b, path(odd, ""))
  json.get(page, "total") |> should.equal(JInt(2))
  let assert [one, none] = json.get_arr(page, "items")
  json.get(one, "a b") |> should.equal(JStr("x\u{0000}y"))
  json.get(one, "big") |> should.equal(JStr("9007199254740993"))
  bench.contains(json.get_str(one, "</script>", ""), "")
  json.get(none, "a b") |> should.equal(JNull)
  // No key: none of the columns says it is one
  json.get_arr(page, "columns")
  |> list.any(fn(c) { json.get(c, "pk") == JBool(True) })
  |> should.be_false
  json.get(read(b, path("empty_one", "")), "lastPage") |> should.equal(JInt(1))
  list.each(
    ["nope", "", "not_a_table", "sqlite_master", "empty_one; DROP"],
    fn(t) { refused(bench.studio(b, path(t, ""), JNull), 404, "Unknown table") },
  )
}

pub fn pages_of_a_long_table_test() {
  use b <- with([], fn(b) {
    memory(b)
    sql("CREATE TABLE many (id INTEGER PRIMARY KEY)")
    sql(
      "INSERT INTO many WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 450) SELECT i FROM n",
    )
  })
  let page = fn(query) { read(b, "db/rows?table=many" <> query) }
  let is = fn(query, rows, page_number, per_page, last, more) {
    let p = page(query)
    #(
      list.length(json.get_arr(p, "items")),
      json.get(p, "page"),
      json.get(p, "perPage"),
      json.get(p, "lastPage"),
      json.get(p, "hasMore"),
    )
    |> should.equal(#(
      rows,
      JInt(page_number),
      JInt(per_page),
      JInt(last),
      JBool(more),
    ))
  }
  is("", 25, 1, 25, 18, True)
  is("&page=5&perPage=100", 50, 5, 100, 5, False)
  is("&page=6&perPage=100", 0, 6, 100, 5, False)
  is("&page=0&perPage=0", 1, 1, 1, 450, True)
  is("&page=-3&perPage=1000", 100, 1, 100, 5, True)
  is("&page=abc&perPage=1.5", 25, 1, 25, 18, True)
  is("&page=99999999999999999999", 0, 1_000_000_000_000, 25, 18, False)
}

/// A table that can't be read is there with its reason; the others are still shown.
pub fn a_table_that_cannot_be_read_test() {
  use b <- with([], fn(b) {
    let file = b.dir <> "/damaged.sqlite"
    db.connect(file) |> should.be_ok
    sql("PRAGMA journal_mode = DELETE")
    sql("CREATE TABLE good (id INTEGER)")
    sql("CREATE TABLE torn (id INTEGER)")
    let page_of = fn(key) { db.scalar_int(key, [], 0) }
    let size = page_of("PRAGMA page_size")
    let page = page_of("SELECT rootpage FROM sqlite_master WHERE name = 'torn'")
    db.disconnect()
    let assert Ok(bytes) = ffi.read_file_bin(file)
    let at = { page - 1 } * size
    let assert Ok(before) = bit_array.slice(bytes, 0, at)
    let after = bit_array.byte_size(bytes) - at - 8
    let assert Ok(rest) = bit_array.slice(bytes, at + 8, after)
    ffi.write_file_bin(file, <<before:bits, -1:size(64), rest:bits>>)
    |> should.be_ok
    db.connect(file) |> should.be_ok
    Nil
  })
  let tables = json.get_arr(read(b, "db/tables"), "tables")
  let named = fn(n) {
    list.find(tables, fn(t) { json.get(t, "name") == JStr(n) })
    |> result.unwrap(JNull)
  }
  json.get(named("good"), "rows") |> should.equal(JInt(0))
  json.get(named("torn"), "rows") |> should.equal(JNull)
  { json.get_str(named("torn"), "error", "") != "" } |> should.be_true
  bench.studio(b, "db/rows?table=torn", JNull).0 |> should.equal(500)
}

pub fn the_sql_runner_test() {
  use b <- with([], fn(b) {
    memory(b)
    sql("CREATE TABLE t (id INTEGER PRIMARY KEY, n TEXT)")
    sql(
      "INSERT INTO t WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 250) SELECT i, 'é' FROM n",
    )
  })
  let run = fn(text, more) { post(b, "db/query", [#("sql", text), ..more]) }
  let answer = run(JStr("SELECT * FROM t; "), []).1
  json.get(answer, "type") |> should.equal(JStr("select"))
  list.length(json.get_arr(answer, "rows")) |> should.equal(200)
  list.each([JNull, JStr(""), JStr("  ")], fn(s) {
    refused(run(s, []), 400, "SQL query is required")
  })
  refused(run(JArr([]), []), 422, "\"sql\" must be text")
  let write = JStr("DELETE FROM t")
  refused(run(write, []), 403, "Allow write queries")
  // Only true (or 1): nothing that only looks like it
  list.each(
    [JStr("true"), JStr("yes"), JInt(2), JArr([JInt(1)]), JObj([])],
    fn(v) { refused(run(write, [#("allowWrite", v)]), 422, "allowWrite") },
  )
  refused(run(write, [#("allowWrite", JNull)]), 403, "Not run")
  db.scalar_int("SELECT COUNT(*) FROM t", [], 0) |> should.equal(250)
  let done =
    run(JStr("DELETE FROM t WHERE id > 5"), [#("allowWrite", JBool(True))])
  json.get(done.1, "affected") |> should.equal(JInt(245))
  refused(run(JStr("SELECT * FROM nope"), []), 500, "nope")
  refused(
    run(JStr("INSERT INTO nope VALUES (1)"), [#("allowWrite", JBool(True))]),
    500,
    "nope",
  )
}

/// What the app writes after it is there for everybody, and not part of a transaction that nobody ends.
pub fn a_write_in_the_sql_runner_leaves_no_transaction_open_test() {
  let path = ffi.temporary_folder() <> "/lyn-gleam-typed.sqlite"
  let forget = fn() {
    list.each(["", "-wal", "-shm"], fn(end) { ffi.rm_rf(path <> end) })
  }
  forget()
  use b <- with([], fn(_) {
    db.connect("sqlite:" <> path) |> should.be_ok
    sql("CREATE TABLE typed (id INTEGER PRIMARY KEY)")
    sql("INSERT INTO typed VALUES (1)")
  })
  [
    #("BEGIN", 422, "what it did since then was rolled back"),
    #("BEGIN IMMEDIATE", 422, "what it did since then was rolled back"),
    #("SAVEPOINT s", 422, "what it did since then was rolled back"),
    #("INSERT INTO typed VALUES (1)", 500, "UNIQUE"),
    #("COMMIT", 500, "no transaction"),
  ]
  |> list.index_map(fn(c, i) {
    let id = 100 + i
    refused(
      post(b, "db/query", [
        #("sql", JStr(c.0)),
        #("allowWrite", JBool(True)),
      ]),
      c.1,
      c.2,
    )
    sql("INSERT INTO typed VALUES (" <> int.to_string(id) <> ")")
    // (a new connection sees what is stored)
    db.connect("sqlite:" <> path) |> should.be_ok
    #(c.0, db.scalar_int("SELECT MAX(id) FROM typed", [], 0))
    |> should.equal(#(c.0, id))
  })
  // The transaction that the app has open is the app's to end
  let assert Ok(_) =
    db.transaction(fn() { db.execute_typed("INSERT INTO typed VALUES (2)") })
  db.scalar_int("SELECT COUNT(*) FROM typed", [], 0) |> should.equal(7)
  db.disconnect()
  forget()
}

// --- Migrations ---

const up_down = "CREATE TABLE one (id INTEGER);\n-- down\nDROP TABLE one;\n"

pub fn migrations_run_once_test() {
  use b <- with(
    [
      #(
        "database/migrations/001_one.sql",
        string.replace(up_down, "\n", "\r\n"),
      ),
      #(
        "database/migrations/002_é two.sql",
        string.replace(up_down, "one", "two"),
      ),
      #("database/migrations/notes.txt", "not one"),
    ],
    memory,
  )
  json.get_str(read(b, "migrations"), "directory", "")
  |> should.equal("database/migrations")
  // Asked for several times at once: each file is applied by one of them
  let applied =
    in_parallel(4, fn(_) {
      let a = post(b, "migrations/run", [])
      a.0 |> should.equal(200)
      json.get_arr(a.1, "applied") |> list.map(json.as_str)
    })
    |> list.flatten
  list.sort(applied, string.compare)
  |> should.equal(["001_one", "002_é two"])
  json.get_arr(read(b, "migrations"), "migrations")
  |> list.map(json.get_str(_, "status", ""))
  |> should.equal(["ran", "ran"])
  let undone =
    in_parallel(2, fn(_) {
      json.get_arr(post(b, "migrations/rollback", []).1, "rolledBack")
      |> list.map(json.as_str)
    })
    |> list.flatten
  list.sort(undone, string.compare) |> should.equal(["001_one", "002_é two"])
  db.has_table("one") |> should.be_false
}

/// One that fails says so, and those before it stay.
pub fn a_migration_that_is_wrong_test() {
  use b <- with(
    [
      #("database/migrations/001_one.sql", up_down),
      #(
        "database/migrations/002_bad.sql",
        "CREATE TABLE half (id INTEGER);\nCREATE TABL oops;\n",
      ),
    ],
    memory,
  )
  refused(post(b, "migrations/run", []), 500, "")
  db.has_table("one") |> should.be_true
  db.has_table("half") |> should.be_false
  json.get_arr(read(b, "migrations"), "migrations")
  |> list.map(json.get_str(_, "status", ""))
  |> should.equal(["ran", "pending"])
}

// --- Queue and cache ---

pub fn failed_jobs_test() {
  use b <- with([], fn(b) {
    memory(b)
    batteries.queue_register("st_fails", fn(_, _) { Error("no </script> é") })
    batteries.queue_register("st_works", fn(_, _) { Ok(JNull) })
  })
  // Before there was any job: there are no tables, and asking doesn't make them
  let empty = read(b, "queue")
  json.get(empty, "initialized") |> should.equal(JBool(False))
  db.has_table("_lyn_jobs") |> should.be_false
  let work = fn(fields) { post(b, "queue/work", fields) }
  json.get(work([]).1, "processed") |> should.equal(JInt(0))

  let add = fn(name) {
    db.execute(
      "INSERT INTO _lyn_jobs (queue, name, payload, status, attempts, max_attempts, available_at, created_at, priority) VALUES ('mail é', ?, '{}', 'pending', 0, 1, 0, 0, 0)",
      [JStr(name)],
    )
    |> result.map(fn(r) { r.1 })
    |> result.unwrap(0)
  }
  let #(one, two) = #(add("st_fails"), add("st_fails"))
  json.get(work([#("queue", JStr("other, "))]).1, "processed")
  |> should.equal(JInt(0))
  json.get(work([#("maxJobs", JInt(1))]).1, "processed")
  |> should.equal(JInt(1))
  json.get(work([#("queue", JStr(" mail é "))]).1, "processed")
  |> should.equal(JInt(1))
  list.each([JStr("x"), JStr("1.5"), JBool(True), JArr([])], fn(n) {
    refused(work([#("maxJobs", n)]), 422, "maxJobs")
  })
  let failed = json.get_arr(read(b, "queue"), "failed")
  list.length(failed) |> should.equal(2)
  list.each(["queue/retry", "queue/forget"], fn(a) {
    refused(post(b, a, []), 400, "Specify a failed job id or all=true")
    refused(post(b, a, [#("id", JInt(999))]), 404, "no failed job 999")
    refused(post(b, a, [#("id", JStr("1x"))]), 422, "\"id\"")
    refused(post(b, a, [#("all", JStr("yes"))]), 422, "\"all\"")
  })
  // The same twice at once: one gets it
  let twice = fn(action, id) {
    in_parallel(2, fn(_) { post(b, action, [#("id", JInt(id))]).0 })
    |> list.sort(int.compare)
    |> should.equal([200, 404])
  }
  twice("queue/retry", one)
  twice("queue/forget", two)
  json.get(work([]).1, "processed") |> should.equal(JInt(1))
  json.get(post(b, "queue/forget", [#("all", JBool(True))]).1, "removed")
  |> should.equal(JInt(1))
  json.get(post(b, "queue/retry", [#("all", JBool(True))]).1, "retried")
  |> should.equal(JInt(0))
}

pub fn the_cache_shows_keys_only_test() {
  use b <- with([], fn(_) { Nil })
  batteries.cache_put("a </b> é", JStr("private-value"), 60, [])
  batteries.cache_put("for ever", JInt(1), 0, [])
  let all = read(b, "cache")
  string.contains(json.encode(all), "private-value") |> should.be_false
  let assert [one, two] = json.get_arr(all, "entries")
  json.get(one, "key") |> should.equal(JStr("a </b> é"))
  { json.get(one, "expiresAt") != JNull } |> should.be_true
  json.get(two, "expiresAt") |> should.equal(JNull)
  let forget = fn(key) { post(b, "cache/forget", [#("key", key)]) }
  refused(forget(JNull), 422, "Missing key")
  refused(forget(JStr("")), 422, "Missing key")
  json.get(forget(JStr("not there")).1, "ok") |> should.equal(JBool(True))
  json.get(forget(JStr("a </b> é")).1, "ok") |> should.equal(JBool(True))
  list.length(json.get_arr(read(b, "cache"), "entries")) |> should.equal(1)
  json.get(post(b, "cache/flush", []).1, "ok") |> should.equal(JBool(True))
  json.get(read(b, "cache"), "entries") |> should.equal(JArr([]))
}

@external(erlang, "lyn_stand_ins", "redis_that_goes")
fn redis_that_goes() -> Int

/// A Redis server that goes away: the page says so instead of showing nothing, and
/// nothing that wasn't done counts as done.
pub fn a_cache_that_cannot_be_reached_test() {
  use b <- with([], fn(_) { Nil })
  use <- bench.after_all(batteries.cache_use_memory)
  batteries.cache_use_redis(
    "redis://:pw@127.0.0.1:" <> int.to_string(redis_that_goes()),
  )
  |> should.be_ok
  let all = read(b, "cache")
  json.get(all, "listed") |> should.equal(JBool(False))
  let why = json.get_str(all, "error", "")
  { why != "" } |> should.be_true
  string.contains(why, "pw@") |> should.be_false
  refused(post(b, "cache/flush", []), 500, why)
  refused(post(b, "cache/forget", [#("key", JStr("a"))]), 500, why)
}

/// A database that can't be read isn't one without accounts.
pub fn accounts_that_cannot_be_read_test() {
  use b <- with([], fn(b) {
    ffi.write_file_utf8(b.dir <> "/app.db", string.repeat("no database ", 100))
    |> should.be_ok
    db.set_default("sqlite:" <> b.dir <> "/app.db")
  })
  let says = "file is not a database"
  refused(bench.studio(b, "impersonation", JNull), 500, says)
  let start = fn(field, value) {
    post(b, "impersonation/start", [#(field, JStr(value))])
  }
  refused(start("id", "1"), 500, says)
  refused(start("email", "ada@example.com"), 500, says)
  auth.accounts(5) |> should.equal([])
  auth.find_account("1", "") |> should.equal(Error(Nil))
  // The app's own list needs no table
  auth.use_accounts(fn(_) { [JObj([#("id", JInt(1))])] })
  let people = json.get_arr(read(b, "impersonation"), "accounts")
  list.length(people) |> should.equal(1)
  start("id", "1").0 |> should.equal(200)
  start("id", "2").0 |> should.equal(404)
}

// --- Schedule, diagnostics ---

pub fn the_schedule_is_listed_test() {
  use b <- with([], fn(_) { Nil })
  batteries.schedule_call("clean", "0 3 * * *", "Cleans", fn() { Nil })
  let tasks = json.get_arr(read(b, "schedule"), "tasks")
  batteries.schedule_reset()
  list.map(tasks, json.get_str(_, "expression", ""))
  |> should.equal(["0 3 * * *"])
}

/// What is wrong in lyn.json and in the code, each with its place.
pub fn diagnostics_have_places_test() {
  use b <- with([], fn(_) { Nil })
  let problems = fn() { json.get_arr(read(b, "diagnostics"), "problems") }
  problems() |> should.equal([])
  bench.write(b.dir, [
    #("lyn.json", "{\"admin\": 5"),
    #(
      "ui/pages/bad.lyngl",
      "module app/pages\n\npub fn Bad() {\n  return <p>{gone}</p>\n}\n",
    ),
  ])
  let found = problems()
  list.map(found, fn(p) { #(json.get(p, "file"), json.get(p, "line")) })
  |> should.equal([
    #(JStr("lyn.json"), JInt(0)),
    #(JStr("ui/pages/bad.lyngl"), JInt(4)),
  ])
}

pub fn the_account_that_is_tried_is_the_apps_user_test() {
  use b <- with([], fn(b) {
    memory(b)
    sql("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT)")
    sql("INSERT INTO users VALUES (4, 'Al', 'al@example.com')")
    app.add_endpoint(b.app, "GET", "/me", "me", rpc.empty_attrs(), [], fn(_, _) {
      http.response_text(json.get_str(auth.user(), "name", "nobody"), 200)
    })
  })
  let me = fn() { testing.body_str(testing.get(b.tc, "/me")) }
  me() |> should.equal("nobody")
  post(b, "impersonation/start", [#("id", JInt(4))]).0 |> should.equal(200)
  me() |> should.equal("Al")
  // Somebody else's visit isn't changed by it
  testing.body_str(testing.get(testing.client(b.app), "/me"))
  |> should.equal("nobody")
  // Deleted meanwhile
  sql("DELETE FROM users")
  me() |> should.equal("nobody")
}
