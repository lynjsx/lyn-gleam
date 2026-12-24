//// A new app works from the first command: what `lyngl new` prints and writes, its
//// sign-in, and what the commands say when something is missing.

import bench
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import gleeunit/should
import lyn/app
import lyn/auth
import lyn/batteries
import lyn/crud
import lyn/db
import lyn/env
import lyn/ffi
import lyn/http
import lyn/json.{type JVal, JArr, JBool, JInt, JObj, JStr}
import lyn/permissions
import lyn/project
import lyn/testing

@external(erlang, "lyn_test_ffi", "command")
fn command(
  args: List(String),
  until: String,
  during: fn(String) -> Nil,
  ms: Int,
) -> #(Int, String)

fn lyngl(args: List(String)) -> #(Int, String) {
  command(args, "", fn(_) { Nil }, 60_000)
}

fn says(args: List(String), parts: List(String)) -> Nil {
  let #(code, out) = lyngl(args)
  list.each(parts, bench.contains(out, _))
  #(args, code) |> should.equal(#(args, 0))
}

fn fails(args: List(String), part: String) -> Nil {
  let #(code, out) = lyngl(args)
  bench.contains(out, part)
  #(args, code) |> should.equal(#(args, 1))
}

/// A folder outside the framework, for apps of this test.
fn with(test_it: fn(String) -> Nil) -> Nil {
  bench.clean()
  let dir = ffi.temporary_folder() <> "/lyn-gleam-first é-" <> bench_number()
  let assert Ok(_) = ffi.mkdir_p(dir)
  use <- bench.after_all(fn() {
    ffi.env_set("LYN_COMMAND", "")
    auth.reset()
    permissions.reset()
    bench.clean()
    batteries.schedule_reset()
    ffi.rm_rf(dir)
  })
  test_it(dir)
}

fn bench_number() -> String {
  int.to_string(ffi.now_ms())
}

fn read(path: String) -> String {
  result.unwrap(ffi.read_file_utf8(path), "(no file)")
}

fn names(dir: String) -> List(String) {
  result.unwrap(ffi.list_dir(dir), []) |> list.sort(string.compare)
}

fn started(dir: String) -> testing.TestClient {
  let id = app.create(dir)
  app.boot(id) |> should.equal(Ok(Nil))
  testing.client(id)
}

fn sign_up(tc: testing.TestClient, name: String, email: String) -> JVal {
  testing.rpc_result(tc, "sign_up", [
    JStr(name),
    JStr(email),
    JStr("long enough"),
  ])
}

fn ok(answer: JVal) -> Bool {
  json.get(answer, "ok") == JBool(True)
}

/// Every preset compiles, and its files are as they should be.
pub fn presets_test() {
  use dir <- with()
  list.each(
    [
      #("default", [], ["accounts.gleam", "boot.gleam"], 1),
      #("minimal", ["--minimal"], ["boot.gleam"], 0),
      #("api", ["--api"], ["boot.gleam", "items.gleam"], 1),
      #(
        "saas",
        ["--preset=saas"],
        ["accounts.gleam", "boot.gleam", "projects.gleam"],
        2,
      ),
    ],
    fn(preset) {
      let root = dir <> "/" <> preset.0
      says(["new", root, ..preset.1], ["Made " <> root])
      names(root <> "/src") |> should.equal(preset.2)
      list.filter(names(root <> "/database/migrations"), string.ends_with(
        _,
        ".sql",
      ))
      |> list.length
      |> should.equal(preset.3)
      ffi.file_mode(root <> "/.env") |> should.equal(Ok(0o600))
      bench.contains(read(root <> "/.gitignore"), "/dist/\n")
      says(["check", root], ["0 errors"])
      // nothing of the starters' own marks is left
      list.each(ffi.walk_files(root), fn(f) {
        #(f, string.contains(read(f), "{{")) |> should.equal(#(f, False))
      })
    },
  )
  fails(
    ["new", dir <> "/x", "--preset=blog"],
    "There is no preset blog; there are default, minimal, api, saas",
  )
  fails(
    ["new", dir <> "/x", "--blog"],
    "There is no option --blog for new; it has --ext, --preset, --minimal, --api, --saas (see lyngl help)",
  )
  fails(["new", dir <> "/x", "--api", "--saas"], "Take one preset: api or saas")
  ffi.file_exists(dir <> "/x") |> should.be_false
}

