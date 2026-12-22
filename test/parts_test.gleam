//// Parts that Studio and the console show and use: other services, a cache in Redis, the
//// app's own accounts, the database that .env names, what an annotation says, and the
//// arguments of a server function.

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
import lyn/http
import lyn/json.{type JVal, JArr, JBool, JFloat, JInt, JNull, JObj, JStr}
import lyn/lang
import lyn/project
import lyn/rpc
import lyn/server
import lyn/service.{Service}
import lyn/testing

@external(erlang, "lyn_stand_ins", "redis")
fn redis_server() -> Int

fn with(
  files: List(#(String, String)),
  prepare: fn(Bench) -> Nil,
  test_it: fn(Bench) -> Nil,
) -> Nil {
  use b <- bench.with("parts é", files, fn(b) {
    app.enable_studio(b.app) |> should.be_ok
    prepare(b)
  })
  test_it(b)
}

// --- Other services ---

/// A function of another service: asked over HTTP, signed when there is a key, and each
/// thing that can go wrong is an error with the service's name.
pub fn calling_another_service_test() {
  use _ <- with([], fn(_) { Nil })
  let answer = fn(req: http.Request) {
    let body = result.unwrap(bit_array.to_string(req.body), "")
    let assert Ok(asked) = json.parse(body)
    let signed =
      batteries.mesh_verify_request(req.headers, "POST", "/_lyn/rpc", body)
    case json.get_str(asked, "fn", "") {
      "pay_echo" ->
        http.response_json(
          JObj([
            #("ok", JBool(True)),
            #(
              "result",
              JArr([
                json.get(asked, "args"),
                JStr(result.unwrap(signed, "not signed")),
                JStr(http.header(req, "x-lyn-rpc", "")),
              ]),
            ),
          ]),
          200,
        )
      "pay_no" ->
        http.response_json(JObj([#("error", JStr("too little é"))]), 422)
      _ -> http.response_text("<h1>oops</h1>", 502)
    }
  }
  let assert Ok(handle) = server.start("127.0.0.1", 0, answer)
  let at = "http://127.0.0.1:" <> int.to_string(handle.port)
  use <- bench.after_all(fn() {
    server.stop(handle)
    batteries.mesh_reset()
  })
  service.register("pay", at <> "/_lyn/rpc", ["pay_"])
  let args = [JStr("é"), JInt(2)]
  service.call("pay_echo", args)
  |> should.equal(Ok(JArr([JArr(args), JStr("not signed"), JStr("1")])))
  service.call("pay_no", [])
  |> should.equal(Error("pay: too little é"))
  service.call("pay_other", [])
  |> should.equal(Error("pay answered with status 502"))
  service.call("ship_it", [])
  |> should.equal(Error("No service has the function ship_it"))

  batteries.mesh_configure_hmac(string.repeat("k", 40)) |> should.be_ok
  let signer = fn() {
    let assert Ok(JArr([_, JStr(who), _])) = service.call("pay_echo", [])
    who
  }
  signer() |> should.equal("app")
  env.set_var("LYN_SERVICE_NAME", "shop")
  signer() |> should.equal("shop")
  env.unset_var("LYN_SERVICE_NAME")
  service.register_with(Service("pay", at <> "/_lyn/rpc", ["pay_"], 5, 0, False))
  signer() |> should.equal("not signed")

  // Nobody there: tried again, then an error
  service.register_with(Service(
    "gone",
    "http://127.0.0.1:1",
    ["gone_"],
    2,
    2,
    True,
  ))
  let assert Error(why) = service.call("gone_x", [])
  bench.contains(why, "gone can't be reached: ")
}

pub fn the_name_of_this_service_test() {
  service.own_name("") |> should.equal("app")
  service.own_name("Shop") |> should.equal("Shop")
}

// --- The cache in Redis ---

pub fn studio_and_a_cache_in_redis_test() {
  use b <- with([], fn(_) { Nil })
  let url = "redis://:pw@127.0.0.1:" <> int.to_string(redis_server()) <> "/0"
  batteries.cache_use_redis(url) |> should.be_ok
  use <- bench.after_all(batteries.cache_use_memory)
  list.each([1, 2, 3, 4, 5], fn(n) {
    batteries.cache_put("k" <> int.to_string(n), JStr("private"), n * 60, [])
  })
  batteries.cache_put("stays é", JStr("private"), 0, [])
  let cache = fn() { bench.studio(b, "cache", JNull).1 }
  let all = cache()
  json.get(all, "store") |> should.equal(JStr("redis"))
  json.get(all, "listed") |> should.equal(JBool(True))
  string.contains(json.encode(all), "private") |> should.be_false
  let entries = json.get_arr(all, "entries")
  list.map(entries, json.get_str(_, "key", ""))
  |> should.equal(["k1", "k2", "k3", "k4", "k5", "stays é"])
  let assert [first, ..] = entries
  json.get(first, "bytes") |> should.equal(JInt(9))
  let left = json.get_int(first, "expiresAt", 0) - ffi.now_sec()
  { left > 50 && left <= 61 } |> should.be_true
  let assert Ok(last) = list.last(entries)
  json.get(last, "expiresAt") |> should.equal(JNull)
  // No more than asked for
  batteries.cache_entries(3) |> result.map(list.length) |> should.equal(Ok(3))
  bench.studio(b, "cache/forget", JObj([#("key", JStr("k1"))])).0
  |> should.equal(200)
  list.length(json.get_arr(cache(), "entries")) |> should.equal(5)
  bench.studio(b, "cache/flush", JObj([])).0 |> should.equal(200)
  json.get(cache(), "entries") |> should.equal(JArr([]))
  json.get(bench.studio(b, "cache/flush", JObj([])).1, "ok")
  |> should.equal(JBool(True))
}

// --- Accounts ---

/// An app without a `users` table says itself who there is.
pub fn accounts_of_the_app_test() {
  use b <- with([], fn(_) { Nil })
  let people = [
    JObj([
      #("id", JStr("a-1")),
      #("email", JStr("Zoe@example.com")),
      #("api_token", JStr("s3cret")),
    ]),
    JObj([#("id", JInt(7)), #("name", JStr("Al"))]),
    JStr("not an account"),
  ]
  let check = fn() {
    let answer = bench.studio(b, "impersonation", JNull).1
    list.length(json.get_arr(answer, "accounts")) |> should.equal(2)
    string.contains(json.encode(answer), "s3cret") |> should.be_false
    let start = fn(key, v) {
      bench.studio(b, "impersonation/start", JObj([#(key, v)])).0
    }
    start("id", JInt(7)) |> should.equal(200)
    start("email", JStr("zoe@example.com")) |> should.equal(200)
    start("id", JStr("a-2")) |> should.equal(404)
  }
  auth.suggest_accounts(fn(_) { people })
  check()
  auth.use_accounts(fn(_) { people })
  check()
  // The app's own list comes before the table
  db.connect("sqlite::memory:") |> should.be_ok
  db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT)", [])
  |> should.be_ok
  check()
}

// --- The database that .env names ---

pub fn the_database_of_the_settings_test() {
  let started = fn(dsn) {
    bench.clean()
    let dir = bench.folder("dsn", [#(".env", "DB_DSN=" <> dsn <> "\n")])
    let done = app.boot(app.create(dir))
    let made = case done {
      Ok(_) -> {
        db.execute("CREATE TABLE t (a)", []) |> should.be_ok
        ffi.file_exists(dir <> "/data/own.sqlite")
      }
      Error(_) -> False
    }
    bench.clean()
    ffi.rm_rf(dir)
    #(result.unwrap_error(done, ""), made)
  }
  started("sqlite:data/own.sqlite") |> should.equal(#("", True))
  started("data/own.sqlite") |> should.equal(#("", True))
  started(":memory:") |> should.equal(#("", False))
  started("sqlite::memory:") |> should.equal(#("", False))
  // One that this port has no driver for: the app doesn't start on an empty file instead
  let #(why, _) = started("mysql://root:pw@db/shop")
  bench.contains(why, "has no driver for")
  string.contains(why, "pw") |> should.be_false
}

// --- What an annotation says ---

pub fn values_of_an_annotation_test() {
  lang.arguments(
    "\"Users, é\", -2, type: \"table\", order: -1.5, columns: [\"a\", 'b'], open: true, more: {a: 1}",
  )
  |> should.equal(
    Ok(
      #([JStr("Users, é"), JInt(-2)], [
        #("type", JStr("table")),
        #("order", JFloat(-1.5)),
        #("columns", JArr([JStr("a"), JStr("b")])),
        #("open", JBool(True)),
        #("more", JObj([#("a", JInt(1))])),
      ]),
    ),
  )
  lang.arguments("") |> should.equal(Ok(#([], [])))
  let wrong = fn(text, says) {
    let assert Error(why) = lang.arguments(text)
    bench.contains(why, says)
  }
  wrong("a: 1, a: 2", "`a` is there twice")
  wrong("a: 1, 2", "a value without a name comes first")
  wrong("1 2", "expected `,`, found ")
  wrong("secret()", "only constants can stand here")
  wrong("name", "`name`: write texts in quotes")
  wrong("{...x}", "only constants can stand here")
  wrong("1 + 2", "only constants can stand here")
  wrong("(", "")
}

// --- The arguments of a server function ---

const own_page = [
  #("content-type", "application/json"),
  #("x-lyn-rpc", "1"),
  #("sec-fetch-site", "same-origin"),
]

pub fn arguments_by_place_and_by_name_test() {
  use b <- with([], fn(_) {
    let param = fn(name, type_name, optional, default) {
      rpc.ParamSpec(name, type_name, optional, default)
    }
    rpc.register(
      rpc.RpcSpec(
        name: "parts_join",
        params: [
          param("name", "string", False, JNull),
          param("n", "int", True, JInt(3)),
        ],
        attrs: rpc.empty_attrs(),
        source_file: "src/x.gleam",
        handler: fn(args, _) { Ok(JArr(args)) },
      ),
    )
    rpc.expose("parts_join")
  })
  let send = fn(fields) {
    let res =
      testing.request(
        b.tc,
        "POST",
        "/_lyn/rpc",
        own_page,
        bit_array.from_string(json.encode(JObj(fields))),
      )
    let answer = testing.body_json(res)
    #(res.status, case res.status {
      200 -> json.get(answer, "result")
      _ -> json.get(answer, "field")
    })
  }
  let named = #("fn", JStr("parts_join"))
  let call = fn(args) { send([named, ..args]) }
  let args = fn(v: JVal) { [#("args", v)] }
  let ok = #(200, JArr([JStr("é"), JInt(3)]))
  call(args(JArr([JStr("é")]))) |> should.equal(ok)
  call(args(JArr([JStr("é"), JNull]))) |> should.equal(ok)
  call(args(JObj([#("name", JStr("é"))]))) |> should.equal(ok)
  call(args(JObj([#("n", JInt(1)), #("name", JStr("é"))])))
  |> should.equal(#(200, JArr([JStr("é"), JInt(1)])))
  call(args(JObj([#("nom", JStr("é"))]))).0 |> should.equal(400)
  call(args(JObj([]))).0 |> should.equal(400)
  call([]).0 |> should.equal(400)
  call(args(JStr("é"))).0 |> should.equal(400)
  call(args(JArr([JStr("é"), JStr("1")]))).0 |> should.equal(400)
  call(args(JArr([JStr("a"), JInt(1), JInt(2)]))).0 |> should.equal(400)

  // Several at once: each has its own answer
  let each =
    list.map([JStr("é"), JNull, JArr([JStr("é")])], fn(v) {
      JObj([named, #("args", v)])
    })
  let answers = send_batch(b, each)
  list.map(answers, json.get(_, "ok"))
  |> should.equal([JBool(False), JBool(False), JBool(True)])
}

fn send_batch(b: Bench, calls: List(JVal)) -> List(JVal) {
  testing.request(
    b.tc,
    "POST",
    "/_lyn/rpc",
    own_page,
    bit_array.from_string(json.encode(JObj([#("batch", JArr(calls))]))),
  )
  |> testing.body_json
  |> json.get_arr("results")
}

// --- The app's Gleam code ---

/// What stops an app's bootstrap is said, and the server doesn't start on half an app.
pub fn a_bootstrap_that_does_not_work_test() {
  let started = fn(files) {
    bench.clean()
    let dir = bench.folder("bootstrap", files)
    let done = app.boot(app.create(dir))
    bench.clean()
    ffi.rm_rf(dir)
    result.unwrap_error(done, "it started")
  }
  started([#("lyn.json", "{\"bootstrap\": \"src/gone.gleam\"}")])
  |> should.equal("lyn.json's bootstrap doesn't exist: src/gone.gleam")
  let lyn = #("lyn.json", "{\"bootstrap\": \"src/parts_boot.gleam\"}")
  started([lyn, #("src/parts_boot.gleam", "pub fn boot() { Nil }\n")])
  |> bench.contains("isn't compiled: the project needs a gleam.toml")
  let toml = #("gleam.toml", "name = \"parts\"\nversion = \"1.0.0\"\n")
  let broken =
    started([lyn, toml, #("src/parts_boot.gleam", "pub fn boot( {\n")])
  bench.contains(broken, "The app's Gleam code doesn't build:")
  started([lyn, toml, #("src/parts_boot.gleam", "pub fn other() { 1 }\n")])
  |> bench.contains("needs `pub fn boot(app_id: String, project_dir: String)")
  started([
    lyn,
    toml,
    #(
      "src/parts_boot.gleam",
      "pub fn boot(_app: String, _dir: String) -> Nil {\n  panic as \"no é\"\n}\n",
    ),
  ])
  |> bench.contains(
    "The app's boot function stopped: no é (parts_boot, line 2)",
  )
}

pub fn facts_of_a_project_that_does_not_compile_test() {
  use b <- with([], fn(_) { Nil })
  bench.write(b.dir, [#("ui/pages/x.lyngl", "pub fn X( {\n")])
  project.facts(b.dir).components |> should.equal(0)
  json.get(bench.studio(b, "overview", JNull).1, "filesCount")
  |> fn(n) { list.contains([JInt(0), JInt(1)], n) }
  |> should.be_true
}
