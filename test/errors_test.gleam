//// What an error tells, and whom: the file and the line to the developer at this computer, nothing to anybody else,
//// and passwords to nobody.

import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import lyn/app
import lyn/env
import lyn/ffi
import lyn/http.{type Response}
import lyn/json
import lyn/rpc
import lyn/ssr
import lyn/testing

/// Pages that fail, each in the line with BOOM.
const pages = [
  // the setup of a page
  "pub fn P() {
  let none = null

  let x = none.BOOM
  return <p>{x}</p>
}
",
  "pub fn P() {
  let none = null
  let x = [
    1,
    none.BOOM,
    3,
  ]
  return <p>{x}</p>
}
",
  "pub fn P() {
  let none = null
  if 1 > 2 {
    Page.title(\"no\")
  } else {
    Page.title(none.BOOM)
  }
  return <p>a</p>
}
",
  "pub fn P() {
  let none = null
  let sum = 0
  for (let x of [1, 2]) {
    sum = sum + x
    sum = none.BOOM
  }
  return <p>{sum}</p>
}
",
  // a comment of several lines, and text of several lines
  "/* one
   two */
pub fn P() {
  let none = null
  let t = \"a
    b
    c\"
  // three
  let x = none.BOOM
  return <p>{t}{x}</p>
}
",
  // a function that is missing, called with values of several lines
  "pub fn P() {
  let x = call(\"BOOM\",
    1,
    [2,
     3])
  return <p>{x}</p>
}
",
  // a chain
  "pub fn P() {
  let xs = [1, 2]
  let x = xs
    .map((x) => x + 1)
    .find((x) => x == 9)
    .toFixed(\"BOOM\")
    .padStart(5)
  return <p>{x}</p>
}
",
  // a list's function
  "pub fn P() {
  let none = null
  let xs = [1, 2]
  let x = xs.map((x) => {
    let y = x + 1
    return none.BOOM
  })
  return <p>{x}</p>
}
",
  // after markup of several lines
  "pub fn P() {
  let none = null
  let head = <header>
    <h1>One</h1>
    <h2
      class=\"two\"
      id=\"x\"
    >Two</h2>
  </header>
  let x = none.BOOM
  return <p>{head}{x}</p>
}
",
  // in markup: a child, an attribute, one behind others
  "pub fn P() {
  let none = null
  return <main>
    <p>
      one
    </p>
    <p>{none.BOOM}</p>
  </main>
}
",
  "pub fn P() {
  let none = null
  return <main>
    <a
      href=\"/x\"
      title={none.BOOM}
      class=\"b\"
    >a</a>
  </main>
}
",
  "pub fn P() {
  let none = null
  return <ul>
    {[1, 2].map((x) => <li
      class=\"x\"
    >
      {x}
      {none.BOOM}
    </li>)}
  </ul>
}
",
  // state, and markup that the browser builds again
  "pub fn P() {
  let open = state(true)
  let none = null
  return <main>
    <button onClick={() => { open = !open }}>x</button>
    {open ? <p>
      {open}
      {none.BOOM}
    </p> : null}
  </main>
}
",
  "pub fn P() {
  let n = state(1)
  let none = null
  return <main>
    <button onClick={() => { n = n + 1 }}>{n}</button>
    <i title={none.BOOM}>{n}</i>
  </main>
}
",
  // a function of the file, before and behind the component
  "fn first(x) {
  let none = null
  return none.BOOM
}

pub fn P() {
  let a = 1
  return <p>{first(a)}</p>
}
",
  "pub fn P() {
  let a = 1
  return <p>{last(a)}</p>
}

fn last(x) {
  let none = null
  if x == 1 {
    return none.BOOM
  }
  return x
}
",
  // behind a function that ran further down
  "pub fn P() {
  let a = last(1)
  let x = [a].find((x) => last(x) == 9).toFixed(\"BOOM\")
  return <p>{x}</p>
}

fn last(x) {
  return x
}
",
  "pub fn P() {
  throw \"BOOM\"
  return <p>a</p>
}
",
  // (Windows line ends)
  "pub fn P() {\r\n  let none = null\r\n\r\n  let x = none.BOOM\r\n  return <p>{x}</p>\r\n}\r\n",
  "// \u{1F600} ä\npub fn P() {\n  let s = \"ä\u{1F600}\"\n  let none = null\n  return <p>{s}{none.BOOM}</p>\n}\n",
]

