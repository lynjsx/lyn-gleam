//// Studio's Profiler (`lyn/profiler`) keeps what a request was, and none of its secrets
//// (`lyn/redact`): whatever the body, the answer or the statement looks like.

import bench.{type Bench}
import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import lyn/app
import lyn/db
import lyn/env
import lyn/ffi
import lyn/http
import lyn/json.{type JVal, JArr, JBool, JFloat, JInt, JNull, JObj, JStr}
import lyn/profiler
import lyn/redact
import lyn/rpc.{ParamSpec, RpcSpec}
import lyn/testing

const mask = redact.mask

/// A secret with characters that a URL, JSON and a page write in other ways
const secret = "hünter 2&\"<x>"

fn with_app(test_it: fn(Bench) -> Nil) -> Nil {
  use b <- bench.with("profiler", [], fn(b) {
    app.enable_studio(b.app) |> should.be_ok
    let on = fn(method, path, handler) {
      app.add_endpoint(
        b.app,
        method,
        path,
        "handler",
        rpc.empty_attrs(),
        [],
        handler,
      )
    }
    on("POST", "/echo", fn(req, _) {
      http.response_text(http.body_text(req), 200)
    })
    on("GET", "/echo", fn(req, _) {
      http.response_text("you said " <> http.query_param(req, "token", ""), 200)
      |> http.set_header("Location", req.raw_target)
      |> http.set_header("X-Api-Key", "abcdef")
    })
    on("GET", "/reset/{token}", fn(_, _) { http.response_text("ok", 200) })
    on("GET", "/boom", fn(req, _) {
      let assert Ok(_) =
        db.query("SELECT ? AS a", [JStr(http.query_param(req, "password", ""))])
      panic as { "no such user: " <> http.query_param(req, "password", "") }
    })
  })
  test_it(b)
}