/// Only an empty folder is filled; a repository without files is one.
pub fn a_folder_with_git_test() {
  use dir <- with()
  let assert Ok(_) = ffi.mkdir_p(dir <> "/repo/.git")
  says(["new", dir <> "/repo", "--minimal"], ["  lyn.json\n"])
  fails(["new", dir <> "/repo", "--minimal"], "isn't empty")
}

/// The command is printed as it can be typed, as one word for a shell.
pub fn the_next_steps_test() {
  use dir <- with()
  ffi.env_set("LYN_COMMAND", "/opt/it's here/bin/lyngl")
  says(["new", dir <> "/a"], [
    "Next:\n  cd '"
      <> dir
      <> "/a'\n  '/opt/it'\\''s here/bin/lyngl' migrate\n  '/opt/it'\\''s here/bin/lyngl' dev\n",
    "http://127.0.0.1:8080/register",
    "http://127.0.0.1:8080/_lyn/studio",
  ])
}

/// Sign-up, sign-in, sign-out, and that the answers tell nothing about accounts.
pub fn sign_in_test() {
  use dir <- with()
  let root = dir <> "/shop"
  says(["new", root], [])
  says(["migrate", root], ["_create_users"])
  let ann = started(root)
  let home = testing.get(ann, "/")
  bench.contains(testing.body_str(home), "<title>Shop</title>")
  bench.contains(testing.body_str(home), "/register")
  let gate = testing.get(ann, "/dashboard")
  gate.status |> should.equal(302)
  string.starts_with(http.response_header(gate, "Location"), "/login")
  |> should.be_true
  ok(sign_up(ann, " Ann ", "Ann@Example.com ")) |> should.be_true
  bench.contains(
    testing.body_str(testing.get(ann, "/dashboard")),
    "ann@example.com",
  )
  db.scalar_str("SELECT role FROM users", [], "") |> should.equal("member")
  let hash = db.scalar_str("SELECT password_hash FROM users", [], "")
  string.contains(hash, "long enough") |> should.be_false
  testing.rpc_result(ann, "sign_out", []) |> should.equal(JBool(True))
  testing.get(ann, "/dashboard").status |> should.equal(302)

  let other = testing.with_remote_addr(testing.client(ann.app_id), "10.0.0.7")
  // the same address again: no account, and the first one stays as it is
  ok(sign_up(other, "Eve", "ANN@example.com")) |> should.be_false
  db.scalar_int("SELECT COUNT(*) FROM users", [], 0) |> should.equal(1)
  let try = fn(email, password) {
    testing.rpc_result(other, "sign_in", [JStr(email), JStr(password)])
  }
  let wrong = try("ann@example.com", "wrong wrong")
  ok(wrong) |> should.be_false
  try("nobody@example.com", "wrong wrong") |> should.equal(wrong)
  ok(try(" ann@EXAMPLE.com", "long enough")) |> should.be_true
  testing.get(other, "/dashboard").status |> should.equal(200)
  // an account that is gone is signed out at once
  let assert Ok(_) = db.execute("DELETE FROM users", [])
  testing.get(other, "/dashboard").status |> should.equal(302)

  let third = testing.with_remote_addr(testing.client(ann.app_id), "10.0.0.8")
  list.each(
    [
      #("", "a@b.co", "long enough"),
      #("Al", "no address", "long enough"),
      #("Al", "a@b.co", "short"),
      #("Al", "a@b.co", string.repeat("x", 1001)),
    ],
    fn(t) {
      ok(
        testing.rpc_result(third, "sign_up", [JStr(t.0), JStr(t.1), JStr(t.2)]),
      )
      |> should.be_false
    },
  )
  // too many tries for one account, wherever they come from
  list.each(list.repeat(Nil, 5), fn(_) {
    testing.rpc_result(third, "sign_in", [JStr("b@b.co"), JStr("wrong wrong")])
  })
  let fourth = testing.with_remote_addr(testing.client(ann.app_id), "10.0.0.9")
  json.get_str(
    testing.rpc_result(fourth, "sign_in", [JStr("b@b.co"), JStr("wrong wrong")]),
    "message",
    "",
  )
  |> should.equal("Too many tries. Please wait a minute")
}