fn line_of_boom(source: String) -> Int {
  let assert Ok(#(before, _)) = string.split_once(source, "BOOM")
  list.length(string.split(before, "\n"))
}

fn project(files: List(#(String, String)), run: fn(String) -> a) -> a {
  let dir = ffi.cwd() <> "/build/errors-" <> ffi.random_hex(4)
  [#("lyn.json", "{\"sources\":[\"ui\"]}"), ..files]
  |> list.each(fn(f) {
    ffi.write_file_utf8(dir <> "/" <> f.0, f.1) |> should.be_ok
  })
  ffi.ensure(fn() { run(dir) }, fn() { ffi.rm_rf(dir) })
}

fn started(
  files: List(#(String, String)),
  run: fn(testing.TestClient) -> a,
) -> a {
  use dir <- project(files)
  let id = app.create(dir)
  app.boot(id) |> should.equal(Ok(Nil))
  app.hot(id) |> should.be_ok
  run(testing.client(id))
}

fn page(n: Int, source: String) -> #(String, String) {
  let name = int.to_string(n)
  #(
    "ui/pages/p" <> name <> ".lyngl",
    string.replace(source, "fn P(", "fn P" <> name <> "("),
  )
}

fn has(res: Response, what: String) -> Bool {
  string.contains(testing.body_str(res), what)
}

pub fn an_error_names_its_line_test() {
  ssr.register_fn("BOOM", fn(_) { panic as "it failed" })
  use tc <- started(list.index_map(pages, fn(p, i) { page(i, p) }))
  list.index_map(pages, fn(source, i) {
    let name = int.to_string(i)
    let res = testing.get(tc, "/p" <> name)
    res.status |> should.equal(500)
    let told =
      "/ui/pages/p"
      <> name
      <> ".lyngl:"
      <> int.to_string(line_of_boom(source))
      <> ", P"
      <> name
      <> ": "
    case has(res, told) {
      True -> Nil
      False -> should.equal(testing.body_str(res), told)
    }
  })
}

/// A component in another file, on its own and in markup that the browser builds again: both files are named, each
/// with its own line.
pub fn an_error_in_a_component_names_both_files_test() {
  let part =
    "module part\n\npub fn Part(value: Any) {\n  let a = 1\n\n  return <b>{a}{value.BOOM}</b>\n}\n"
  let plain =
    "import part.{Part}\n\npub fn Plain() {\n  return <main>\n    <i>a</i>\n    <Part\n      value={null}\n    />\n  </main>\n}\n"
  let block =
    "import part.{Part}\n\npub fn Block() {\n  let open = state(true)\n  return <main>\n    <button onClick={() => { open = !open }}>x</button>\n    {open ? <div>\n      <Part value={null} /></div> : null}\n  </main>\n}\n"
  use tc <- started([
    #("ui/part.lyngl", part),
    #("ui/pages/plain.lyngl", plain),
    #("ui/pages/block.lyngl", block),
  ])
  let one = testing.get(tc, "/plain")
  #(
    one.status,
    has(one, "/ui/pages/plain.lyngl:6, Plain: "),
    has(one, "/ui/part.lyngl:6, Part: Can&#39;t read .BOOM"),
  )
  |> should.equal(#(500, True, True))
  let two = testing.get(tc, "/block")
  #(
    two.status,
    has(two, "/ui/pages/block.lyngl:8, Block: "),
    has(two, "/ui/part.lyngl:6, Part: Can&#39;t read .BOOM"),
  )
  |> should.equal(#(500, True, True))
}

const secret = "S3cr/et@1"

const elsewhere = [
  #("192.0.2.7", []),
  #("127.0.0.1", [#("X-Forwarded-For", "192.0.2.7")]),
  #("127.0.0.1", [#("Forwarded", "garbage")]),
]

fn connects_nowhere() -> Nil {
  use _ <- ssr.register_fn("errors_connect")
  panic as { "Can't connect to postgres://app:" <> secret <> "@db.example/shop" }
}

/// A page, a layout, a server function (alone and with others), an endpoint and a file that doesn't compile.
pub fn only_the_developer_reads_what_an_error_tells_test() {
  connects_nowhere()
  use tc <- started([
    #(
      "ui/pages/broken.lyngl",
      "pub fn Broken() {\n\n  let x = call(\"errors_connect\")\n  return <p>{x}</p>\n}\n",
    ),
    #(
      "ui/pages/in/layout.lyngl",
      "pub fn Around() {\n  return <div>{call(\"errors_connect\")}{children}</div>\n}\n",
    ),
    #("ui/pages/in/index.lyngl", "pub fn Inside() { return <p>in</p> }\n"),
    #(
      "ui/pages/index.lyngl",
      "/// @Server\npub fn errors_save() {\n  let a = 1\n  return call(\"errors_connect\")\n}\n\npub fn Home() {\n  let a = state(1)\n  return <button onClick={() => { a = errors_save() }}>{a}</button>\n}\n",
    ),
  ])
  app.add_endpoint(
    tc.app_id,
    "GET",
    "/api/boom",
    "boom",
    rpc.empty_attrs(),
    [],
    fn(_, _) {
      panic as {
        "Can't connect to postgres://app:" <> secret <> "@db.example/shop"
      }
    },
  )
  app.add_endpoint(
    tc.app_id,
    "GET",
    "/feed",
    "feed",
    rpc.empty_attrs(),
    [],
    fn(_, _) { panic as "no feed" },
  )
  let call = fn(tc, headers) {
    testing.request(
      tc,
      "POST",
      "/_lyn/rpc",
      [
        #("content-type", "application/json"),
        #("origin", "http://localhost"),
        #("x-lyn-rpc", "1"),
        ..headers
      ],
      _,
    )
  }
  let one = <<"{\"fn\":\"errors_save\",\"args\":[]}":utf8>>
  let batch = <<"{\"batch\":[{\"fn\":\"errors_save\",\"args\":[]}]}":utf8>>
  let ask = fn(tc, headers) {
    [
      testing.get_headers(tc, "/broken", headers),
      testing.get_headers(tc, "/in", headers),
      testing.get_headers(tc, "/api/boom", headers),
      call(tc, headers)(one),
      call(tc, headers)(batch),
    ]
  }
  // the developer: what it was and where, without the password
  let here = ask(tc, [])
  list.map(here, fn(r) { r.status }) |> should.equal([500, 500, 500, 500, 200])
  list.each(here, fn(r) {
    #(
      testing.body_str(r),
      has(r, "Can") && has(r, "@db.example/shop"),
      has(r, secret),
      has(r, "S3cr"),
    )
    |> should.equal(#(testing.body_str(r), True, False, False))
  })
  list.map(here, fn(r) {
    has(r, ".lyngl:3, ") || has(r, ".lyngl:2, ") || has(r, ".lyngl:4: ")
  })
  |> should.equal([True, True, False, True, True])
  // everybody else: that something went wrong
  use from <- list.each(elsewhere)
  let far = testing.with_remote_addr(tc, from.0)
  let there = ask(far, from.1)
  list.map(there, fn(r) { r.status }) |> should.equal([500, 500, 500, 500, 200])
  list.each(there, fn(r) {
    has(r, "Something went wrong") |> should.be_true
    list.each(
      [
        "Can",
        "connect",
        "db.example",
        "S3cr",
        ".lyngl",
        "Broken",
        "errors_save",
        "SQL",
        "boom",
      ],
      fn(word) { #(word, has(r, word)) |> should.equal(#(word, False)) },
    )
  })
  // the page says where the details are, and hot reloading shows that text
  let assert [plain, _, api, ..] = there
  has(plain, "<title>Lyn error</title>") |> should.be_true
  has(plain, "terminal") |> should.be_true
  json.get_str(testing.body_json(api), "error", "")
  |> should.equal("Something went wrong")
  // what asks for JSON gets it, wherever it asks
  let feed =
    testing.get_headers(far, "/feed", [
      #("Accept", "application/json"),
      ..from.1
    ])
  testing.body_str(feed)
  |> should.equal("{\"ok\":false,\"error\":\"Something went wrong\"}")
}