fn send(b: Bench, headers: List(#(String, String)), body: BitArray) -> JVal {
  let _ = testing.request(b.tc, "POST", "/echo", headers, body)
  last(b)
}

fn last(b: Bench) -> JVal {
  let assert [entry, ..] = profiler.entries(app.profiler_id(b.app))
  entry
}

fn get(v: JVal, path: String) -> JVal {
  list.fold(string.split(path, "."), v, json.get)
}

/// Nothing of it, in none of its forms.
fn is_silent(entry: JVal, about: String) -> Nil {
  let text = json.encode(entry)
  list.each(redact_forms(about), fn(form) {
    case string.contains(text, form) {
      True -> panic as { "\"" <> form <> "\" is in: " <> text }
      False -> Nil
    }
  })
}

fn redact_forms(s: String) -> List(String) {
  let quoted = json.encode(JStr(s))
  [s, string.slice(quoted, 1, string.length(quoted) - 2)]
}

pub fn a_body_of_every_kind_test() {
  use b <- with_app
  let is_json = [#("content-type", "application/json")]
  let form = [#("content-type", "application/x-www-form-urlencoded")]
  let bin = ffi.bin_from_utf8
  // JSON: by the names, however deep, and wherever the value is said again
  let e =
    send(
      b,
      is_json,
      bin(
        json.encode(
          JObj([
            #("user", JObj([#("newPassword", JStr(secret))])),
            #("again", JStr("it is " <> secret)),
            #("api_key", JInt(123_456)),
            #("pin", JInt(123_456)),
            #("tokens", JArr([JStr("aaaaa"), JFloat(12.25)])),
            #("n", JInt(9_007_199_254_740_993)),
            #("ok", JBool(True)),
          ]),
        ),
      ),
    )
  is_silent(e, secret)
  json.encode(get(e, "params.body"))
  |> should.equal(
    "{\"user\":{\"newPassword\":\""
    <> mask
    <> "\"},\"again\":\"it is "
    <> mask
    <> "\",\"api_key\":\""
    <> mask
    <> "\",\"pin\":\""
    <> mask
    <> "\",\"tokens\":\""
    <> mask
    <> "\",\"n\":\"9007199254740993\",\"ok\":true}",
  )
  // (its answer was the same text)
  is_silent(get(e, "response"), "123456")
  get(e, "route.kind") |> should.equal(JStr("endpoint"))

  // JSON that is cut off: in a value, before it, in a list
  list.each(
    [
      "{\"name\": \"a\", \"password\": \"" <> "hunter-two",
      "{\"password\": \"hunter-two\", \"name\": ",
      "{\"tokens\": [\"hunter-two\", \"b",
      "{\"fn\": \"x\", \"args\": [\"hunter-two\"",
      "{\"pass\\u0077ord\": 1, \"secret\": hunter-two",
    ],
    fn(text) {
      let e = send(b, is_json, bin(text))
      is_silent(e, "hunter-two")
      let assert JStr(shown) = get(e, "params.body")
      bench.contains(shown, mask)
    },
  )
  // A form, and one that says it is JSON
  list.each([form, is_json], fn(headers) {
    let e = send(b, headers, bin("name=a&pass%77ord=hunter-two&x=1"))
    is_silent(e, "hunter-two")
  })
  // Fields and files of a multipart body, also without the right boundary
  let part = fn(boundary) {
    send(
      b,
      [#("content-type", "multipart/form-data; boundary=" <> boundary)],
      bin(
        "--x\r\nContent-Disposition: form-data; name=\"password\"\r\n\r\nhunter-two\r\n--x\r\nContent-Disposition: form-data; name=\"file\"; filename=\"é.txt\"\r\n\r\nabc\r\n--x--\r\n",
      ),
    )
  }
  let e = part("x")
  is_silent(e, "hunter-two")
  get(e, "params.body.file") |> should.equal(JStr("é.txt (3 bytes)"))
  is_silent(part("other"), "hunter-two")
  // Bytes, a very long text, nothing
  get(send(b, [], <<0xFF, 0xFE, 0>>), "params.body")
  |> should.equal(JStr("(3 bytes)"))
  let assert JStr(long) =
    get(send(b, [], bin(string.repeat("é", 5000))), "params.body")
  bench.contains(long, "… (truncated)")
  { string.length(long) < 2100 } |> should.be_true
  get(send(b, [], <<>>), "params.body") |> should.equal(JNull)
  // A secret where the text is cut
  let e = send(b, [], bin(string.repeat("a", 4090) <> " password=hunter-two"))
  is_silent(e, "hunt")
}

pub fn an_answer_a_url_and_headers_test() {
  use b <- with_app
  let _ =
    testing.get_headers(b.tc, "/echo?a=1&token=hunter-two&b=%22", [
      #("referer", "https://x.example/?reset_token=other-secret"),
      #("cookie", "a=cookie-secret"),
      #("x-api-key", "key-secret"),
      #("authorization", "Bearer bearer-secret"),
      #("x-note", "it is hunter-two"),
    ])
  let e = last(b)
  list.each(
    [
      "hunter-two", "other-secret", "cookie-secret", "key-secret",
      "bearer-secret", "abcdef",
    ],
    is_silent(e, _),
  )
  get(e, "params.query.a") |> should.equal(JStr("1"))
  bench.contains(json.get_str(e, "uri", ""), "/echo?a=1&token=" <> mask)
  // In the address itself
  let _ = testing.get(b.tc, "/reset/hunter-two")
  let e = last(b)
  is_silent(e, "hunter-two")
  get(e, "route.pattern") |> should.equal(JStr("/reset/{token}"))
}

pub fn an_error_and_its_sql_test() {
  use b <- with_app
  db.connect("sqlite::memory:") |> should.be_ok
  bench.is(testing.get(b.tc, "/boom?password=hunter-two"), 500)
  let e = last(b)
  is_silent(e, "hunter-two")
  bench.contains(json.get_str(e, "error", ""), "no such user: " <> mask)
  let assert [q] = json.get_arr(e, "queries")
  #(json.get(q, "sql"), json.get(q, "bindings"), json.get(q, "rows"))
  |> should.equal(#(JStr("SELECT ? AS a"), JArr([JStr(mask)]), JInt(1)))
}

/// Arguments go by position: the function's own parameters name them.
pub fn a_call_of_a_server_function_test() {
  use b <- with_app
  let param = fn(name) { ParamSpec(name, "", False, JNull) }
  rpc.register(
    RpcSpec(
      "sign_in",
      [param("name"), param("password")],
      rpc.empty_attrs(),
      "",
      fn(_, _) { Ok(JNull) },
    ),
  )
  rpc.register(
    RpcSpec("rest", [param("tokens")], rpc.empty_attrs(), "", fn(_, _) {
      Ok(JNull)
    }),
  )
  rpc.expose("sign_in")
  rpc.expose("rest")
  let call = fn(name, args) {
    let _ = testing.rpc(b.tc, name, args)
    json.encode(get(last(b), "params.rpc.args"))
  }
  let quoted = "\"" <> mask <> "\""
  let hunter = JStr("hunter-two")
  call("sign_in", [JStr("ada"), hunter])
  |> should.equal("[\"ada\"," <> quoted <> "]")
  // One more than it has: as its last one
  call("rest", [hunter, hunter])
  |> should.equal("[" <> quoted <> "," <> quoted <> "]")
  // Of a function that isn't there no text is kept
  call("unknown", [JInt(5), hunter]) |> should.equal("[5," <> quoted <> "]")
  // Several at once
  let _ =
    testing.rpc_batch(b.tc, [
      #("sign_in", [JStr("ada"), hunter]),
      #("rest", [JStr("other-secret")]),
    ])
  let e = last(b)
  is_silent(e, "hunter-two")
  is_silent(e, "other-secret")
  list.length(json.get_arr(get(e, "params.rpc"), "batch")) |> should.equal(2)
  get(e, "response.status") |> should.equal(JInt(200))
  // The same without "batch", which is refused
  let e =
    send(b, [#("content-type", "application/json")], <<
      "[{\"fn\": \"sign_in\", \"args\": [\"ada\", \"hunter-two\"]}, 5, null]":utf8,
    >>)
  is_silent(e, "hunter-two")
}

pub fn the_values_of_a_statement_test() {
  let shown = fn(sql, values) {
    redact.bindings(sql, values, ["known-secret"])
    |> json.as_list
    |> list.map(fn(v) { v == JStr(mask) })
  }
  let a = JStr("a")
  let two = [a, a]
  list.each(
    [
      #("SELECT * FROM t WHERE name = ? AND password = ?", two, [False, True]),
      #("UPDATE t SET password=?, name=? WHERE id=?", [a, a, a], [
        True,
        False,
        False,
      ]),
      #("SELECT * FROM t WHERE \"api_key\" IN (?, ?)", two, [True, True]),
      #("SELECT * FROM t WHERE token LIKE lower(?) OR n > ?", two, [True, False]),
      // INSERT: the place in the row, which a value in the statement takes up too
      #("INSERT INTO t (id, password, name) VALUES (1, ?, ?)", two, [
        True,
        False,
      ]),
      #("INSERT INTO t (id, name, password) VALUES (1, ?, ?)", two, [
        False,
        True,
      ]),
      #(
        "INSERT INTO t (name, password) VALUES (lower(?), ?), ('a, b', ?)",
        [a, a, a],
        [False, True, True],
      ),
      #(
        "INSERT OR IGNORE INTO \"t\" (\"name\", [token]) VALUES (?, ?) ON CONFLICT (name) DO UPDATE SET name = ?",
        [a, a, a],
        [False, True, False],
      ),
      #("REPLACE INTO t(token) VALUES(?)", [a], [True]),
      // Numbered placeholders, and question marks that are none
      #("SELECT * FROM t WHERE token = ?2 AND name = ?1", two, [False, True]),
      #("SELECT '?' -- ?\n, \"x\" /* ? */ FROM t WHERE password = ?", [a], [
        True,
      ]),
      // A password's hash, a secret of the request, wherever they go
      #(
        "SELECT ?, ?, ?",
        [
          JStr("$2y$10$abcdefghij"),
          JStr("known-secret"),
          JStr("pbkdf2_sha256$1$a$b"),
        ],
        [True, True, True],
      ),
      #("SELECT 1", [], []),
    ],
    fn(c) { #(c.0, shown(c.0, c.1)) |> should.equal(#(c.0, c.2)) },
  )
  let assert JArr(many) = redact.bindings("SELECT 1", list.repeat(a, 150), [])
  list.length(many) |> should.equal(101)
}

