//// Every action of Studio's API and the Admin Console's, answered by an app that has
//// something of everything, has the names and types of the contract that all ports share
//// (test/fixtures/studio-api.shapes): nothing missing, nothing more, numbers as numbers.
//// The same for an app without a database, pages or `.env`.
////
//// Then test/js/pages.mjs opens every view of the pages, as they are served, with these
//// answers.

import bench.{type Bench}
import gleam/dict
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import gleeunit/should
import lyn/activity
import lyn/admin
import lyn/admin_item.{Field, Options}
import lyn/app
import lyn/auth
import lyn/batteries
import lyn/crypto
import lyn/db
import lyn/ffi
import lyn/http
import lyn/json.{type JVal, JArr, JBool, JInt, JNull, JObj, JStr}
import lyn/middleware
import lyn/permissions
import lyn/rpc
import lyn/service
import lyn/testing
import lyn/ui_kit
import tasks_app

@external(erlang, "lyn_contract", "names")
fn names(area: String) -> List(String)

@external(erlang, "lyn_contract", "wrong")
fn wrong(area: String, action: String, text: String) -> List(String)

@external(erlang, "lyn_contract", "not_seen")
fn not_seen(area: String, answers: List(#(String, String))) -> List(String)

/// A text that is a picture with a script when it is taken for markup
const evil = "<img src=x onerror=alert(1)>"

/// 2^53 + 1: a browser's numbers can't hold it
const big = "9007199254740993"

// --- Answers, checked and kept ---

const kept_key = "contract_test:answers"

fn kept() -> List(#(String, String)) {
  case ffi.kv_get(kept_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
}

/// Asks, checks the answer against the contract, and keeps it for the pages.
fn said(b: Bench, area: String, action: String, method: String, body: JVal) {
  let #(status, answer) =
    bench.ask(
      b.tc,
      "/_lyn/" <> area <> "/api/" <> action,
      "x-lyn-" <> area,
      method,
      body,
    )
  let text = json.encode(answer)
  #(action, status, case status {
    200 -> ""
    _ -> text
  })
  |> should.equal(#(action, 200, ""))
  let name = result.unwrap(list.first(string.split(action, "?")), action)
  #(action, wrong(area, name, text)) |> should.equal(#(action, []))
  ffi.kv_put(kept_key, [#(action, text), ..kept()])
  answer
}

fn studio(b: Bench, action: String, body: JVal) -> JVal {
  said(b, "studio", action, "", body)
}

fn admin(b: Bench, action: String, body: JVal) -> JVal {
  said(b, "admin", action, "", body)
}

fn obj(pairs: List(#(String, JVal))) -> JVal {
  JObj(pairs)
}

fn get(v: JVal, path: String) -> JVal {
  list.fold(string.split(path, "."), v, fn(v, key) {
    case v, int.parse(key) {
      JArr(items), Ok(n) ->
        list.drop(items, n) |> list.first |> result.unwrap(JNull)
      _, _ -> json.get(v, key)
    }
  })
}

fn count(v: JVal, path: String) -> Int {
  list.length(json.as_list(get(v, path)))
}

fn unseen(area: String) -> List(String) {
  not_seen(
    area,
    list.map(kept(), fn(k) {
      #(result.unwrap(list.first(string.split(k.0, "?")), k.0), k.1)
    }),
  )
}

/// The page as it is served, and of the answers to one question the one that says most.
fn page(b: Bench, area: String, says: List(#(String, String))) -> JVal {
  let res = testing.get(b.tc, "/_lyn/" <> area)
  bench.is(res, 200)
  let best =
    list.fold(kept(), dict.new(), fn(all, k) {
      dict.upsert(all, k.0, fn(old) {
        case old {
          Some(text) ->
            case string.length(text) > string.length(k.1) {
              True -> text
              False -> k.1
            }
          _ -> k.1
        }
      })
    })
  obj([
    #("html", JStr(testing.body_str(res))),
    #("says", obj(list.map(says, fn(s) { #(s.0, JStr(s.1)) }))),
    #(
      "answers",
      obj(
        dict.to_list(best)
        |> list.map(fn(p) { #(p.0, result.unwrap(json.parse(p.1), JNull)) }),
      ),
    ),
  ])
}

/// Opens every view of the pages with these answers (test/js/pages.mjs), then again with
/// the contract's own check of them (test/js/smoke.js, the same in every port).
fn open_pages(b: Bench, area: String, says: List(#(String, String))) -> Nil {
  let shown = page(b, area, says)
  ffi.kv_put(kept_key <> area, shown)
  let file = b.dir <> "/answers.json"
  let write = fn(v) {
    ffi.write_file_utf8(file, json.encode(v)) |> should.be_ok
  }
  write(obj([#(area, shown)]))
  node(["test/js/pages.mjs", file])
  smoke(b, obj([#(area, json.get(shown, "answers"))]))
}

fn smoke(b: Bench, answers: JVal) -> Nil {
  let file = b.dir <> "/smoke.json"
  ffi.write_file_utf8(file, json.encode(answers)) |> should.be_ok
  node(["test/js/smoke.js", file, "priv/ui"])
}

fn node(args: List(String)) -> Nil {
  let #(status, out) = bench.run("node", args, 120_000)
  case status {
    0 -> io.print("\n" <> string.trim(out) <> " ")
    _ -> panic as { string.join(args, " ") <> ":\n" <> out }
  }
}

// --- An app with something of everything ---

fn files() -> List(#(String, String)) {
  [
    #(
      "lyn.json",
      "{\"name\": \"Contract Shop\", \"database\": \"database/app.sqlite\", \"bootstrap\": \"src/tasks_app.gleam\"}",
    ),
    #(".env", "CONTRACT_MODE=dev\nCONTRACT_TOKEN=abcdef123456\n"),
    #(
      "database/migrations/20260101000000_create_notes.sql",
      "CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL DEFAULT 'x', big INTEGER, data BLOB);\n-- down\nDROP TABLE notes;\n",
    ),
    #(
      "ui/pages/layout.lyngl",
      "module app/pages\nimport app/components.{CartBadge}\n\npub fn Layout(children: String = \"\") {\n  return <div><CartBadge />{children}</div>\n}\n",
    ),
    #(
      "ui/pages/index.lyngl",
      "module app/pages\nimport app/components.{BuyButton, Caller, Card}\n\npub fn Home() {\n  context_set(\"title\", \"Home\")\n  return <main><BuyButton sku=\"tea\" /><Card title=\"Hi\" /><Caller /></main>\n}\n",
    ),
    #(
      "ui/pages/staff.lyngl",
      "module app/pages\n\n/// @Route(\"/staff/{id}\")\n/// @Permission(\"staff.view\")\n/// @Middleware(\"contract_open\")\npub fn Staff(id: Int) {\n  return <p>{id}</p>\n}\n",
    ),
    #(
      "ui/components/shop.lyngl",
      "module app/components

pub fn BuyButton(sku: String) {
  let cart = context(\"cart\", [])
  return <button onClick={() => cart = [...cart, sku]}>Buy</button>
}

pub fn CartBadge() {
  let cart = context(\"cart\", [])
  return <span>{cart.length}</span>
}

pub fn Card(title: String, count: Int = 0) {
  return <div permission=\"cards.view\">{title} {count}</div>
}
",
    ),
    #(
      "ui/components/caller.lyngl",
      "module app/components

/// @Server
/// @Service(\"billing\")
pub fn contract_hello(name: String, n: Int = 1) -> String {
  return \"hello \" + name + n
}

pub fn Caller() {
  let answer = state(\"\")
  return <button onClick={() => answer = contract_hello(\"x\", 1)}>{answer}</button>
}
",
    ),
    #(
      "ui/admin/notes.lyngl",
      "module app/admin

/// Counts
/// @Admin(title: \"Counts\", group: \"Notes\", type: \"stats\", icon: \"star\", order: 5,
///   group_order: 2, ability: \"notes.count\")
/// @Auth
pub fn counts() {
  return { notes: 3 }
}
",
    ),
    #(
      "ui/admin/cards.lyngl",
      "module app/admin

/// @Admin(title: \"Import cards\", group: \"Cards\", type: \"import\", columns: [\"title\", \"n\"], order: 3, group_order: 1)
pub fn import_cards(rows: List) {
  return { added: rows.length }
}

/// @Admin(title: \"Save a card\", group: \"Cards\", type: \"action\", confirm: \"Sure?\", danger: true, order: 2, group_order: 1)
pub fn save_card(title: String, copies: Int = 1) {
  return { ok: true }
}

/// @Admin(title: \"Numbers\", group: \"Reports\", type: \"stats\", group_order: 3)
pub fn numbers() {
  return { cards: 2 }
}
",
    ),
  ]
}

fn prepare(b: Bench) -> Nil {
  app.enable_studio(b.app) |> should.be_ok
  app.enable_admin(b.app, "")
  tasks_app.install(b.dir)
  middleware.register_named("contract_open", fn(req, next) { next(req) })
  app.use_middleware(b.app, fn(req, next) { next(req) })
  auth.define_gate("contract_gate", fn(_, _) { True })
  service.register("billing", "http://127.0.0.1:9/_lyn/rpc", ["contract_"])
  permissions.define_role("clerk", ["cards.view"])
  permissions.define_role("admin", ["*"])

  let item = fn(_req, _params) { http.response_json(JObj([]), 200) }
  let open = rpc.empty_attrs()
  let types = [#("id", "int")]
  app.add_endpoint(
    b.app,
    "GET",
    "/api/items/{id}",
    "item",
    rpc.RouteAttrs(..open, rate_limit: Ok(#(30, 60))),
    types,
    item,
  )
  app.add_endpoint(b.app, "GET", "/api/cards", "cards", open, [], fn(_, _) {
    http.response_json(obj([#("items", JArr([]))]), 200)
  })
  admin.endpoint(
    "GET",
    "/api/cards",
    Options(
      ..admin_item.options,
      title: "All cards",
      group: "Cards",
      group_order: Some(1),
      panel_type: "table",
      columns: ["title", "n"],
      order: 1,
    ),
  )
  app.add_endpoint(
    b.app,
    "GET",
    "/api/admin/find/{team}",
    "find",
    open,
    [],
    item,
  )
  admin.endpoint(
    "GET",
    "/api/admin/find/{team}",
    Options(
      ..admin_item.options,
      title: "Find",
      group: "Notes",
      panel_type: "table",
      columns: ["id"],
      fields: [
        #(
          "q",
          Field(..admin_item.field, placeholder: "text", help: "Part of it"),
        ),
        #(
          "kind",
          Field(
            ..admin_item.field,
            choices: [#("a", "A")],
            min: JInt(1),
            max: JInt(5),
            step: JInt(1),
            default: JInt(2),
          ),
        ),
      ],
    ),
  )
  batteries.queue_register("fails", fn(payload, _) {
    case json.get_int(payload, "n", 0) {
      1 -> panic as "on purpose"
      _ -> Error("on purpose")
    }
  })
  batteries.queue_register("c_works", fn(_, id) {
    batteries.queue_report_progress(id, 50, "half", "running", JNull)
    Ok(JObj([#("rows", JInt(5))]))
  })
  ui_kit.set_fetch(github)
}

const sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

const badge =
  "module app/components\n\npub fn StatusBadge(label: String) {\n  return <span class=\"badge\">{label}</span>\n}\n"

fn github(url: String) -> Result(#(Int, BitArray), String) {
  let text = fn(s) { Ok(#(200, <<s:utf8>>)) }
  let last = result.unwrap(list.last(string.split(url, "/")), "")
  let file = result.unwrap(list.first(string.split(last, "?")), "")
  case string.contains(url, "/commits/"), file {
    True, _ -> text("{\"sha\": \"" <> sha <> "\"}")
    _, "registry.json" ->
      text(
        json.encode(
          obj([
            #(
              "components",
              JArr([
                obj([
                  #("name", JStr("StatusBadge")),
                  #("file", JStr("status_badge.lyngl")),
                  #("version", JStr("1.0.0")),
                  #("category", JStr("Display")),
                  #("description", JStr("A label")),
                  #("author", JStr("someone")),
                  #("website", JStr("https://example.com")),
                  #("tags", JArr([JStr("label")])),
                  #("demo", JStr("status_badge.demo.lyngl")),
                  #("docs", JStr("status_badge.md")),
                  #("faq", JStr("status_badge.faq.md")),
                  #("image", JStr("badge.png")),
                  #("contributedAt", JStr("2026-01-01")),
                ]),
              ]),
            ),
          ]),
        ),
      )
    _, "status_badge.lyngl" -> text(badge)
    _, "status_badge.md" | _, "status_badge.faq.md" -> text("# Badge\n")
    _, "status_badge.demo.lyngl" ->
      text(
        "module app/demos\nimport app/components.{StatusBadge}\n\npub fn BadgeDemo() {\n  return <StatusBadge label=\"new\" />\n}\n",
      )
    _, "kit.lyn-ui.json" ->
      text(
        json.encode(
          obj([
            #("schema", JStr("lyn-ui/v1")),
            #("name", JStr("kit")),
            #("source", JStr(badge)),
          ]),
        ),
      )
    _, _ -> Ok(#(404, <<>>))
  }
}

fn add_users() -> Nil {
  db.execute(
    "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, password_hash TEXT, role TEXT)",
    [],
  )
  |> should.be_ok
  db.execute(
    "INSERT INTO users VALUES (1, 'Al', 'al@example.com', ?, 'admin'), ("
      <> big
      <> ", 'Big', NULL, NULL, NULL), (3, ?, NULL, NULL, NULL)",
    [JStr(crypto.hash_password_iters("al's password", 1000)), JStr(evil)],
  )
  |> should.be_ok
  Nil
}

fn itoa(n: Int) -> String {
  int.to_string(n)
}

fn sql(text: String) -> Nil {
  db.execute(text, []) |> should.be_ok
  Nil
}

// --- The tests ---

pub fn the_checker_finds_what_is_wrong_test() {
  let studio = fn(action, text) { wrong("studio", action, text) }
  studio("env/reveal", "{\"key\":\"A\",\"value\":\"\"}") |> should.equal([])
  list.each(
    [
      "{\"key\":\"A\"}",
      "{\"key\":\"A\",\"value\":\"\",\"more\":1}",
      "{\"key\":5,\"value\":\"\"}",
    ],
    fn(text) { list.length(studio("env/reveal", text)) |> should.equal(1) },
  )
  studio(
    "db/query",
    "{\"type\":\"statement\",\"affected\":1,\"durationMs\":0.5}",
  )
  |> should.equal([])
  studio("db/query", "{\"type\":\"other\",\"affected\":1,\"durationMs\":0.5}")
  |> should.not_equal([])
  list.length(names("studio")) |> should.equal(46)
  list.length(names("admin")) |> should.equal(6)
}

pub fn studio_answers_as_the_contract_says_test() {
  ffi.kv_del(kept_key)
  use b <- bench.with("contract", files(), prepare)
  // (a file that stopped compiling since the app started)
  app.hot(b.app) |> should.be_ok
  let empty = obj([])
  let id = fn(v) { obj([#("id", v)]) }

  let first = studio(b, "migrations", JNull)
  get(first, "migrations.0.status") |> should.equal(JStr("pending"))
  count(studio(b, "migrations/run", empty), "applied") |> should.equal(1)
  bench.write(b.dir, [
    #(
      "database/migrations/20260102000000_create_tags.sql",
      "CREATE TABLE tags (name TEXT);\n-- down\nDROP TABLE tags;\n",
    ),
  ])
  studio(b, "migrations", JNull)
  count(studio(b, "migrations/run", empty), "applied") |> should.equal(1)
  let back = studio(b, "migrations/rollback", empty)
  count(back, "rolledBack") |> should.equal(1)
  get(back, "migrations.0.batch") |> should.equal(JInt(1))
  get(back, "migrations.1.batch") |> should.equal(JNull)
  studio(b, "migrations/run", empty)
  add_users()
  db.execute(
    "INSERT INTO notes (title, big, data) VALUES ('a', "
      <> big
      <> ", x'00ff'), ('b', 5, NULL), (?, 6, NULL)",
    [JStr(evil)],
  )
  |> should.be_ok

  // Requests of every kind, one of them with an error
  bench.is(testing.get(b.tc, "/?q=1"), 200)
  bench.is(testing.get(b.tc, "/api/items/5"), 200)
  bench.is(testing.rpc(b.tc, "contract_hello", [JStr("x"), JInt(1)]), 200)
  app.add_endpoint(
    b.app,
    "GET",
    "/boom",
    "boom",
    rpc.empty_attrs(),
    [],
    fn(_, _) {
      let _ = db.query("SELECT * FROM notes WHERE id = ?", [JInt(1)])
      auth.set_user(obj([#("id", JInt(1)), #("name", JStr("Al"))]))
      panic as "boom"
    },
  )
  bench.is(testing.get(b.tc, "/boom"), 500)
  auth.set_user(JNull)
  count(studio(b, "profiler", JNull), "entries") |> should.equal(4)

  let broken = fn() {
    bench.write(b.dir, [
      #(
        "ui/components/broken.lyngl",
        "module app/components\n\npub fn Broken() {\n  return <div>\n}\n",
      ),
    ])
  }
  broken()
  let o = studio(b, "overview", JNull)
  list.map(
    ["pagesCount", "endpointsCount", "recentRequests", "recentErrors"],
    get(o, _),
  )
  |> should.equal([JInt(2), JInt(4), JInt(4), JInt(1)])
  count(o, "env") |> should.equal(2)
  studio(b, "routes", JNull)
  let g = studio(b, "graph", JNull)
  count(g, "problems") |> should.equal(1)
  ffi.delete_file(b.dir <> "/ui/components/broken.lyngl") |> should.be_ok
  count(studio(b, "services", JNull), "services") |> should.equal(1)
  studio(b, "middlewares", JNull)
  let people = studio(b, "impersonation", JNull)
  list.map(json.as_list(get(people, "accounts")), json.get(_, "id"))
  |> should.equal([JInt(1), JInt(3), JStr(big)])
  // Signed in as 1, seeing the app as another
  auth.configure_resolver(fn() {
    case auth.session_get("user_id") {
      JNull -> JNull
      id ->
        db.first("SELECT id, name FROM users WHERE id = ?", [id])
        |> result.unwrap(JNull)
    }
  })
  app.add_endpoint(
    b.app,
    "GET",
    "/enter",
    "enter",
    rpc.empty_attrs(),
    [],
    fn(_, _) {
      auth.session_put("user_id", JInt(1))
      http.response_text("in", 200)
    },
  )
  bench.is(testing.get(b.tc, "/enter"), 200)
  let as_big = studio(b, "impersonation/start", id(JStr(big)))
  get(as_big, "impersonatorId") |> should.equal(JInt(1))
  let now = studio(b, "impersonation", JNull)
  get(now, "isImpersonating") |> should.equal(JBool(True))
  get(now, "currentUser.id") |> should.equal(JStr(big))
  let after = studio(b, "impersonation/stop", empty)
  get(after, "isImpersonating") |> should.equal(JBool(False))
  get(after, "currentUser.id") |> should.equal(JInt(1))
  studio(b, "env/reveal", obj([#("key", JStr("CONTRACT_TOKEN"))]))
  |> get("value")
  |> should.equal(JStr("abcdef123456"))
  studio(b, "db/tables", JNull)
  let rows = studio(b, "db/rows?table=notes", JNull)
  get(rows, "items.0.big") |> should.equal(JStr(big))
  json.get_str(get(rows, "items.0"), "data", "")
  |> bench.contains("binary, 2 bytes")
  studio(b, "db/query", obj([#("sql", JStr("SELECT * FROM notes"))]))
  studio(
    b,
    "db/query",
    obj([
      #("sql", JStr("UPDATE notes SET title = 'c' WHERE id = 1")),
      #("allowWrite", JBool(True)),
    ]),
  )

  // A job of each state
  let job = fn(name, n) {
    batteries.queue_dispatch(name, obj([#("n", JInt(n))]), "default", 0, "1")
    |> should.be_ok
  }
  job("fails", 1)
  let retried = job("fails", 2)
  job("c_works", 3)
  sql("UPDATE _lyn_jobs SET max_attempts = 1 WHERE id <> " <> itoa(retried))
  batteries.queue_dispatch_unique(
    "key",
    "c_later",
    obj([]),
    "default",
    9999,
    "1",
  )
  |> should.be_ok
  studio(b, "queue/work", empty) |> get("processed") |> should.equal(JInt(3))
  // (one that a worker holds just now)
  sql(
    "UPDATE _lyn_jobs SET status = 'running', reserved_by = 'w', reserved_at = strftime('%s','now') WHERE name = 'c_later'",
  )
  let q = studio(b, "queue", JNull)
  #(count(q, "jobs"), count(q, "failed"), count(q, "progress"))
  |> should.equal(#(2, 1, 4))
  let failed = get(q, "failed.0.id")
  get(studio(b, "queue/retry", id(failed)), "retried") |> should.equal(JInt(1))
  sql("UPDATE _lyn_jobs SET max_attempts = 1")
  studio(b, "queue/work", empty)
  get(studio(b, "queue/forget", obj([#("all", JBool(True))])), "removed")
  |> should.equal(JInt(1))
  batteries.cache_put("contract:a", JStr("value"), 60, [])
  count(studio(b, "cache", JNull), "entries") |> should.equal(1)
  studio(b, "cache/forget", obj([#("key", JStr("contract:a"))]))
  studio(b, "cache/flush", empty)

  // What the app does when nobody looks
  activity.for_test(True)
  activity.start(app.config(b.app))
  batteries.live_channel("orders:{id}", fn(_, _) { True })
  studio(b, "live/send", obj([#("channel", JStr("orders:7"))]))
  studio(
    b,
    "live/send",
    obj([
      #("channel", JStr("news " <> evil)),
      #("payload", JStr("{\"n\": " <> big <> "}")),
    ]),
  )
  let live = studio(b, "live", JNull)
  get(live, "events.0.payload")
  |> should.equal(JStr("{\"n\":" <> big <> "}"))
  // (`job:3` is told by the queue)
  { count(live, "channels") >= 3 } |> should.be_true
  batteries.schedule_call("described", "*/5 * * * *", evil, fn() { Nil })
  studio(b, "schedules/run", id(JStr("works")))
  |> get("status")
  |> should.equal(JStr("ran"))
  studio(b, "schedules/run", id(JStr("fails")))
  |> get("status")
  |> should.equal(JStr("failed"))
  studio(b, "schedules", JNull)
  batteries.mail_send("Bo <bo@example.com>", "Hello " <> evil, "Hi Bo")
  |> should.be_ok
  batteries.mail_use_smtp(batteries.Smtp("127.0.0.1", 1, "none", "", "", ""))
  batteries.mail_send("a@example.com", "Lost", "x") |> should.be_error
  let mails = studio(b, "mail", JNull)
  count(mails, "messages") |> should.equal(2)
  list.each(json.get_arr(mails, "messages"), fn(m) {
    studio(b, "mail/message?id=" <> json.get_str(m, "id", ""), JNull)
  })

  // The UI kit
  let from = [#("repo", JStr("someone/kit")), #("branch", JStr("main"))]
  let ask = "?repo=someone/kit&branch=main"
  count(studio(b, "ui/remote" <> ask, JNull), "items") |> should.equal(1)
  list.each(
    [
      #("status_badge.lyngl", "lyn"),
      #("status_badge.md", "markdown"),
      #("kit.lyn-ui.json", "bundle"),
    ],
    fn(f) {
      studio(b, "ui/remote/preview" <> ask <> "&file=" <> f.0, JNull)
      |> get("kind")
      |> should.equal(JStr(f.1))
    },
  )
  studio(
    b,
    "ui/remote/install",
    obj([#("file", JStr("status_badge.lyngl")), ..from]),
  )
  get(studio(b, "ui/remote" <> ask, JNull), "items.0.installed")
  |> should.equal(JBool(True))
  studio(b, "ui/catalog", JNull)
  studio(b, "ui/add", obj([#("name", JStr("Pagination"))]))
  studio(
    b,
    "ui/crud",
    obj([#("model", JStr("Book")), #("fields", JStr("title:string"))]),
  )
  studio(
    b,
    "ui/export",
    obj([
      #("file", JStr("ui/pages/index.lyngl")),
      #("name", JStr("Front")),
      #("tags", JStr("a, b")),
      #("author", JStr("me")),
    ]),
  )
  let card =
    studio(b, "ui/export", obj([#("file", JStr("ui/components/shop.lyngl"))]))
  studio(
    b,
    "ui/install",
    obj([
      #("bundle", JStr(json.encode(get(card, "bundle")))),
      #("force", JBool(True)),
    ]),
  )
  broken()
  { count(studio(b, "diagnostics", JNull), "problems") > 0 } |> should.be_true
  studio(b, "profiler/clear", empty)
  studio(b, "mail/clear", empty)

  // (`error` says what is wrong with a table or a store; the rest is of other languages,
  // or what this port doesn't have or can't know)
  let others = ["db/connections.", "traces", "workflows"]
  unseen("studio")
  |> list.filter(fn(f) { !list.any(others, string.starts_with(f, _)) })
  |> should.equal([
    "cache.error", "db/tables.tables[].error", "diagnostics.problems[].severity",
    "impersonation/stop.impersonatorId", "live.channels[].subscribers",
    "live.error", "mail/message.attachments[].bytes",
    "mail/message.attachments[].name", "mail/message.attachments[].type",
    "mail/message.html", "mail/message.replyTo", "migrations.runnable",
    "overview.phpVersion", "routes.endpoints[].params[].byRef",
    "routes.endpoints[].params[].nullable",
    "routes.endpoints[].params[].variadic", "schedules.tasks[].problem",
    "schedules.tasks[].timezone",
  ])
  let says = [
    #("overview/summary", "7 .lyngl files"),
    #("overview/env", "CONTRACT_TOKEN"),
    #("overview/cache", "contract:a"),
    #("routes/pages", "/staff/{id}"),
    #("routes/endpoints", "/api/items/{id}"),
    #("routes/rpc", "contract_hello"),
    #("routes/services", "billing"),
    #("auth/impersonation", "al@example.com"),
    #("auth/matrix", "contract_open"),
    #("db/tables", "notes"),
    #("db/table:notes", evil),
    #("db/migrations", "20260101000000_create_notes"),
    #("db/queue", "on purpose"),
    #("activity/live", "news " <> evil),
    #("activity/schedules", evil),
    #("activity/mail", "Hello " <> evil),
    #("ui/catalog", "VirtualList"),
    #("ui/remote", "StatusBadge"),
    #("ui/export", "shop.lyngl"),
    #("profiler/all", "/boom"),
    #("diagnostics", "broken.lyngl"),
  ]
  open_pages(b, "studio", says)
}

pub fn admin_answers_as_the_contract_says_test() {
  ffi.kv_del(kept_key)
  use b <- bench.with("contract-admin", files(), prepare)
  add_users()
  admin.add(
    "contract-item",
    Options(..admin_item.options, title: "Registered", fields: [
      #("a", admin_item.field),
    ]),
    fn(_, _) { Ok(JNull) },
  )
  admin.add(
    "rebuild",
    Options(
      ..admin_item.options,
      title: "Rebuild the index",
      group: "Maintenance",
    ),
    fn(_, _) { Ok(JNull) },
  )
  bench.is(testing.get(b.tc, "/_lyn/admin"), 200)
  let #(status, _) = bench.admin(b, "dev-login", obj([#("id", JInt(1))]))
  status |> should.equal(200)
  let delete = fn(action, body) {
    said(b, "admin", action, "DELETE", obj(body))
    |> get("deleted")
    |> should.equal(JBool(True))
  }

  admin(
    b,
    "rbac/permissions",
    obj([
      #("key", JStr("custom.key")),
      #("label", JStr("Custom " <> evil)),
      #("description", JStr("d")),
    ]),
  )
  let editor = [
    #("name", JStr("Editor")),
    #("permissions", JArr([JStr("custom.key"), JStr("cards.view")])),
    #("description", JStr("d")),
  ]
  let role = get(admin(b, "rbac/roles", obj(editor)), "role.id")
  let group =
    admin(
      b,
      "rbac/groups",
      obj([
        #("name", JStr("Staff " <> evil)),
        #("roleIds", JArr([role])),
        #("memberIds", JArr([JInt(1), JStr(big)])),
      ]),
    )
    |> get("group.id")
  admin(b, "rbac/roles", obj([#("id", role), ..editor]))
  |> count("role.groupIds")
  |> should.equal(1)
  let schema = admin(b, "schema", JNull)
  let all = admin(b, "rbac", JNull)
  get(all, "roles.0.groupCount") |> should.equal(JInt(1))
  get(all, "groups.0.memberIds.1") |> should.equal(JStr(big))
  admin(b, "rbac/inspect?userId=1&check=cards.view", JNull)
  admin(b, "rbac/inspect?userId=" <> big, JNull)

  // (these two have no shape in the contract)
  let assert Ok(counts) =
    list.find(json.as_list(get(schema, "items")), fn(i) {
      get(i, "title") == JStr("Counts")
    })
  let keep = fn(action, answer: #(Int, JVal)) {
    #(answer.0, bench.error_of(answer)) |> should.equal(#(200, ""))
    ffi.kv_put(kept_key, [#(action, json.encode(answer.1)), ..kept()])
  }
  keep(
    "invoke",
    bench.admin(
      b,
      "invoke",
      obj([#("id", get(counts, "id")), #("args", obj([]))]),
    ),
  )
  keep("docs", bench.admin(b, "docs", JNull))
  let says = [
    #("overview", "Counts"),
    #("notes", "Counts"),
    #("rbac/roles", "Editor"),
    #("rbac/groups", "Staff " <> evil),
    #("rbac/permissions", "custom.key"),
    #("rbac/inspect", "al@example.com"),
  ]
  open_pages(b, "admin", says)

  delete("rbac/groups", [#("id", group)])
  delete("rbac/roles", [#("id", role)])
  delete("rbac/permissions", [#("key", JStr("custom.key"))])
  ffi.kv_put(
    kept_key,
    list.filter(kept(), fn(k) { k.0 != "invoke" && k.0 != "docs" }),
  )
  unseen("admin")
  |> should.equal(["schema.items[].params[].phpType", "schema.phpVersion"])
}

/// With the keyboard and a screen reader, and when an answer comes late: the cases of all
/// ports (test/js/access.js) with what this one answered above.
pub fn keyboard_and_screen_reader_test() {
  let answers = fn(area) {
    let assert Ok(shown) = ffi.kv_get(kept_key <> area)
    #(area, ffi.unsafe_coerce(shown))
  }
  let dir = bench.folder("access", [])
  use <- bench.after_all(fn() { ffi.rm_rf(dir) })
  let file = dir <> "/answers.json"
  ffi.write_file_utf8(
    file,
    json.encode(obj([answers("studio"), answers("admin")])),
  )
  |> should.be_ok
  node(["test/js/access.mjs", file, "priv/ui"])
}

/// Cases of test/js/pages.js that look for a text, a table, a mail, a task or a role of the
/// app that Lyn for PHP tests them with.
const of_another_app = [
  "everyStudioView", "sectionsAPortDoesNotHave", "adminSaysWhatWentWrong",
  "roleAndGroupIdsComeBackAsTheyWere", "membersWhoAreNotListedStay",
  "pagesOfATable", "linksAreOnlyWebLinks", "aDemoRunsSomeonesCode",
  "activityWithData", "liveHub", "runNow", "runNowAndGoingElsewhere",
  "runsOfATask", "aMail", "aMailThatNeverSettles", "thePreviewHasTheFocus",
]

/// Those for apps with several databases: here an app has one, and Studio doesn't say
/// `db.connections`.
const of_several_databases = [
  "choosingAConnection", "withoutADefaultConnection", "sqlOnAConnection",
  "migrationsOnAnotherConnection", "aConnectionThatHangsOrFails",
  "connectionsThatCannotBeListed",
]

/// The checks of the pages that every port has (test/js/pages.js and activity.js, lyn-php's,
/// unchanged), clicked through with what this app answered above.
pub fn the_page_cases_of_every_port_test() {
  let answers = fn(area) {
    let assert Ok(shown) = ffi.kv_get(kept_key <> area)
    // (where a case doesn't say which of several answers it wants, it takes the first: the
    // same one in every Erlang)
    json.get_pairs(json.get(ffi.unsafe_coerce(shown), "answers"))
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  }
  // (they know a library by lyn-php's address)
  let of_studio =
    list.map(answers("studio"), fn(answer) {
      case answer.0 {
        "ui/remote?" <> _ -> #(
          "ui/remote?repo=lynjsx/php-components&branch=main",
          answer.1,
        )
        _ -> answer
      }
    })
  let dir = bench.folder("cases", [])
  use <- bench.after_all(fn() { ffi.rm_rf(dir) })
  let file = dir <> "/answers.json"
  ffi.write_file_utf8(
    file,
    json.encode(
      obj([#("studio", obj(of_studio)), #("admin", obj(answers("admin")))]),
    ),
  )
  |> should.be_ok
  let #(_, out) =
    bench.run("node", ["test/js/pages.js", "priv/ui", file], 120_000)
  let cases =
    string.split(out, "\n")
    |> list.filter_map(json.parse)
  let known = list.append(of_another_app, of_several_databases)
  let names = list.map(cases, json.get_str(_, "name", ""))
  // (also that none is left out here that isn't there any more)
  #(
    list.length(cases) > 70,
    list.filter(known, fn(n) { !list.contains(names, n) }),
  )
  |> should.equal(#(True, []))
  list.filter(cases, fn(c) {
    json.get(c, "ok") != JBool(True)
    && !list.contains(known, json.get_str(c, "name", ""))
  })
  |> should.equal([])
}

/// No database, queue, cache, `.env`, pages or components: every view answers, and looking
/// makes nothing.
pub fn an_empty_app_answers_too_test() {
  use b <- bench.with("contract-empty", [#("lyn.json", "{}")], fn(b) {
    app.enable_studio(b.app) |> should.be_ok
    app.enable_admin(b.app, "")
  })
  ffi.kv_del(kept_key)
  let answers =
    list.map(
      [
        "overview", "routes", "graph", "services", "middlewares",
        "impersonation", "db/tables", "migrations", "queue", "cache", "profiler",
        "ui/catalog", "diagnostics", "live", "schedules", "mail",
      ],
      fn(action) { #(action, studio(b, action, JNull)) },
    )
  let at = fn(action, path) {
    let assert Ok(answer) = list.key_find(answers, action)
    get(answer, path)
  }
  at("queue", "stats") |> should.equal(JNull)
  at("queue", "connected") |> should.equal(JBool(False))
  at("db/tables", "connected") |> should.equal(JBool(False))
  at("db/tables", "tables") |> should.equal(JArr([]))
  at("overview", "dbConnected") |> should.equal(JBool(False))
  at("overview", "env") |> should.equal(JArr([]))
  admin(b, "schema", JNull)
  admin(b, "rbac", JNull) |> get("dbAvailable") |> should.equal(JBool(False))
  // The pages of an app with nothing in it
  ui_kit.set_fetch(github)
  studio(b, "ui/remote?repo=someone/kit&branch=main", JNull)
  list.each(
    ["status_badge.lyngl", "status_badge.md", "status_badge.faq.md"],
    fn(f) {
      studio(
        b,
        "ui/remote/preview?file=" <> f <> "&repo=someone/kit&branch=" <> sha,
        JNull,
      )
    },
  )
  let docs = bench.admin(b, "docs", JNull)
  docs.0 |> should.equal(200)
  let said_of = fn(area_actions: List(String)) {
    obj(
      list.filter(kept(), fn(k) { list.contains(area_actions, k.0) })
      |> list.map(fn(k) { #(k.0, result.unwrap(json.parse(k.1), JNull)) }),
    )
  }
  let consoles = ["schema", "rbac"]
  smoke(
    b,
    obj([
      #(
        "studio",
        said_of(
          list.map(kept(), fn(k) { k.0 })
          |> list.filter(fn(a) { !list.contains(consoles, a) }),
        ),
      ),
      #("admin", json.set(said_of(consoles), "docs", docs.1)),
    ]),
  )
  ffi.list_dir(b.dir)
  |> result.unwrap([])
  |> list.filter(fn(name) { name != ".lyn-cache" && name != "smoke.json" })
  |> should.equal(["lyn.json"])
}