/// Everybody sees and changes their own projects and account only.
pub fn saas_test() {
  use dir <- with()
  let root = dir <> "/saas"
  says(["new", root, "--saas"], [])
  says(["migrate", root], ["_create_users, ", "_create_projects"])
  let ann = started(root)
  let bob = testing.client(ann.app_id)
  list.each(["/projects", "/settings"], fn(path) {
    testing.get(ann, path).status |> should.equal(302)
  })
  list.each(
    [
      #("add_project", [JStr("x"), JStr("free")]),
      #("remove_project", [JInt(1)]),
      #("save_name", [JStr("x")]),
      #("save_password", [JStr("x"), JStr("long enough")]),
    ],
    fn(c) { testing.rpc(ann, c.0, c.1).status |> should.equal(401) },
  )
  ok(sign_up(ann, "Ann", "ann@example.com")) |> should.be_true
  ok(sign_up(bob, "Bob", "bob@example.com")) |> should.be_true
  let rows = fn(answer) { json.as_list(json.get(answer, "rows")) }
  let assert [hers] =
    rows(testing.rpc_result(ann, "add_project", [JStr(" Tea "), JStr("pro")]))
  json.get_str(hers, "name", "") |> should.equal("Tea")
  rows(testing.rpc_result(bob, "remove_project", [json.get(hers, "id")]))
  |> should.equal([])
  db.scalar_int("SELECT COUNT(*) FROM projects", [], 0) |> should.equal(1)
  string.contains(testing.body_str(testing.get(bob, "/projects")), "Tea")
  |> should.be_false
  bench.contains(testing.body_str(testing.get(ann, "/projects")), "Tea")
  testing.rpc_result(ann, "add_project", [JStr("x"), JStr("gold")])
  |> json.get_str("error", "")
  |> should.equal("The plan is free or pro")
  testing.rpc_result(ann, "add_project", [JStr(" "), JStr("pro")])
  |> json.get_str("error", "")
  |> should.equal("Give a name of at most 120 characters")
  rows(testing.rpc_result(ann, "remove_project", [json.get(hers, "id")]))
  |> should.equal([])

  ok(testing.rpc_result(ann, "save_name", [JStr("Anna")])) |> should.be_true
  ok(testing.rpc_result(ann, "save_name", [JStr("")])) |> should.be_false
  db.query("SELECT name FROM users ORDER BY id", [])
  |> should.equal(
    Ok([JObj([#("name", JStr("Anna"))]), JObj([#("name", JStr("Bob"))])]),
  )
  let change = fn(old, new) {
    ok(testing.rpc_result(ann, "save_password", [JStr(old), JStr(new)]))
  }
  change("wrong", "another one") |> should.be_false
  change("long enough", "short") |> should.be_false
  change("long enough", "another one") |> should.be_true
}

/// The forms, in a browser: what they send, where they go, and what they say.
pub fn forms_test() {
  use dir <- with()
  let root = dir <> "/forms"
  says(["new", root, "--saas"], [])
  says(["migrate", root], [])
  let ann = started(root)
  let nobody = testing.client(ann.app_id)
  ok(sign_up(ann, "Ann", "ann@example.com")) |> should.be_true
  let submit = fn(tc, path, name, fill: List(String), answer: JVal) {
    let assert Ok(said) =
      testing.browser_eval(
        [#(path, testing.get(tc, path)), #("/dashboard", testing.get(tc, "/"))],
        path,
        [#(name, answer)],
        "const sent = [];
        const fetched = global.fetch;
        global.fetch = (url, o) => { if (o && o.body) sent.push(JSON.parse(o.body)); return fetched(url, o); };
        const inputs = [...document.querySelectorAll('form')[0].querySelectorAll('input')];
        for (const [i, v] of " <> json.encode(JArr(list.map(fill, JStr))) <> ".entries()) { inputs[i].value = v; inputs[i].dispatchEvent({ type: 'input', bubbles: true, preventDefault() {} }); await settle(5); }
        document.querySelectorAll('form')[0].dispatchEvent({ type: 'submit', bubbles: true, cancelable: true, preventDefault() {} });
        await settle(20);
        return { sent: sent.map((s) => s.args), at: b.fullLoads, text: document.body.textContent };",
      )
    json.get(said, "errors") |> should.equal(JArr([]))
    json.encode(json.get(said, "result"))
  }
  let yes = fn(message) {
    JObj([#("ok", JBool(True)), #("message", JStr(message))])
  }
  let no =
    JObj([#("ok", JBool(False)), #("message", JStr("Wrong email or password"))])
  let up =
    submit(
      nobody,
      "/register",
      "sign_up",
      ["Al", "a@b.co", "long enough"],
      yes(""),
    )
  bench.contains(up, "[[\"Al\",\"a@b.co\",\"long enough\"]]")
  bench.contains(up, "/dashboard\"]")
  let in = submit(nobody, "/login", "sign_in", ["a@b.co", "wrong"], no)
  bench.contains(in, "[[\"a@b.co\",\"wrong\"]]")
  bench.contains(in, "\"at\":[]")
  bench.contains(in, "Wrong email or password")
  let tea =
    JObj([
      #("id", JInt(1)),
      #("name", JStr("Tea house")),
      #("plan", JStr("free")),
    ])
  submit(
    ann,
    "/projects",
    "add_project",
    ["Tea"],
    JObj([#("rows", JArr([tea])), #("error", JStr(""))]),
  )
  |> bench.contains("Tea house")
  submit(ann, "/settings", "save_name", ["Alma"], yes("Saved"))
  |> bench.contains("Saved")
}

pub fn api_test() {
  use dir <- with()
  let root = dir <> "/api"
  says(["new", root, "--api"], [])
  let before = started(root)
  // (without `migrate` there is no table: an error, and no trace of the database in it)
  testing.get(before, "/api/items").status |> should.equal(500)
  says(["migrate", root], ["_create_items"])
  let tc = started(root)
  testing.get(tc, "/").status |> should.equal(200)
  let made = testing.post_json(tc, "/api/items", JObj([#("name", JStr("Tea"))]))
  made.status |> should.equal(201)
  testing.get(tc, "/api/items/1").status |> should.equal(200)
  testing.get(tc, "/api/items/2").status |> should.equal(404)
  bench.contains(testing.body_str(testing.get(tc, "/api/items")), "\"Tea\"")
  list.each([JObj([]), JObj([#("name", JInt(3))]), JArr([])], fn(body) {
    testing.post_json(tc, "/api/items", body).status |> should.equal(422)
  })
}

/// make:crud says who may open the page, and both ways in that it prints work.
pub fn the_way_in_test() {
  use dir <- with()
  let root = dir <> "/shop"
  says(["new", root], [])
  says(["make:crud", "LogEntry", "title:string", "price:float", root], [
    "Next:\n  lyngl migrate\n  lyngl dev\nThen open http://127.0.0.1:8080/log-entries",
    "Only accounts with the permission log_entries.manage may open the page",
    "sign up at http://127.0.0.1:8080/register",
    "  UPDATE users SET role = 'admin' WHERE email = 'you@example.com'",
    "  permissions.define_role(\"member\", [\"log_entries.manage\"])",
  ])
  // the table waits for its migration: no second one
  fails(
    ["make:crud", "LogEntry", "title:string", "--force", root],
    "hasn't run",
  )
  says(["migrate", root], ["_create_users, ", "_create_log_entries"])
  let ann = started(root)
  let gate = testing.get(ann, "/log-entries")
  gate.status |> should.equal(302)
  string.starts_with(http.response_header(gate, "Location"), "/login")
  |> should.be_true
  ok(sign_up(ann, "Ann", "you@example.com")) |> should.be_true
  testing.get(ann, "/log-entries").status |> should.equal(403)
  testing.rpc(ann, "list_log_entries", [JObj([])]).status |> should.equal(403)
  let assert Ok(_) =
    db.execute(
      "UPDATE users SET role = 'admin' WHERE email = 'you@example.com'",
      [],
    )
  testing.get(ann, "/log-entries").status |> should.equal(200)
  testing.rpc(ann, "list_log_entries", [JObj([])]).status |> should.equal(200)
  let assert Ok(_) = db.execute("UPDATE users SET role = 'member'", [])
  permissions.define_role("member", ["log_entries.manage"])
  testing.get(ann, "/log-entries").status |> should.equal(200)

  // accounts: no line that lets everybody in
  let #(code, out) = lyngl(["make:crud", "User", root])
  code |> should.equal(0)
  bench.contains(out, "users.manage")
  string.contains(out, "define_role(\"member\"") |> should.be_false
  testing.get(started(root), "/users").status |> should.equal(302)
}

pub fn a_public_page_test() {
  use dir <- with()
  let root = dir <> "/shop"
  says(["new", root, "--minimal"], [])
  says(["make:crud", "Tea", "--fields=name:string", root], [
    "This app has no page /login yet",
    "--public --force",
  ])
  says(["migrate", root], ["_create_teas"])
  says(["make:crud", "Tea", "--public", "--force", root], [
    "Everybody may open the page and change its rows",
  ])
  let tc = started(root)
  testing.get(tc, "/teas").status |> should.equal(200)
  testing.rpc(tc, "list_teas", [JObj([])]).status |> should.equal(200)
  fails(["make:crud", "Cup", "--public", "--auth", root], "take one of them")
  fails(
    ["make:crud", "Cup", "--fields", "a:strnig", root],
    "\"strnig\" isn't a type",
  )
  fails(
    ["make:crud", "Cup", "--fields", "a:string:lots", root],
    "something else than :nullable",
  )
  ffi.file_exists(root <> "/ui/pages/cups.lyngl") |> should.be_false
}

/// One line, and nothing is written.
pub fn refusals_test() {
  use dir <- with()
  let empty = dir <> "/empty"
  let assert Ok(_) = ffi.mkdir_p(empty)
  list.each(
    [
      ["check"],
      ["dev"],
      ["serve"],
      ["build"],
      ["migrate"],
      ["migrate:status"],
      ["migrate:rollback"],
      ["make:page", "X"],
      ["make:component", "X"],
      ["make:crud", "X"],
      ["make:migration", "x"],
      ["make:model", "X"],
      ["ui:add", "Card"],
      ["queue:work"],
      ["queue:failed"],
      ["schedule:list"],
    ],
    fn(args) {
      fails(
        list.append(args, [empty]),
        "There is no lyn.json in "
          <> ffi.realpath(empty)
          <> " or above: lyngl new my-app makes an app",
      )
    },
  )
  names(empty) |> should.equal([])
  fails(
    ["check", "--prod", empty],
    "There is no option --prod for check, it has none (see lyngl help)",
  )
  fails(
    ["dev", "--prot", "3", empty],
    "There is no option --prot for dev; it has --host, --port",
  )
  fails(["check", empty, "more"], "check takes less than this")
  says(["check", "--help"], ["make:crud Name"])
}

/// In a folder below the app's, commands work on the app.
pub fn below_the_app_test() {
  use dir <- with()
  let root = dir <> "/app"
  says(["new", root, "--minimal"], [])
  let assert Ok(_) = ffi.mkdir_p(root <> "/docs/more")
  says(["make:page", "Prices", root <> "/docs/more"], ["/ui/pages/prices.lyngl"])
  ffi.is_file(root <> "/ui/pages/prices.lyngl") |> should.be_true
}

/// Migrations run in the order in which they were made, also within a second.
pub fn the_order_of_migrations_test() {
  use dir <- with()
  let root = dir <> "/app"
  says(["new", root, "--minimal"], [])
  list.each(["zebra", "apple", "mango"], fn(n) {
    says(["make:migration", n, root], [])
  })
  let made =
    names(root <> "/database/migrations")
    |> list.filter(string.ends_with(_, ".sql"))
  list.map(made, string.drop_start(_, 18))
  |> should.equal(["zebra.sql", "apple.sql", "mango.sql"])
  // those of an older version come first, and a time ahead of the clock counts
  let older = "20261219_104500_a.sql"
  ffi.migration_time(["2099_12_31_235959_x.sql", older, "notes.txt"])
  |> should.equal("2100_01_01_000000")
  ffi.migration_time(["2099_02_31_000000_x.sql"])
  |> should.equal("2099_02_28_000001")
  string.compare(older, crud.migration_name(root, "b"))
  |> should.equal(string.compare("a", "b"))
}

pub fn lists_that_are_empty_test() {
  use dir <- with()
  let root = dir <> "/app"
  says(["new", root, "--minimal"], [])
  says(["schedule:list", root], ["No scheduled tasks"])
  says(["schedule:run", "--all", root], ["No scheduled tasks"])
  says(["migrate:status", root], ["There are no migrations"])
  says(["queue:status", root], [])
  says(["queue:failed", root], ["No failed jobs"])
  let assert Ok(_) =
    db.execute(
      "INSERT INTO _lyn_jobs (name, payload, attempts, status, last_error, available_at, created_at) VALUES ('mail', '{}', 3, 'failed', 'no route', 0, 0)",
      [],
    )
  says(["queue:failed", root], ["1  default  mail (attempts: 3): no route"])
  fails(
    ["ui:add", root],
    "Say which component, or --all: lyngl ui:list shows them",
  )
  says(["ui:add", "--all", root], ["datatable.lyngl", "toast.lyngl"])
  says(["ui:add", "--all", root], ["Every component is there already"])
  says(["check", root], ["0 errors"])
}

/// The guide's first page and its Gleam module, word by word, in a new app; the app's own
/// tests still pass.
pub fn the_guide_test() {
  use dir <- with()
  let root = dir <> "/hello"
  says(["new", root], [])
  let guide = read("docs/getting-started.md")
  let sample = fn(name) {
    let assert Ok(#(_, rest)) = string.split_once(guide, "// " <> name <> "\n")
    let assert Ok(#(code, _)) = string.split_once(rest, "\n```")
    ffi.write_file_utf8(root <> "/" <> name, code) |> should.be_ok
  }
  sample("ui/pages/index.lyngl")
  sample("ui/pages/teas.lyngl")
  sample("src/teas.gleam")
  let boot = root <> "/src/boot.gleam"
  let text =
    read(boot)
    |> string.replace("\nimport accounts\n", "\nimport teas\nimport accounts\n")
    |> string.replace(
      "-> Nil {\n  accounts",
      "-> Nil {\n  teas.register()\n  accounts",
    )
  bench.contains(text, "teas.register()")
  ffi.write_file_utf8(boot, text) |> should.be_ok
  says(["check", root], ["0 errors"])
  says(["migrate", root], [])
  let tc = started(root)
  bench.contains(testing.body_str(testing.get(tc, "/")), "Add one")
  bench.contains(testing.body_str(testing.get(tc, "/teas")), "Sencha")
  testing.rpc_result(tc, "greet", [JStr("")])
  |> should.equal(JStr("Hello from the server"))
  says(["test", root], ["The tests passed"])
}

/// A page without a title has the name of lyn.json, of .env, or of the folder.
pub fn the_title_test() {
  use dir <- with()
  let root = dir <> "/tea house"
  bench.write(root, [
    #(
      "ui/pages/index.lyngl",
      "module a\n\npub fn Home() {\n  return <p>x</p>\n}\n",
    ),
  ])
  let title = fn() {
    let html = testing.body_str(testing.get(started(root), "/"))
    let assert Ok(#(_, rest)) = string.split_once(html, "<title>")
    let assert Ok(#(title, _)) = string.split_once(rest, "</title>")
    title
  }
  env.unset_var("APP_NAME")
  title() |> should.equal("tea house")
  env.set_var("APP_NAME", "Teas & more")
  title() |> should.equal("Teas &amp; more")
  bench.write(root, [#("lyn.json", "{\"name\": \"Shop\"}")])
  title() |> should.equal("Shop")
  env.unset_var("APP_NAME")
  project.load_config(root).name |> should.equal("Shop")
}

@external(erlang, "lyn_test_ffi", "run")
fn run(program: String, args: List(String), ms: Int) -> #(Int, String)

/// bin/lyngl through a link, by its name on the PATH, and without what it needs.
pub fn the_launcher_test() {
  use dir <- with()
  let bin = ffi.cwd() <> "/bin/lyngl"
  let assert Ok(_) = ffi.mkdir_p(dir <> "/bin")
  let link = dir <> "/bin/lyngl"
  ffi.run_in(dir, "ln", ["-s", bin, link]).0 |> should.equal(0)
  let path = result.unwrap(ffi.env_get("PATH"), "")
  let shell = fn(path, text) {
    run("/bin/bash", ["-c", "export PATH='" <> path <> "'; " <> text], 60_000)
  }
  let #(code, out) =
    shell(path, "'" <> link <> "' new '" <> dir <> "/a' --minimal")
  code |> should.equal(0)
  bench.contains(out, "\n  " <> bin <> " dev\n")
  let #(_, out) =
    shell(dir <> "/bin:" <> path, "lyngl new '" <> dir <> "/b' --minimal")
  bench.contains(out, "\n  lyngl dev\n")
  let #(code, out) = shell("/usr/bin:/bin", "'" <> bin <> "' version")
  case
    ffi.run_in(dir, "/bin/sh", ["-c", "PATH=/usr/bin:/bin command -v erl"]).0
  {
    0 -> Nil
    _ -> {
      code |> should.equal(1)
      bench.contains(
        out,
        "lyngl: Lyn Gleam needs Erlang/OTP 27 or newer, and erl isn't there.\n  Ubuntu: sudo ",
      )
    }
  }
}