/// Without a list of columns the values go to the table's own, in its order.
pub fn an_insert_without_its_columns_test() {
  use b <- with_app
  db.connect("sqlite::memory:") |> should.be_ok
  db.execute(
    "CREATE TABLE \"my users\" (id INTEGER, name TEXT, password TEXT)",
    [],
  )
  |> should.be_ok
  let _ = b
  let shown = fn(sql) {
    redact.bindings(sql, [JStr("a"), JStr("b")], []) |> json.encode
  }
  let second = "[\"a\",\"" <> mask <> "\"]"
  db.execute("CREATE TABLE u (id INTEGER, name TEXT, password TEXT)", [])
  |> should.be_ok
  shown("INSERT INTO u VALUES (1, ?, ?)") |> should.equal(second)
  shown("insert into main.\"u\" values (1, ?, ?)") |> should.equal(second)
  // (a table that isn't there)
  shown("INSERT INTO gone VALUES (1, ?, ?)") |> should.equal("[\"a\",\"b\"]")
}

pub fn large_and_deep_values_test() {
  let deep = list.fold(upto(10), JStr("x"), fn(v, _) { JObj([#("a", v)]) })
  bench.contains(json.encode(redact.value(deep, [])), "\"…\"")
  let wide = JObj(list.map(upto(150), fn(n) { #(int.to_string(n), JInt(n)) }))
  bench.contains(json.encode(redact.value(wide, [])), "\"…\":\"(50 more)\"")
  let long = JArr(list.repeat(JInt(1), 101))
  bench.contains(json.encode(redact.value(long, [])), "\"(1 more)\"")
  let assert JStr(text) = redact.value(JStr(string.repeat("é", 2000)), [])
  string.ends_with(text, "…") |> should.be_true
  // Short secrets are in every text: only their own place is masked
  redact.text("a pin 123 and pin=123", ["123"])
  |> should.equal("a pin 123 and pin=123")
  redact.secrets("pin_token", JInt(12)) |> should.equal([])
  redact.secrets("token", JArr([JInt(12_345), JStr("")]))
  |> should.equal(["12345"])
}

fn upto(n: Int) -> List(Int) {
  case n {
    0 -> []
    _ -> list.append(upto(n - 1), [n])
  }
}

pub fn a_page_and_what_is_no_secret_test() {
  let text = redact.text(_, [])
  text("<input name=\"csrf_token\" type=\"hidden\" value=\"hunter-two\">")
  |> should.equal(
    "<input name=\"csrf_token\" type=\"hidden\" value=\"" <> mask <> "\">",
  )
  text("<meta name=\"csrf-token\" content=\"hunter-two\">")
  |> should.equal("<meta name=\"csrf-token\" content=\"" <> mask <> "\">")
  text("jwt eyJhbGciOi.eyJzdWIi.abc-def end")
  |> should.equal("jwt " <> mask <> " end")
  list.each(
    ["<p class=\"password\">x</p>", "a=1&b=2", "{\"name\": \"token\"}", "é 😀 ?"],
    fn(s) { text(s) |> should.equal(s) },
  )
  list.map(
    [
      "userSSN",
      "SSN",
      "user_ssn",
      "userSsn",
      "className",
      "lesson",
      "Pass-Word",
      "pwd",
    ],
    redact.is_sensitive,
  )
  |> should.equal([True, True, True, True, False, False, True, True])
}

/// The newest 80, and nothing in production.
pub fn how_much_is_kept_test() {
  use b <- with_app
  list.each(upto(90), fn(n) {
    testing.get(b.tc, "/echo?n=" <> int.to_string(n))
  })
  let kept = profiler.entries(app.profiler_id(b.app))
  list.length(kept) |> should.equal(80)
  get(last(b), "params.query.n") |> should.equal(JStr("90"))
  profiler.clear(app.profiler_id(b.app))
  profiler.entries(app.profiler_id(b.app)) |> should.equal([])
  profiler.last_compile("no such app") |> should.equal(JNull)
  env.set_var("APP_ENV", "production")
  let _ = testing.get(b.tc, "/echo")
  profiler.entries(app.profiler_id(b.app)) |> should.equal([])
}