/// Also in production, for the developer's own computer.
pub fn in_production_nobody_reads_it_test() {
  connects_nowhere()
  use tc <- started([
    #(
      "ui/pages/broken.lyngl",
      "pub fn Broken() {\n  let x = call(\"errors_connect\")\n  return <p>{x}</p>\n}\n",
    ),
  ])
  env.set_var("APP_ENV", "production")
  use <- ffi.ensure(_, fn() { env.unset_var("APP_ENV") })
  testing.body_str(testing.get(tc, "/broken"))
  |> should.equal("Internal Server Error")
}

/// A mistake in a file: its message quotes the code.
pub fn a_file_that_does_not_compile_test() {
  use dir <- project([
    #("ui/pages/index.lyngl", "pub fn Home() { return <p>a</p> }\n"),
  ])
  let id = app.create(dir)
  app.boot(id) |> should.equal(Ok(Nil))
  app.hot(id) |> should.be_ok
  let tc = testing.client(id)
  ffi.write_file_utf8(
    dir <> "/ui/pages/index.lyngl",
    "pub fn Home() {\n  return <p>{unknown_name}</p>\n}\n",
  )
  |> should.be_ok
  let mine = testing.get(tc, "/")
  #(
    mine.status,
    has(mine, "/ui/pages/index.lyngl:2: "),
    has(mine, "unknown_name"),
  )
  |> should.equal(#(500, True, True))
  use from <- list.each(elsewhere)
  let far = testing.with_remote_addr(tc, from.0)
  let res = testing.get_headers(far, "/", from.1)
  #(
    res.status,
    has(res, ".lyngl"),
    has(res, "unknown_name"),
    has(res, "Something went wrong"),
  )
  |> should.equal(#(500, False, False, True))
}
