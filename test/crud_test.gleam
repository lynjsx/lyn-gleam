//// `lyngl make:crud` and Studio's CRUD generator: the page fits the table that is there,
//// whatever its names, and its functions read and write only that.

import bench.{type Bench}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit/should
import lyn/app
import lyn/auth
import lyn/config
import lyn/crud
import lyn/crud_rows
import lyn/db
import lyn/ffi
import lyn/json.{type JVal, JArr, JBool, JFloat, JInt, JNull, JObj, JStr}
import lyn/permissions
import lyn/project
import lyn/testing

@external(erlang, "lyn_test_ffi", "in_parallel")
fn in_parallel(n: Int, run: fn(Int) -> a) -> List(a)

fn with_app(files: List(#(String, String)), test_it: fn(Bench) -> Nil) -> Nil {
  use b <- bench.with("crud é", files, fn(b) {
    db.connect("sqlite::memory:") |> should.be_ok
    app.enable_studio(b.app) |> should.be_ok
    app.enable_admin(b.app, "")
  })
  test_it(b)
}

fn sql(text: String) -> Nil {
  db.execute(text, []) |> should.be_ok
  Nil
}

fn make(b: Bench, body: List(#(String, JVal))) -> #(Int, JVal) {
  bench.studio(b, "ui/crud", JObj(body))
}

fn made(b: Bench, body: List(#(String, JVal))) -> JVal {
  let answer = make(b, body)
  #(answer.0, bench.error_of(answer)) |> should.equal(#(200, ""))
  answer.1
}

/// The app as it is after the server saw the new file.
fn reload(b: Bench) -> Nil {
  app.refresh_pages(b.app, True) |> should.equal(Ok(True))
}

fn be(keys: List(String)) -> Nil {
  permissions.define_role("clerk", keys)
  auth.configure_resolver(fn() {
    JObj([#("id", JInt(1)), #("role", JStr("clerk"))])
  })
}

fn call(b: Bench, name: String, args: List(JVal)) -> JVal {
  let res = testing.rpc(b.tc, name, args)
  bench.is(res, 200)
  json.get(testing.body_json(res), "result")
}

pub fn a_page_for_a_table_that_is_there_test() {
  use b <- with_app([])
  sql(
    "CREATE TABLE posts (id INTEGER PRIMARY KEY, title TEXT NOT NULL, email TEXT, price REAL, views INTEGER NOT NULL DEFAULT 5, live BOOLEAN NOT NULL DEFAULT 0, body CLOB, photo BLOB, created_at TEXT DEFAULT CURRENT_TIMESTAMP)",
  )
  let answer = made(b, [#("model", JStr("Post"))])
  answer
  |> should.equal(
    JObj([
      #("ok", JBool(True)),
      #("path", JStr("ui/pages/posts.lyngl")),
      #("component", JStr("PostsPage")),
      #("table", JStr("posts")),
      #("route", JStr("/posts")),
      #("mode", JStr("Paginated DataTable")),
    ]),
  )
  let assert Ok(source) = ffi.read_file_utf8(b.dir <> "/ui/pages/posts.lyngl")
  bench.contains(
    source,
    "return [\"title\", \"email\", \"price\", \"views\", \"live\", \"body\"]",
  )
  bench.contains(source, "/// @Permission(\"posts.manage\")\npub fn list_posts")
  string.contains(source, "@Auth") |> should.be_false
  reload(b)

  // Without the permission: neither the page nor its functions
  let list_all = fn(query) { call(b, "list_posts", [JObj(query)]) }
  bench.is(testing.rpc(b.tc, "list_posts", [JObj([])]), 401)
  be(["other"])
  bench.is(testing.rpc(b.tc, "list_posts", [JObj([])]), 403)
  bench.is(testing.rpc(b.tc, "delete_posts", [JInt(1)]), 403)
  bench.is(testing.get(b.tc, "/posts"), 403)
  be(["posts.manage"])

  let save = fn(key, values) { call(b, "save_posts", [key, JObj(values)]) }
  let title = #("title", JStr("</script> é 😀 \"x\""))
  save(JNull, [title, #("price", JStr("1.5")), #("live", JBool(True))])
  |> should.equal(JStr(""))
  // An empty form field is null; a column's default stands in for one left out
  save(JNull, [
    #("title", JStr("b")),
    #("email", JStr(" ")),
    #("views", JStr("7")),
  ])
  |> should.equal(JStr(""))
  let found = list_all([])
  json.encode(found)
  |> should.equal(
    "{\"rows\":[{\"key\":2,\"values\":{\"title\":\"b\",\"email\":null,\"price\":null,\"views\":7,\"live\":false,\"body\":null}},{\"key\":1,\"values\":{\"title\":\"</script> é 😀 \\\"x\\\"\",\"email\":null,\"price\":1.5,\"views\":5,\"live\":true,\"body\":null}}],\"page\":1,\"pages\":1,\"total\":2}",
  )
  let page = testing.get(b.tc, "/posts")
  bench.is(page, 200)
  let html = testing.body_str(page)
  string.contains(html, "</script> é") |> should.be_false
  bench.contains(html, "<h1 style=\"margin:0;flex:1\">Posts</h1>")

  // What is wrong is said by the field's name
  let wrong = fn(values, says) {
    save(JInt(1), [title, ..values]) |> should.equal(JStr(says))
  }
  wrong([#("views", JStr("x"))], "Views must be a whole number")
  wrong(
    [#("views", JStr("9223372036854775808"))],
    "Views is too large a number",
  )
  wrong([#("price", JStr("1,5"))], "Price must be a number")
  wrong([#("body", JArr([]))], "Body must be a single value")
  wrong([#("views", JNull)], "Views is required")
  save(JInt(1), [#("title", JStr(" "))])
  |> should.equal(JStr("Title is required"))
  // A call that leaves columns out leaves them as they are
  let row = fn() {
    db.first("SELECT * FROM posts WHERE id = 1", []) |> should.be_ok
  }
  let before = row()
  save(JInt(1), []) |> should.equal(JStr(""))
  row() |> should.equal(before)
  save(JInt(1), [#("email", JStr("a@b.example"))]) |> should.equal(JStr(""))
  row() |> should.equal(json.set(before, "email", JStr("a@b.example")))
  save(JInt(99), [title, #("views", JInt(1))])
  |> should.equal(JStr("This row isn't there any more"))
  save(JInt(1), [
    title,
    #("views", JInt(0)),
    #("live", JStr("on")),
    #("price", JInt(3)),
  ])
  |> should.equal(JStr(""))

  // Searching takes % and _ as they are; only the page's columns sort
  save(JNull, [#("title", JStr("100% _"))]) |> should.equal(JStr(""))
  let keys = fn(query) {
    json.get_arr(list_all(query), "rows") |> list.map(json.get(_, "key"))
  }
  keys([#("search", JStr("%"))]) |> should.equal([JInt(3)])
  keys([#("search", JStr("nothing"))]) |> should.equal([])
  keys([#("sort", JStr("title"))]) |> should.equal([JInt(3), JInt(1), JInt(2)])
  keys([#("sort", JStr("title")), #("down", JBool(True))])
  |> should.equal([JInt(2), JInt(1), JInt(3)])
  keys([#("sort", JStr("id; DROP TABLE posts"))])
  |> should.equal([JInt(3), JInt(2), JInt(1)])
  keys([#("page", JInt(0))]) |> should.equal([JInt(3), JInt(2), JInt(1)])
  json.get(list_all([#("page", JInt(99))]), "page") |> should.equal(JInt(1))

  call(b, "delete_posts", [JInt(1)]) |> should.equal(JStr(""))
  call(b, "delete_posts", [JInt(1)])
  |> should.equal(JStr("This row isn't there any more"))
  json.get(list_all([]), "total") |> should.equal(JInt(2))
}

/// Secrets, and columns that decide who may do what, are neither shown nor sent nor written.
pub fn secrets_and_rights_stay_out_of_a_page_test() {
  use b <- with_app([])
  sql(
    "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL, email TEXT, password_hash TEXT NOT NULL, remember_token TEXT, otp_code TEXT, role TEXT NOT NULL DEFAULT 'member', is_admin BOOLEAN NOT NULL DEFAULT 0, permissions TEXT)",
  )
  sql(
    "INSERT INTO users VALUES (1, 'Ann', 'ann@x.example', 'HASH-1', 'TOKEN-1', 'OTP-1', 'owner', 1, 'all.of.it')",
  )
  made(b, [#("model", JStr("User"))])
  let assert Ok(source) = ffi.read_file_utf8(b.dir <> "/ui/pages/users.lyngl")
  bench.contains(source, "return [\"name\", \"email\"]")
  bench.contains(
    source,
    "// Left out, as they hold secrets or rights: password_hash (can't be empty), remember_token, otp_code, role, is_admin, permissions.\n// A new row needs",
  )
  reload(b)
  be(["users.manage"])
  let clean = fn(res) {
    bench.is(res, 200)
    let text = testing.body_str(res)
    bench.contains(text, "Ann")
    list.each(["HASH-1", "TOKEN-1", "OTP-1", "owner", "all.of.it"], fn(hidden) {
      string.contains(text, hidden) |> should.be_false
    })
  }
  clean(testing.get(b.tc, "/users"))
  clean(testing.rpc(b.tc, "list_users", [JObj([])]))
  clean(
    testing.rpc(b.tc, "list_users", [
      JObj([#("sort", JStr("password_hash")), #("page", JInt(0))]),
    ]),
  )
  json.get(call(b, "list_users", [JObj([#("search", JStr("HASH"))])]), "total")
  |> should.equal(JInt(0))
  call(b, "save_users", [
    JInt(1),
    JObj([
      #("name", JStr("Ann B")),
      #("role", JStr("admin")),
      #("is_admin", JBool(False)),
      #("password_hash", JStr("mine")),
    ]),
  ])
  let assert Ok(row) = db.first("SELECT * FROM users WHERE id = 1", [])
  json.get(row, "role") |> should.equal(JStr("owner"))
  json.get(row, "is_admin") |> should.equal(JInt(1))
  json.get(row, "password_hash") |> should.equal(JStr("HASH-1"))

  // What the developer names is shown
  made(b, [
    #("model", JStr("User")),
    #("fields", JStr("name:string,role:string")),
    #("force", JBool(True)),
  ])
  let assert Ok(source) = ffi.read_file_utf8(b.dir <> "/ui/pages/users.lyngl")
  bench.contains(source, "return [\"name\", \"role\"]")
  string.contains(source, "Left out") |> should.be_false
}

/// A table of nothing else, or with a secret as its key, needs somebody who names the fields.
pub fn a_table_of_secrets_is_refused_test() {
  use b <- with_app([])
  sql("CREATE TABLE vaults (id INTEGER PRIMARY KEY, secret TEXT, salt TEXT)")
  sql("CREATE TABLE sessions (token TEXT PRIMARY KEY, name TEXT)")
  let answer = make(b, [#("model", JStr("Vault"))])
  bench.contains(bench.error_of(answer), "(secret, salt)")
  let answer = make(b, [#("model", JStr("sessions"))])
  bench.contains(bench.error_of(answer), "token, looks like a secret")
  made(b, [
    #("model", JStr("sessions")),
    #("fields", JStr("token:string,name:string")),
  ])
  Nil
}

/// The page in a browser: the script that was made of it runs, and shows its form.
pub fn the_page_works_in_a_browser_test() {
  use b <- with_app([])
  sql(
    "CREATE TABLE \"order-items\" (\"order-id\" TEXT PRIMARY KEY, \"a \"\"b\"\" 'c'\" TEXT, class INTEGER)",
  )
  sql("INSERT INTO \"order-items\" VALUES ('n/1 é', 'x', 9007199254740993)")
  made(b, [#("model", JStr("order-items")), #("auth", JBool(True))])
  |> json.get("route")
  |> should.equal(JStr("/order-items"))
  reload(b)
  be(["order_items.manage"])
  let page = testing.get(b.tc, "/order-items")
  bench.is(page, 200)
  let assert Ok(seen) =
    testing.browser_eval(
      [#("/order-items", page)],
      "/order-items",
      [#("save_order_items", JStr("Order Id is taken: another row has it"))],
      "const all = s => [...document.querySelectorAll(s)];
      const press = async text => { all('button').find(x => x.textContent === text).click(); await settle(5); };
      const before = all('form').length;
      await press('Edit');
      const fields = all('input').slice(1).map(i => [i.value, i.disabled]);
      await press('Cancel');
      const closed = all('form').length;
      await press('New');
      return { before, closed, fields, open: all('form').length, cells: all('td').map(c => c.textContent) };",
    )
  json.get_arr(seen, "errors") |> should.equal([])
  let r = json.get(seen, "result")
  #(json.get(r, "before"), json.get(r, "closed"), json.get(r, "open"))
  |> should.equal(#(JInt(0), JInt(0), JInt(1)))
  json.encode(r)
  |> bench.contains("n/1 é\",\"x\",\"9007199254740993\"")
}

/// Two rows whose ids are one number for a browser, in a table and columns that are words
/// of SQL: what is done to one row leaves the other alone, and what the database didn't do
/// isn't said to be done.
pub fn neighbours_past_what_a_browser_can_count_test() {
  use b <- with_app([])
  let #(one, other) = #("9007199254740992", "9007199254740993")
  sql(
    "CREATE TABLE \"order\" (id INTEGER PRIMARY KEY, \"group\" TEXT, \"select\" BIGINT, small INTEGER)",
  )
  sql(
    "INSERT INTO \"order\" VALUES ("
    <> one
    <> ", ' one ', -9007199254740993, 7), ("
    <> other
    <> ", ' other ', 9223372036854775807, 8)",
  )
  let _ = made(b, [#("model", JStr("order"))])
  reload(b)
  be(["order.manage"])
  let rows = fn() { call(b, "list_order", [JObj([])]) |> json.get_arr("rows") }
  let row = fn(id, group, big, small) {
    "{\"key\":\""
    <> id
    <> "\",\"values\":{\"group\":\""
    <> group
    <> "\",\"select\":\""
    <> big
    <> "\",\"small\":"
    <> small
    <> "}}"
  }
  let first = row(one, " one ", "-9007199254740993", "7")
  let second = row(other, " other ", "9223372036854775807", "8")
  list.map(rows(), json.encode) |> should.equal([second, first])

  // A form sends the row back as it got it, and nothing changes
  list.each(rows(), fn(r) {
    call(b, "save_order", [json.get(r, "key"), json.get(r, "values")])
    |> should.equal(JStr(""))
  })
  list.map(rows(), json.encode) |> should.equal([second, first])
  call(b, "save_order", [JStr(other), JObj([#("small", JStr("9"))])])
  |> should.equal(JStr(""))
  let second = row(other, " other ", "9223372036854775807", "9")
  list.map(rows(), json.encode) |> should.equal([second, first])

  // As a text or as a number, an id is that row's
  call(b, "delete_order", [JStr(other)]) |> should.equal(JStr(""))
  list.map(rows(), json.encode) |> should.equal([first])
  call(b, "delete_order", [JInt(9_007_199_254_740_992)])
  |> should.equal(JStr(""))
  rows() |> should.equal([])

  // Nothing was done, and nobody says that it was
  let gone = JStr("This row isn't there any more")
  call(b, "delete_order", [JStr(other)]) |> should.equal(gone)
  call(b, "save_order", [JStr(other), JObj([#("small", JStr("9"))])])
  |> should.equal(gone)
  sql(
    "CREATE TRIGGER keep_out BEFORE INSERT ON \"order\" WHEN NEW.small < 0 BEGIN SELECT RAISE(IGNORE); END",
  )
  let add = fn(small) {
    call(b, "save_order", [JNull, JObj([#("small", JStr(small))])])
  }
  add("-1") |> should.equal(JStr("The database didn't take the row"))
  rows() |> should.equal([])
  add("1") |> should.equal(JStr(""))
  list.length(rows()) |> should.equal(1)
}

/// Somebody else deleted the row that the page still shows: the page says so, and shows
/// what is there now.
pub fn a_row_that_is_gone_leaves_the_page_test() {
  use b <- with_app([])
  sql("CREATE TABLE teas (id INTEGER PRIMARY KEY, name TEXT)")
  sql("INSERT INTO teas VALUES (1, 'Assam')")
  let _ = made(b, [#("model", JStr("teas"))])
  reload(b)
  be(["teas.manage"])
  let assert Ok(seen) =
    testing.browser_eval(
      [#("/teas", testing.get(b.tc, "/teas"))],
      "/teas",
      [
        #("delete_teas", JStr("This row isn't there any more")),
        #(
          "list_teas",
          JObj([
            #("rows", JArr([])),
            #("page", JInt(1)),
            #("pages", JInt(1)),
            #("total", JInt(0)),
          ]),
        ),
      ],
      "const all = s => [...document.querySelectorAll(s)];
      const before = all('td').length;
      all('button').find(x => x.textContent === 'Delete').click();
      await settle(10);
      return [before > 0, all('td').length, all('p').filter(p => p.getAttribute('role') === 'alert').map(p => p.textContent)];",
    )
  json.get_arr(seen, "errors") |> should.equal([])
  json.encode(json.get(seen, "result"))
  |> should.equal("[true,0,[\"This row isn't there any more\"]]")
}

/// Text keys, no rowid, no key, a key of several columns, columns called rowid.
pub fn tables_of_every_kind_test() {
  use b <- with_app([])
  sql("CREATE TABLE codes (code TEXT PRIMARY KEY, name TEXT) WITHOUT ROWID")
  sql("CREATE TABLE notes (rowid TEXT, body TEXT NOT NULL UNIQUE)")
  sql(
    "CREATE TABLE pairs (a INTEGER, b INTEGER, PRIMARY KEY (a, b)) WITHOUT ROWID",
  )
  sql("CREATE TABLE links (a INTEGER, b INTEGER, PRIMARY KEY (a, b))")
  sql("CREATE TABLE stamps (id INTEGER PRIMARY KEY, created_at TEXT)")
  sql("CREATE TABLE big (id BIGINT PRIMARY KEY, name TEXT)")
  be(["*"])
  let page = fn(model) {
    made(b, [#("model", JStr(model))])
    reload(b)
    fn(key, values) {
      call(b, "save_" <> string.lowercase(model), [key, JObj(values)])
    }
  }
  let rows = fn(name) {
    json.get_arr(call(b, "list_" <> name, [JObj([])]), "rows")
    |> list.map(json.encode)
  }
  let save = page("CODES")
  save(JNull, [#("name", JStr("x"))]) |> should.equal(JStr("Code is required"))
  save(JNull, [#("code", JStr("é/1")), #("name", JStr("x"))])
  |> should.equal(JStr(""))
  save(JNull, [#("code", JStr("é/1"))])
  |> should.equal(JStr("Code is taken: another row has it"))
  // The key of a row stays as it is
  save(JStr("é/1"), [#("code", JStr("other")), #("name", JStr("y"))])
  |> should.equal(JStr(""))
  rows("codes")
  |> should.equal([
    "{\"key\":\"é/1\",\"values\":{\"code\":\"é/1\",\"name\":\"y\"}}",
  ])

  let save = page("notes")
  save(JNull, [#("rowid", JStr("mine")), #("body", JStr("t"))])
  |> should.equal(JStr(""))
  rows("notes")
  |> should.equal(["{\"key\":1,\"values\":{\"rowid\":\"mine\",\"body\":\"t\"}}"])

  let several = make(b, [#("model", JStr("pairs"))])
  several.0 |> should.equal(400)
  bench.contains(bench.error_of(several), "can't be told apart by one column")
  let save = page("links")
  save(JNull, [#("a", JInt(1)), #("b", JInt(2))]) |> should.equal(JStr(""))
  rows("links") |> should.equal(["{\"key\":1,\"values\":{\"a\":1,\"b\":2}}"])

  let nothing = make(b, [#("model", JStr("stamps"))])
  bench.contains(
    bench.error_of(nothing),
    "has no column that a form can fill in",
  )

  // An id past 2^53 goes to the browser as a text, and finds its row again
  let save = page("big")
  save(JNull, [#("id", JStr("9007199254740993")), #("name", JStr("a"))])
  |> should.equal(JStr(""))
  rows("big")
  |> should.equal([
    "{\"key\":\"9007199254740993\",\"values\":{\"id\":\"9007199254740993\",\"name\":\"a\"}}",
  ])
  save(JStr("9007199254740993"), [#("name", JStr("b"))])
  |> should.equal(JStr(""))
  call(b, "delete_big", [JStr("9007199254740993")]) |> should.equal(JStr(""))
  rows("big") |> should.equal([])
}

pub fn a_new_table_test() {
  use b <- with_app([
    #("lyn.json", "{\"pages\": \"app/views/\", \"migrations\": \"sql\"}"),
  ])
  let answer =
    made(b, [
      #("model", JStr("Category")),
      #(
        "fields",
        JStr(
          "title:string, notes:text:nullable,price:float,n:int,done:bool,mail:email:required,,id",
        ),
      ),
      #("virtual", JBool(True)),
      #("auth", JBool(True)),
    ])
  #(
    json.get(answer, "table"),
    json.get(answer, "path"),
    json.get(answer, "mode"),
  )
  |> should.equal(#(
    JStr("categories"),
    JStr("app/views/categories.lyngl"),
    JStr("VirtualList"),
  ))
  let assert Ok([file]) = ffi.list_dir(b.dir <> "/sql")
  bench.contains(file, "_create_categories.sql")
  let assert #(200, _) = bench.studio(b, "migrations/run", JObj([]))
  let assert Ok(columns) = db.columns("categories")
  list.map(columns, fn(c) { #(c.name, c.column_type, c.nullable) })
  |> should.equal([
    #("id", "INTEGER", False),
    #("title", "TEXT", False),
    #("notes", "TEXT", True),
    #("price", "REAL", False),
    #("n", "INTEGER", False),
    #("done", "BOOLEAN", False),
    #("mail", "TEXT", False),
    #("created_at", "TEXT", False),
  ])
  reload(b)
  be(["categories.manage"])
  // More than a page's rows: all of them are in the list
  sql(
    "WITH RECURSIVE i(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM i WHERE n < 300) INSERT INTO categories (title, price, n, mail) SELECT 't' || n, 1.5, n, 'm' FROM i",
  )
  let all = call(b, "list_categories", [JObj([#("page", JInt(0))])])
  list.length(json.get_arr(all, "rows")) |> should.equal(300)
  let first = call(b, "list_categories", [JObj([#("page", JInt(2))])])
  #(list.length(json.get_arr(first, "rows")), json.get(first, "pages"))
  |> should.equal(#(crud_rows.per_page, JInt(12)))
  bench.is(testing.get(b.tc, "/categories"), 200)

  // Again: refused without force
  let again = make(b, [#("model", JStr("categories"))])
  #(again.0, bench.error_of(again))
  |> should.equal(#(
    400,
    "app/views/categories.lyngl is there already (tick Overwrite in Studio, or pass --force, to replace it)",
  ))
  made(b, [#("model", JStr("categories")), #("force", JBool(True))])
  Nil
}

pub fn names_that_can_not_be_a_page_are_refused_test() {
  use b <- with_app([])
  sql("CREATE TABLE posts (id INTEGER PRIMARY KEY, title TEXT)")
  let refused = fn(model, fields, says) {
    let answer = make(b, [#("model", JStr(model)), #("fields", JStr(fields))])
    #(model, fields, answer.0) |> should.equal(#(model, fields, 400))
    bench.contains(bench.error_of(answer), says)
  }
  refused("", "", "Model or table name is required")
  refused("a\u{0000}b", "", "can't have a NUL in it")
  refused("../../etc/passwd", "", "There is no table etc_passwd")
  refused("日本", "a:string", "a new one needs a name of letters, digits and _")
  refused(
    "9lives",
    "a:string",
    "a new one needs a name of letters, digits and _",
  )
  refused("Tea", "", "There is no table teas: give its fields")
  refused(string.repeat("a", 129), "", "129 characters long: 128 is the most")
  refused("posts", "body:text", "The table posts has no column body")
  refused("tea", "a b:string", "\"a b:string\" isn't a field")
  refused("tea", "a:picture", "\"picture\" isn't a type: use string, text")
  refused("tea", "a:string:maybe", "ends in something else than :nullable")
  refused("tea", "a,A", "A field is there twice")
  let many =
    string.join(
      list.index_map(list.repeat("f", 201), fn(f, i) { f <> int.to_string(i) }),
      ",",
    )
  refused("tea", many, "A page for 201 fields: 200 is the most")
  ffi.file_exists(b.dir <> "/ui") |> should.be_false
  list.each(
    [
      [#("model", JArr([]))],
      [#("model", JStr("posts")), #("force", JStr("false"))],
      [#("model", JStr("posts")), #("virtual", JArr([]))],
      [#("model", JStr("posts")), #("fields", JInt(5)), #("auth", JObj([]))],
    ],
    fn(body) { make(b, body).0 |> should.equal(422) },
  )
}

/// Names of pages that mean something else, and a folder that can't be written.
pub fn where_the_page_goes_test() {
  use b <- with_app([
    #(
      "ui/pages/posts.lyngl",
      "module app/pages\n\npub fn PostsPage() {\n  return <p>mine</p>\n}\n",
    ),
  ])
  sql("CREATE TABLE layout (a TEXT)")
  sql("CREATE TABLE \"2020\" (a TEXT)")
  sql("CREATE TABLE \"東京\" (a TEXT)")
  let path = fn(model) { json.get(made(b, [#("model", JStr(model))]), "path") }
  path("layout") |> should.equal(JStr("ui/pages/layout_rows.lyngl"))
  path("2020") |> should.equal(JStr("ui/pages/table_2020.lyngl"))
  path("東京") |> should.equal(JStr("ui/pages/table.lyngl"))
  // The page of somebody else isn't touched, nor a migration left behind
  make(b, [#("model", JStr("posts")), #("fields", JStr("a"))]).0
  |> should.equal(400)
  let assert Ok(text) = ffi.read_file_utf8(b.dir <> "/ui/pages/posts.lyngl")
  bench.contains(text, "mine")
  ffi.file_exists(b.dir <> "/database") |> should.be_false
  // A page that has a component of that name already
  bench.write(b.dir, [
    #(
      "ui/pages/other.lyngl",
      "module app/pages\n\npub fn TeasPage() {\n  return <p>x</p>\n}\n",
    ),
  ])
  bench.contains(
    bench.error_of(make(b, [#("model", JStr("Tea")), #("fields", JStr("a"))])),
    "The page would not work here: ",
  )

  let chmod = fn(mode) {
    bench.run("chmod", [mode, b.dir <> "/ui/pages", b.dir], 5000).0
    |> should.equal(0)
  }
  ffi.delete_file(b.dir <> "/ui/pages/other.lyngl") |> should.be_ok
  chmod("555")
  let answer = make(b, [#("model", JStr("Tea")), #("fields", JStr("a"))])
  chmod("755")
  answer.0 |> should.equal(400)
  bench.contains(
    bench.error_of(answer),
    "Could not write ui/pages/teas.lyngl: ",
  )
  // The migration can't be written: the page isn't left without its table
  bench.write(b.dir, [#("database", "a file")])
  let answer = make(b, [#("model", JStr("Tea")), #("fields", JStr("a"))])
  bench.contains(
    bench.error_of(answer),
    "Could not write the migration in database/migrations: ",
  )
  ffi.file_exists(b.dir <> "/ui/pages/teas.lyngl") |> should.be_false
}

pub fn a_project_without_pages_or_a_database_test() {
  use b <- bench.with("crud-none", [#("lyn.json", "{\"pages\": false}")], fn(b) {
    app.enable_studio(b.app) |> should.be_ok
  })
  let answer = make(b, [#("model", JStr("tea")), #("fields", JStr("a"))])
  bench.contains(bench.error_of(answer), "\"pages\": false")
  bench.write(b.dir, [#("lyn.json", "{}")])
  let cfg = project.load_config(b.dir)
  let assert Ok(done) =
    crud.generate("Box", cfg, crud.Options(..crud.usual, fields: "a"))
  #(done.table, done.migration == None) |> should.equal(#("boxes", False))
  let assert Some(file) = done.migration
  bench.contains(file, "database/migrations/")
  let assert Error(why) = crud.generate("Box", cfg, crud.usual)
  bench.contains(why, "There is no table boxes")
}

/// Two clicks at once: one page, and one that is told.
pub fn the_same_twice_at_once_test() {
  use b <- with_app([])
  sql("CREATE TABLE posts (id INTEGER PRIMARY KEY, title TEXT)")
  in_parallel(4, fn(_) { make(b, [#("model", JStr("posts"))]).0 })
  |> list.sort(int.compare)
  |> should.equal([200, 400, 400, 400])
}

/// What the page's functions refuse when they are given something else than it sends.
pub fn wrong_arguments_test() {
  use b <- with_app([])
  let _ = b
  crud_rows.page_of("gone", ["a"], JObj([]))
  |> result.is_error
  |> should.be_true
  sql("CREATE TABLE t (a TEXT, n INTEGER NOT NULL, x REAL)")
  let assert Error(why) = crud_rows.page_of("t", ["b"], JObj([]))
  why |> should.equal("The table t has no column b")
  crud_rows.save("t", ["a"], JNull, JObj([])) |> should.be_error
  crud_rows.save(
    "t",
    ["n", "x"],
    JNull,
    JObj([#("n", JInt(1)), #("x", JFloat(1.5))]),
  )
  |> should.equal(Ok(Nil))
  crud_rows.save("t", [], JInt(1), JObj([])) |> should.equal(Ok(Nil))
  crud_rows.delete("gone", JInt(1)) |> should.be_error
  list.map(["order_date", "order-date", "éa b", "__"], crud_rows.label)
  |> should.equal(["Order Date", "Order Date", "Éa B", "__"])
}

/// A database that can't be read isn't one without this table: no second migration for it.
pub fn a_database_that_cannot_be_read_test() {
  use b <- with_app([])
  let file = b.dir <> "/app.db"
  ffi.write_file_utf8(file, string.repeat("no database ", 100)) |> should.be_ok
  db.connect("sqlite:" <> file) |> result.unwrap(Nil)
  db.disconnect()
  db.set_default("sqlite:" <> file)
  list.each(["", "title:string"], fn(fields) {
    let answer = make(b, [#("model", JStr("Post")), #("fields", JStr(fields))])
    #(answer.0, bench.error_of(answer))
    |> should.equal(#(500, "file is not a database"))
  })
  let options =
    crud.Options(
      fields: "title:string",
      virtual: False,
      auth: False,
      public: False,
      overwrite: False,
    )
  crud.generate("Post", config.load(b.dir), options)
  |> should.equal(Error("The database can't be read: file is not a database"))
  ffi.file_exists(b.dir <> "/ui/pages/posts.lyngl") |> should.be_false
  ffi.file_exists(b.dir <> "/database/migrations") |> should.be_false
}
