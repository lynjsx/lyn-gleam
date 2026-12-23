//// Values, texts and addresses: what the app's own code gets from `lyn/json`, `lyn/html`,
//// `lyn/http`, `lyn/middleware` and the short ways to write SQL in `lyn/db`.

import bench
import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import lyn/app
import lyn/batteries
import lyn/crypto
import lyn/db.{ModelSpec}
import lyn/ffi
import lyn/html
import lyn/http.{type Request, type Response, Request}
import lyn/json.{JArr, JBool, JFloat, JInt, JNull, JObj, JStr}
import lyn/middleware.{CorsConfig}
import lyn/routing
import lyn/rpc
import lyn/runtime
import lyn/testing

fn same(cases: List(#(a, b, b))) -> Nil {
  list.each(cases, fn(c) { #(c.0, c.1) |> should.equal(#(c.0, c.2)) })
}

// --- lyn/json ---

pub fn a_value_as_another_kind_test() {
  let v =
    JObj([
      #("f", JFloat(2.5)),
      #("t", JBool(True)),
      #("n", JBool(False)),
      #("i", JInt(3)),
      #("s", JStr(" 4 ")),
      #("d", JStr("4.5")),
      #("x", JStr("x")),
      #("a", JArr([])),
    ])
  let str = fn(k) { json.get_str(v, k, "-") }
  same([
    #("f", str("f"), "2.5"),
    #("t", str("t"), "true"),
    #("n", str("n"), "false"),
    #("none", str("none"), "-"),
  ])
  let int = fn(k) { json.get_int(v, k, -1) }
  same([
    #("f", int("f"), 2),
    #("t", int("t"), 1),
    #("n", int("n"), 0),
    #("s", int("s"), 4),
    #("x", int("x"), -1),
    #("a", int("a"), -1),
  ])
  let float = fn(k) { json.get_float(v, k, -1.0) }
  same([
    #("i", float("i"), 3.0),
    #("s", float("s"), 4.0),
    #("d", float("d"), 4.5),
    #("x", float("x"), -1.0),
    #("a", float("a"), -1.0),
  ])
  let flag = fn(value, default) {
    json.get_bool(JObj([#("k", value)]), "k", default)
  }
  same([
    #("true", flag(JBool(True), False), True),
    #("1", flag(JInt(1), False), True),
    #("\"1\"", flag(JStr("1"), False), True),
    #("\"false\"", flag(JStr("false"), True), False),
    #("\"\"", flag(JStr(""), True), False),
    #("\"x\"", flag(JStr("x"), True), True),
    #("[]", flag(JArr([]), True), True),
  ])
  json.set(JNull, "k", JInt(1)) |> should.equal(JObj([#("k", JInt(1))]))
}

pub fn a_value_by_itself_test() {
  let all = [
    #(JNull, "", -1, -1.0, False, "null"),
    #(JBool(True), "true", 1, -1.0, True, "bool"),
    #(JBool(False), "false", 0, -1.0, False, "bool"),
    #(JInt(0), "0", 0, 0.0, False, "int"),
    #(JInt(7), "7", 7, 7.0, True, "int"),
    #(JFloat(1.5), "1.5", 1, 1.5, True, "float"),
    #(JStr(" 12 "), " 12 ", 12, 12.0, True, "string"),
    #(JStr("2.5"), "2.5", -1, 2.5, True, "string"),
    #(JStr("false"), "false", -1, -1.0, False, "string"),
    #(JStr("x"), "x", -1, -1.0, True, "string"),
    #(JArr([]), "[]", -1, -1.0, False, "array"),
    #(JArr([JInt(1)]), "[1]", -1, -1.0, True, "array"),
    #(JObj([#("a", JNull)]), "{\"a\":null}", -1, -1.0, True, "object"),
  ]
  list.each(all, fn(c) {
    let v = c.0
    #(
      v,
      json.as_str(v),
      json.as_int(v, -1),
      json.as_float(v, -1.0),
      json.as_bool(v),
      json.type_name(v),
    )
    |> should.equal(c)
  })
  json.as_list(JStr("no")) |> should.equal([])
}

pub fn json_as_text_and_back_test() {
  let back = fn(text) { json.parse(text) }
  same([
    #(
      "escapes",
      back("\"\\/\\b\\f\\n\\u00e9\\ud83d\\ude00\""),
      Ok(JStr(
        "/" <> ffi.codepoint_to_utf8(8) <> ffi.codepoint_to_utf8(12) <> "\né😀",
      )),
    ),
    #(
      "a pair that is none",
      back("\"\\ud800x\\ude00\""),
      Ok(JStr("\u{fffd}x\u{fffd}")),
    ),
    #(
      "numbers",
      back("[1E2, 1.5e+1, 25e-1, -0.5]"),
      Ok(
        JArr([
          JFloat(100.0),
          JFloat(15.0),
          JFloat(2.5),
          JFloat(-0.5),
        ]),
      ),
    ),
  ])
  list.each(
    [
      "\"a\nb\"", "\"\\u12\"", "\"\\u12G4\"", "\"\\x\"", "\"open", "[1",
      "{\"a\"}", "{\"a\": }", "{\"a\": 1", "{\"a\": \"", "{1: 2}", "tru", "01x",
      "-", "1.e5", "", "1 2",
    ],
    fn(text) {
      let assert Error(_) = back(text)
    },
  )
  let deep = fn(open, n) { string.repeat(open, n) }
  bench.contains(string.inspect(back(deep("[", 70))), "maxDepth")
  bench.contains(string.inspect(back(deep("{\"a\":", 70))), "maxDepth")
  let shown = fn(s) { json.encode(JStr(s)) }
  shown(ffi.codepoint_to_utf8(8) <> ffi.codepoint_to_utf8(12) <> "\t")
  |> should.equal("\"\\b\\f\\t\"")
}

// --- lyn/html ---

pub fn attributes_and_their_values_test() {
  let is = fn(name, value, shown) {
    #(name, html.attribute(name, value)) |> should.equal(#(name, shown))
  }
  is("className", JStr("a"), " class=\"a\"")
  is("htmlFor", JStr("a"), " for=\"a\"")
  // Never one that runs code or holds a page
  is("onclick", JStr("x()"), "")
  is("srcdoc", JStr("<p>"), "")
  is("value", JNull, " value=\"\"")
  is("value", JBool(False), " value=\"\"")
  is("aria-busy", JBool(True), " aria-busy=\"true\"")
  is("draggable", JBool(False), " draggable=\"false\"")
  is("title", JNull, "")
  is("data-x", JBool(False), "")
  is("download", JBool(True), " download=\"\"")
  is("hidden", JFloat(0.0), "")
  is("hidden", JFloat(0.1), " hidden")
  is("class", JArr([JStr("a"), JBool(False), JStr("b")]), " class=\"a b\"")
  is("class", JObj([#("on", JInt(1)), #("off", JInt(0))]), " class=\"on\"")
  is("class", JArr([]), "")
  is("width", JFloat(1.5), " width=\"1.5\"")
  is(
    "style",
    JObj([
      #("color", JStr("red;x:y}")),
      #("top", JNull),
      #("content", JStr("a\\;b\\")),
    ]),
    " style=\"color:red\\;x:y\\};content:a\\;b\\\\\"",
  )
  let blank = " href=\"about:blank\""
  is("href", JStr("java\nscript:alert(1)"), blank)
  is("href", JStr("data:image/png;base64,x"), blank)
  is("href", JStr("MAILTO:a@x.example"), " href=\"MAILTO:a@x.example\"")
  is("src", JStr("data:image/png;x"), " src=\"data:image/png;x\"")
  is("src", JStr("data:text/html,x"), " src=\"about:blank\"")
  is("srcset", JStr("/a.png 1x, /b.png 2x"), " srcset=\"/a.png 1x, /b.png 2x\"")
  is("srcset", JStr("/a.png, javascript:x"), " srcset=\"about:blank\"")
}

pub fn addresses_test() {
  html.canonical_path("/a/../../b/./c//d?x=../y") |> should.equal("/b/c/d")
  same([
    #("lower", html.url_decode("%c3%a9+x"), "é x"),
    #("no escape", html.url_decode("100%zz%4"), "100%zz%4"),
    #("not text", html.url_decode("%ff+a"), "%ff a"),
  ])
  html.parse_query_string("a=1&&b&c=x%3Dy=z")
  |> should.equal([#("a", "1"), #("b", ""), #("c", "x=y=z")])
  html.parse_query_string(" ") |> should.equal([])
  html.initials("  ") |> should.equal("??")
}

pub fn what_a_file_is_test() {
  let is = fn(bytes, name, kind) {
    #(name, html.sniff_mime(bytes, name)) |> should.equal(#(name, kind))
  }
  // Its first bytes count, not its name
  is(<<0xff, 0xd8, 0xff, 0>>, "a.html", "image/jpeg")
  is(<<"GIF89a":utf8>>, "b.txt", "image/gif")
  is(<<"%PDF-1.7":utf8>>, "c.js", "application/pdf")
  is(<<0x50, 0x4b, 3, 4, 0>>, "d.docx", "application/zip")
  is(<<"RIFF":utf8, 1, 2, 3, 4, "WEBP":utf8>>, "e", "image/webp")
  list.each(
    [
      #("csv", "text/csv"),
      #("JSON", "application/json"),
      #("css", "text/css"),
      #("mjs", "application/javascript"),
      #("svg", "image/svg+xml"),
      #("htm", "text/html"),
    ],
    fn(c) { is(<<"abc":utf8>>, "x." <> c.0, c.1) },
  )
  html.extension_of("/a.b/c") |> should.equal("")
}

/// The address is read as the program that opens it reads it: its host doesn't end at
/// the first `/` only.
pub fn addresses_of_our_own_network_test() {
  let ask = html.validate_outbound_url
  list.each(
    [
      "http://localhost", "http://LOCALHOST?x", "http://localhost#x",
      "http://localhost.", "http://a.localhost:80/", "http://db.internal?x",
      "http://metadata.google.internal?x", "http://db.internal./",
      "http://a@localhost/", "http://a@b@localhost/", "http://%6cocalhost/",
      "http://localhost\\@x.example", "http://127.0.0.1?x", "http://127.9.9.9",
      "http://0.0.0.0", "http://10.1.2.3", "http://172.16.0.1",
      "http://172.31.255.255#x", "http://100.64.0.1", "http://192.168.1.1",
      "http://169.254.169.254", "http://[::1]/", "http://[::]",
      "http://[fe80::1]", "http://[fd00::1]", "http://[::ffff:127.0.0.1]",
      "http://[::ffff:a00:1]", "http://[::1", "http://", "http:///x",
      "ftp://x.example", "//x.example", "javascript:x", "",
    ],
    fn(url) {
      case ask(url) {
        Error(why) -> bench.contains(why, "SSRF blocked (H-31)")
        Ok(_) -> url |> should.equal("refused")
      }
    },
  )
  list.each(
    [
      "https://93.184.216.34/a?b#c", "http://172.15.0.1/", "http://172.32.0.1",
      "http://100.63.0.1", "http://[2606:2800:220:1::1]:8080/",
    ],
    fn(url) { ask(url) |> should.equal(Ok(url)) },
  )
  // Names that begin like a network's address are names
  list.each(["fda.example", "fc.example", "10.example", "127.example"], fn(n) {
    #(n, html.is_private_ip(n)) |> should.equal(#(n, False))
  })
}

// --- lyn/http ---

pub fn a_form_with_files_test() {
  let parse = fn(kind, body) { http.parse_multipart(kind, <<body:utf8>>) }
  let boundary = "multipart/form-data; boundary=\"XX\"; charset=utf-8"
  // Lines that end in \n alone, a part without a name, one without an empty line, and a
  // text that is no UTF-8
  let assert Ok(#(fields, files)) =
    parse(
      boundary,
      "--XX\nContent-Disposition: form-data; name=\"a\"\n\none\n--XX\r\nContent-Disposition: form-data; name=\"f\"; filename=\"x.csv\"\r\nnot a header\r\n\r\n1;2\r\n--XX\r\nContent-Disposition: form-data\r\n\r\nlost\r\n--XX\r\nno end of the head--XX\r\nContent-Disposition: form-data; name=\"b\"\r\n\r\n--XX--",
    )
  fields |> should.equal([#("a", "one"), #("b", "")])
  let assert [file] = files
  #(file.field_name, file.filename, file.content_type, file.data)
  |> should.equal(#("f", "x.csv", "text/csv", <<"1;2":utf8>>))
  let assert Ok(#(fields, _)) =
    http.parse_multipart(boundary, <<
      "--XX\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n":utf8, 255,
      "\r\n--XX--":utf8,
    >>)
  fields |> should.equal([#("a", "")])
  parse("multipart/form-data", "")
  |> should.equal(Error("Missing multipart boundary"))
  parse("multipart/form-data; boundary=\"\"", "")
  |> should.equal(Error("Empty multipart boundary"))
  let many =
    string.repeat(
      "--XX\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n",
      65,
    )
  parse(boundary, many <> "--XX--")
  |> should.equal(Error("Multipart part limit (64) exceeded (H-06)"))
}

pub fn files_of_the_public_folder_test() {
  let types = [
    #("css", "text/css; charset=utf-8"),
    #("mjs", "application/javascript; charset=utf-8"),
    #("svg", "image/svg+xml"),
    #("png", "image/png"),
    #("jpeg", "image/jpeg"),
    #("gif", "image/gif"),
    #("webp", "image/webp"),
    #("ico", "image/x-icon"),
    #("json", "application/json; charset=utf-8"),
    #("html", "text/html; charset=utf-8"),
    #("woff2", "font/woff2"),
    #("exe", "application/octet-stream"),
  ]
  let dir =
    bench.folder("public", [
      #(".env", "s3cret"),
      #("in/.git/config", "s3cret"),
      ..list.map(types, fn(t) { #("a b." <> t.0, "body") })
    ])
  use <- bench.after_all(fn() { ffi.rm_rf(dir) })
  let get = fn(path, head) { http.serve_static_file(path, dir, head) }
  list.each(types, fn(t) {
    let assert Ok(res) = get("/a%20b." <> t.0, False)
    #(http.response_header(res, "content-type"), res.body)
    |> should.equal(#(t.1, <<"body":utf8>>))
  })
  let assert Ok(res) = get("/a%20b.css", True)
  res.body |> should.equal(<<>>)
  list.each(
    [
      "/", "/in", "/.env", "/in/.git/config", "/../public/a%20b.css",
      "/%2e%2e/x", "/a%5cb", "/a%00.css", "/a%0d.css", "/none.css",
    ],
    fn(path) { get(path, False) |> should.equal(Error(Nil)) },
  )
  http.serve_static_file("/a b.css", "", False) |> should.equal(Error(Nil))
}

pub fn a_request_as_text_test() {
  let parse = fn(text) { http.parse_raw_http(<<text:utf8>>, "127.0.0.1") }
  list.each(
    [
      "", "GET / HTTP/1.1", "GET /\r\n\r\n", "get / HTTP/1.1\r\n\r\n",
      "GET / HTTP/1.1\r\nno colon\r\n\r\n",
      "GET / HTTP/1.1\r\n folded: x\r\n\r\n",
    ],
    fn(text) {
      let assert Error(_) = parse(text)
    },
  )
  let assert Ok(req) =
    parse(
      "POST /a?b=1 HTTP/1.1\r\nHost: x.example\r\nCookie: a=1; junk; b = 2\r\nAccept: Application/JSON\r\n\r\nbody",
    )
  #(req.method, req.path, req.body, http.expects_json(req))
  |> should.equal(#("POST", "/a", <<"body":utf8>>, True))
  http.parse_cookies("a=1; junk; b = 2")
  |> should.equal([#("a", "1"), #("b", "2")])
  http.expects_json(request("GET", [])) |> should.be_false
  http.expects_json(request("GET", [#("x-lyn-rpc", "1")])) |> should.be_true
}

/// Each status by its name in the answer's first line.
pub fn names_of_statuses_test() {
  same([
    #(201, http.status_reason(201), "Created"),
    #(204, http.status_reason(204), "No Content"),
    #(304, http.status_reason(304), "Not Modified"),
    #(405, http.status_reason(405), "Method Not Allowed"),
    #(413, http.status_reason(413), "Payload Too Large"),
    #(419, http.status_reason(419), "Session Expired"),
    #(429, http.status_reason(429), "Too Many Requests"),
    #(503, http.status_reason(503), "Service Unavailable"),
    #(299, http.status_reason(299), "OK"),
  ])
}

/// A header with a line break in it would be two: it isn't sent at all.
pub fn a_header_is_one_line_test() {
  let res = http.response_text("x", 200)
  let split = "a\r\nSet-Cookie: x=1"
  http.set_header(res, "X-A", split) |> should.equal(res)
  http.add_header(res, "X-A", split) |> should.equal(res)
  http.set_header(res, "X-A", "1")
  |> http.set_header("x-a", "2")
  |> http.response_header("X-A")
  |> should.equal("2")
}

// --- lyn/middleware ---

fn request(method: String, headers: List(#(String, String))) -> Request {
  let assert Ok(req) =
    http.parse_raw_http(
      <<"GET /x HTTP/1.1\r\nHost: app.example\r\n\r\n":utf8>>,
      "10.0.0.9",
    )
  Request(..req, method: method, headers: list.append(headers, req.headers))
}

fn page(_: Request) -> Response {
  http.response_text("page", 200)
}

pub fn other_sites_that_may_ask_test() {
  let cfg =
    CorsConfig(["https://a.example"], ["GET", "PUT"], ["X-One"], True, 60)
  let assert Ok(cors) = middleware.cors_middleware(cfg)
  let ask = fn(cors: middleware.Middleware, method, origin) {
    let headers = case origin {
      "" -> []
      o -> [#("origin", o)]
    }
    let res = cors(request(method, headers), page)
    let header = http.response_header(res, _)
    #(
      res.status,
      header("access-control-allow-origin"),
      header("access-control-allow-credentials"),
      header("vary"),
    )
  }
  same([
    #("its own page", ask(cors, "GET", ""), #(200, "", "", "")),
    #(
      "one of them",
      ask(cors, "GET", "https://a.example"),
      #(200, "https://a.example", "true", "Origin"),
    ),
    #("another", ask(cors, "GET", "https://b.example"), #(200, "", "", "")),
    #("like it", ask(cors, "GET", "https://a.example.evil"), #(200, "", "", "")),
    #(
      "first asks",
      ask(cors, "OPTIONS", "https://a.example"),
      #(204, "https://a.example", "true", "Origin"),
    ),
    #("another first asks", ask(cors, "OPTIONS", "null"), #(403, "", "", "")),
  ])
  let res = cors(request("OPTIONS", [#("origin", "https://a.example")]), page)
  #(
    http.response_header(res, "access-control-allow-methods"),
    http.response_header(res, "access-control-allow-headers"),
    http.response_header(res, "access-control-max-age"),
  )
  |> should.equal(#("GET, PUT", "X-One", "60"))
  // Everybody, without cookies
  let assert Ok(all) =
    middleware.cors_middleware(
      CorsConfig(..cfg, allowed_origins: ["*"], allow_credentials: False),
    )
  ask(all, "GET", "https://b.example")
  |> should.equal(#(200, "*", "", "Origin"))
  ask(all, "OPTIONS", "https://b.example").0 |> should.equal(204)
}

pub fn only_so_many_requests_test() {
  middleware.rate_limit_reset()
  let limit = middleware.rate_limit_middleware("t", 2, 60)
  let ask = fn(address) {
    let res = limit(Request(..request("GET", []), remote_addr: address), page)
    #(res.status, http.response_header(res, "x-ratelimit-remaining"))
  }
  [ask("10.0.0.1"), ask("10.0.0.1"), ask("10.0.0.1"), ask("10.0.0.2")]
  |> should.equal([#(200, "1"), #(200, "0"), #(429, ""), #(200, "1")])
  let res = limit(Request(..request("GET", []), remote_addr: "10.0.0.1"), page)
  let assert Ok(wait) = int.parse(http.response_header(res, "retry-after"))
  { wait > 0 && wait <= 60 } |> should.be_true
}

pub fn headers_that_protect_a_page_test() {
  let guard = middleware.security_headers_middleware("n0nce")
  let res = guard(Request(..request("GET", []), scheme: "https"), page)
  bench.contains(
    http.response_header(res, "content-security-policy"),
    "'nonce-n0nce'",
  )
  bench.contains(
    http.response_header(res, "strict-transport-security"),
    "max-age",
  )
  // (a page's own rule stays)
  let own = fn(r) {
    page(r) |> http.set_header("X-Frame-Options", "SAMEORIGIN")
  }
  let res = guard(request("GET", []), own)
  http.response_header(res, "x-frame-options") |> should.equal("SAMEORIGIN")
  http.response_header(res, "strict-transport-security") |> should.equal("")
}

// --- lyn/db ---

pub fn rows_without_writing_sql_test() {
  db.connect("sqlite::memory:") |> should.be_ok
  db.execute(
    "CREATE TABLE tea (id INTEGER PRIMARY KEY, name TEXT, cups INTEGER, secret TEXT)",
    [],
  )
  |> should.be_ok
  let add = fn(name, cups) {
    db.insert_row("tea", [#("name", JStr(name)), #("cups", JInt(cups))])
  }
  #(add("b", 1), add("a", 2), add("c", 2))
  |> should.equal(#(Ok(1), Ok(2), Ok(3)))
  let names = fn(where, order, limit) {
    let assert Ok(rows) = db.select_where("tea", ["name"], where, order, limit)
    list.map(rows, json.get_str(_, "name", ""))
  }
  same([
    #("all", names([], "name", 0), ["a", "b", "c"]),
    #("down", names([], "name desc", 2), ["c", "b"]),
    #("some", names([#("cups", JInt(2)), #("name", JStr("c"))], "", 0), ["c"]),
  ])
  db.update_rows("tea", [#("cups", JInt(5))], [#("cups", JInt(2))])
  |> should.equal(Ok(2))
  db.delete_rows("tea", [#("name", JStr("b"))]) |> should.equal(Ok(1))
  db.scalar_str("SELECT name FROM tea WHERE cups = ?", [JInt(5)], "-")
  |> should.equal("a")
  db.scalar_str("SELECT name FROM none", [], "-") |> should.equal("-")
  db.scalar_float("SELECT name FROM none", [], 1.5) |> should.equal(1.5)

  // A name goes into the statement itself, so it can't hold anything else
  let bad = "name; DROP TABLE tea"
  refused(db.select_where(bad, [], [], "", 0))
  refused(db.select_where("tea", [bad], [], "", 0))
  refused(db.select_where("tea", [], [#(bad, JNull)], "", 0))
  refused(db.select_where("tea", [], [], "name)", 0))
  refused(db.select_where("tea", [], [], "name) asc", 0))
  refused(db.select_where("tea", [], [], "name sideways", 0))
  refused(db.select_where("tea", [], [], bad, 0))
  refused(db.insert_row(bad, []))
  refused(db.insert_row("tea", [#(bad, JNull)]))
  refused(db.update_rows(bad, [], []))
  refused(db.update_rows("tea", [#(bad, JNull)], []))
  refused(db.update_rows("tea", [#("name", JNull)], [#(bad, JNull)]))
  refused(db.delete_rows(bad, []))
  refused(db.delete_rows("tea", [#(bad, JNull)]))
  let assert Error(_) = db.update_rows("none", [#("a", JNull)], [])
  let assert Error(_) = db.delete_rows("none", [])
  db.scalar_int("SELECT count(*) FROM tea", [], 0) |> should.equal(2)
}

fn refused(done: Result(a, String)) -> Nil {
  let assert Error(why) = done
  bench.contains(why, "(H-21)")
}

/// Only the columns that a form may set are set.
pub fn a_model_and_what_a_form_may_set_test() {
  db.connect("sqlite::memory:") |> should.be_ok
  db.execute(
    "CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT, role TEXT DEFAULT 'member')",
    [],
  )
  |> should.be_ok
  let people = ModelSpec("people", "id", ["name"])
  let sent = fn(name) { [#("name", JStr(name)), #("role", JStr("admin"))] }
  let person = fn(name) {
    JObj([#("id", JInt(1)), #("name", JStr(name)), #("role", JStr("member"))])
  }
  db.model_create(people, sent("Ada")) |> should.equal(Ok(person("Ada")))
  let assert Error(_) = db.model_create(people, [#("role", JStr("admin"))])
  db.model_update(people, 1, sent("Bo")) |> should.equal(Ok(person("Bo")))
  db.model_update(people, 1, [#("role", JStr("admin"))])
  |> should.equal(Ok(person("Bo")))
  db.model_find(people, 9) |> should.equal(Ok(JNull))
  db.model_delete(people, 1) |> should.equal(Ok(1))
  db.model_delete(people, 1) |> should.equal(Ok(0))
  let none = ModelSpec("none", "id", ["name"])
  let assert Error(_) = db.model_create(none, sent("x"))
  let assert Error(_) = db.model_update(none, 1, sent("x"))
  let assert Error(_) = db.model_find(none, 1)
}

/// What waits for the commit isn't done when the transaction, or its inner part, is undone.
pub fn after_the_commit_test() {
  db.connect("sqlite::memory:") |> should.be_ok
  db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY)", []) |> should.be_ok
  let key = "library_test:done"
  let note = fn(name) {
    db.after_commit(fn() { ffi.kv_put(key, noted(key) <> name) })
  }
  use <- bench.after_all(fn() { ffi.kv_del(key) })
  note("at once ")
  let add = fn(id) { db.execute("INSERT INTO t VALUES (?)", [JInt(id)]) }
  let _ =
    db.transaction(fn() {
      note("outer ")
      let _ = add(1)
      let _ =
        db.transaction(fn() {
          note("undone ")
          let _ = add(2)
          Error("no")
        })
      let _ =
        db.transaction(fn() {
          note("inner ")
          add(3)
        })
      noted(key) |> should.equal("at once ")
      Ok(Nil)
    })
  noted(key) |> should.equal("at once outer inner ")
  let _ =
    db.transaction(fn() {
      note("never ")
      let _ = add(4)
      Error("no")
    })
  noted(key) |> should.equal("at once outer inner ")
  db.scalar_int("SELECT sum(id) FROM t", [], 0) |> should.equal(4)
}

fn noted(key: String) -> String {
  case ffi.kv_get(key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> ""
  }
}

// --- lyn/batteries ---

/// What a visitor uploaded is shown under the type of its bytes, or not at all.
pub fn an_upload_as_a_download_test() {
  let says = fn(bytes, name) {
    let res = batteries.download(bytes, name)
    let of = http.response_header(res, _)
    of("content-security-policy")
    |> should.equal("default-src 'none'; sandbox")
    of("content-type") <> ", " <> of("content-disposition")
  }
  same([
    #(
      "png",
      says(<<0x89, "PNG\r\n":utf8>>, "a.html"),
      "image/png, inline; filename=\"a.html\"",
    ),
    #(
      "jpeg",
      says(<<0xff, 0xd8, 0xff, 0xe0>>, "a.jpg"),
      "image/jpeg, inline; filename=\"a.jpg\"",
    ),
    #(
      "gif",
      says(<<"GIF89a":utf8>>, "a.gif"),
      "image/gif, inline; filename=\"a.gif\"",
    ),
    #(
      "webp",
      says(<<"RIFF":utf8, 0:32, "WEBPVP8 ":utf8>>, "a.webp"),
      "image/webp, inline; filename=\"a.webp\"",
    ),
    #(
      "pdf",
      says(<<"%PDF-1.7":utf8>>, "../b c.pdf"),
      "application/pdf, attachment; filename=\"b_c.pdf\"",
    ),
    #(
      "a page",
      says(<<"<script>":utf8>>, "x\"\r\ny.png"),
      "application/octet-stream, attachment; filename=\"x_y.png\"",
    ),
  ])
}

pub fn times_by_name_test() {
  // 2026-12-20 is a Sunday
  let at = fn(name, h, mi, d, mo, dow) {
    batteries.cron_matches(name, mi, h, d, mo, dow)
  }
  same([
    #("weekly", at("@weekly", 0, 0, 20, 12, 0), True),
    #("weekly, on Monday", at("@weekly", 0, 0, 21, 12, 1), False),
    #("daily", at("@daily", 0, 0, 21, 12, 1), True),
    #("midnight", at("@midnight", 0, 1, 21, 12, 1), False),
    #("hourly", at("@hourly", 7, 0, 21, 12, 1), True),
    #("monthly", at("@Monthly", 0, 0, 1, 12, 2), True),
    #("yearly", at("@yearly", 0, 0, 1, 12, 2), False),
    #("7 is Sunday", at("0 0 * * 7", 0, 0, 20, 12, 0), True),
    #("no time", at("@never", 0, 0, 20, 12, 0), False),
  ])
}

/// Old events go; the waiting jobs of several queues are run up to a number.
pub fn events_and_jobs_in_the_database_test() {
  db.connect("sqlite::memory:") |> should.be_ok
  let count = fn(sql) { db.scalar_int(sql, [], -1) }
  let _ = batteries.live_publish("news", "old", JNull)
  let _ = db.execute("UPDATE _lyn_live_events SET created_at = 1000", [])
  let new = batteries.live_publish("news", "new", JNull)
  batteries.live_prune(3600) |> should.equal(1)
  count("SELECT id FROM _lyn_live_events") |> should.equal(new)
  batteries.live_prune(3600) |> should.equal(0)

  batteries.queue_register("count", fn(_, _) { Ok(JNull) })
  list.each(["a", "a", "b", "b"], fn(queue) {
    batteries.queue_dispatch("count", JNull, queue, 0, "") |> should.be_ok
  })
  batteries.queue_work_some(["a", "b"], 3) |> should.equal(3)
  batteries.queue_work_some(["a", "b"], 3) |> should.equal(1)
  batteries.queue_work_some(["a", "b"], 3) |> should.equal(0)
  batteries.queue_reset()
  db.disconnect()
  // without a database there is nothing to take away
  batteries.live_prune(0) |> should.equal(0)
}

/// Requests between services: what isn't signed as it should be is refused, each for its reason.
pub fn a_service_that_may_not_ask_test() {
  batteries.mesh_reset()
  batteries.mesh_signs() |> should.equal(Error(Nil))
  let sign = fn(alg, hop) {
    batteries.mesh_sign_request("shop", "POST", "/pay", "{}", alg, hop)
  }
  sign("hmac", 0) |> should.equal(Error("HMAC secret not configured"))
  sign("ed25519", 0)
  |> should.equal(Error("Ed25519 private key not configured"))
  batteries.mesh_configure_hmac(string.repeat("k", 40)) |> should.be_ok
  batteries.mesh_signs() |> should.equal(Ok("hmac"))
  sign("hmac", 8) |> should.be_error

  let assert Ok(signed) = sign("hmac", 0)
  let ask = fn(changes: List(#(String, String))) {
    list.fold(changes, signed, fn(all, c) { list.key_set(all, c.0, c.1) })
    |> batteries.mesh_verify_request("POST", "/pay", "{}")
  }
  let old = int.to_string(ffi.now_sec() - 61)
  same([
    #(
      "no signature",
      ask([#("X-Lyn-Service-Sig", "")]),
      Error("Missing required X-Lyn-Service-* header (H-18)"),
    ),
    #(
      "too far",
      ask([#("X-Lyn-Service-Hop", "9")]),
      Error("Service mesh hop cap exceeded (H-18)"),
    ),
    #(
      "no time",
      ask([#("X-Lyn-Service-Ts", "soon")]),
      Error("Invalid service timestamp"),
    ),
    #(
      "late",
      ask([#("X-Lyn-Service-Ts", old)]),
      Error("Service timestamp outside replay window (H-18)"),
    ),
    #(
      "another service",
      ask([#("X-Lyn-Service", "till")]),
      Error("Invalid service signature (H-18)"),
    ),
    #(
      "a key that isn't known",
      ask([#("X-Lyn-Service-Alg", "ed25519")]),
      Error("Invalid service signature (H-18)"),
    ),
    #("once", ask([]), Ok("shop")),
    #("again", ask([]), Error("Service nonce replay detected (H-18)")),
  ])
  batteries.mesh_reset()
}

// --- The browser's code ---

/// `/_lyn/runtime.js`: kept for a year under its own version, asked for again under another.
pub fn the_runtime_as_a_file_test() {
  let get = fn(query) {
    http.new_request("GET", "/_lyn/runtime.js" <> query, [], <<>>, "127.0.0.1")
    |> runtime.handle_runtime_request
  }
  let version = runtime.runtime_version()
  let kept = get("?v=" <> version)
  kept.status |> should.equal(200)
  http.response_header(kept, "cache-control")
  |> should.equal("public, max-age=31536000, immutable")
  http.response_body_text(kept) |> should.equal(runtime.runtime_source("lyn"))
  http.response_header(get("?v=old"), "cache-control")
  |> should.equal("no-cache")
  http.response_body_text(get("?part=nav"))
  |> should.equal(runtime.runtime_source("nav"))
  get("?part=server").status |> should.equal(404)
  crypto.sha256_hex(runtime.runtime_source("nobody"))
  |> should.equal(crypto.sha256_hex(""))
}

/// Values in an address have a type: another value isn't this address.
pub fn addresses_with_values_of_a_type_test() {
  use b <- bench.with("typed-addresses", [], fn(b) {
    let add = fn(path, of) {
      app.add_endpoint(
        b.app,
        "GET",
        path,
        "typed",
        rpc.empty_attrs(),
        [#("v", of)],
        fn(_, params) { http.response_json(JObj(params), 200) },
      )
    }
    add("/api/price/{v}", "Float")
    add("/api/shown/{v}", "Bool")
    add("/api/files/{...v}", "String")
  })
  let ask = fn(path) {
    let res = testing.get(b.tc, path)
    #(res.status, case res.status {
      200 -> http.response_body_text(res)
      _ -> ""
    })
  }
  same([
    #("float", ask("/api/price/2.5"), #(200, "{\"v\":2.5}")),
    #("whole", ask("/api/price/2"), #(200, "{\"v\":2.0}")),
    #("no float", ask("/api/price/two"), #(404, "")),
    #("true", ask("/api/shown/TRUE"), #(200, "{\"v\":true}")),
    #("0", ask("/api/shown/0"), #(200, "{\"v\":false}")),
    #("no bool", ask("/api/shown/maybe"), #(404, "")),
    #("rest", ask("/api/files/a/b.txt"), #(200, "{\"v\":\"a/b.txt\"}")),
  ])
  let res = testing.post_json(b.tc, "/api/price/2.5", JObj([]))
  res.status |> should.equal(405)
  http.header_from(res.headers, "Allow", "") |> should.equal("GET")
  // two patterns are one address only when the type is the same
  let shape = fn(path, of) { routing.shape(path, [#("a", of), #("b", of)]) }
  shape("/x/{a}", "Float") |> should.equal(shape("/x/[b]/", "double"))
  shape("/x/{a}", "Bool") |> should.equal(shape("/x/{b}", "boolean"))
  shape("/x/{a}", "Float") |> should.not_equal(shape("/x/{b}", "Bool"))
  shape("/x/{a}", "Float") |> should.not_equal(shape("/x/{b}", "String"))
}

/// What nobody asks for any more leaves the memory by itself.
pub fn old_values_leave_the_cache_test() {
  batteries.cache_reset()
  batteries.cache_put("old", JInt(1), 1, ["t"])
  ffi.sleep_ms(1100)
  let kept = fn() { ffi.kv_keys_prefix("cache:") |> list.sort(string.compare) }
  let tags = fn() { ffi.kv_keys_prefix("cache_tag:") |> list.length }
  #(kept(), tags()) |> should.equal(#(["cache:old"], 1))
  // (every 500th value that is put looks at all of them)
  ffi.kv_put("cache_puts", 499)
  batteries.cache_put("kept", JInt(2), 0, ["t"])
  #(kept(), tags()) |> should.equal(#(["cache:kept"], 1))
  batteries.cache_reset()
}
