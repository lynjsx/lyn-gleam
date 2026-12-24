//// Each command of `lyngl`, run in this program: what it prints, what it writes, and
//// what it says when it can't. (`bin/lyngl` itself: cli_test and server_test.)

import bench
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import gleeunit/should
import lyn/app
import lyn/auth
import lyn/batteries
import lyn/config
import lyn/db
import lyn/env
import lyn/ffi
import lyn/json.{JInt, JNull}
import lyn/project

@external(erlang, "lyn_test_ffi", "command")
fn command(
  args: List(String),
  until: String,
  during: fn(String) -> Nil,
  ms: Int,
) -> #(Int, String)

@external(erlang, "lyn_test_ffi", "stop_listening")
fn stop_listening(port: Int) -> Nil

@external(erlang, "lyn_service_ffi", "get")
fn http_get(
  url: String,
  headers: List(#(String, String)),
) -> Result(#(Int, BitArray), String)

fn lyngl(args: List(String)) -> #(Int, String) {
  command(args, "", fn(_) { Nil }, 45_000)
}

/// The command works and prints this.
fn says(args: List(String), parts: List(String)) -> Nil {
  let #(code, out) = lyngl(args)
  list.each(parts, bench.contains(out, _))
  #(args, code) |> should.equal(#(args, 0))
}

/// The command fails with this message.
fn fails(args: List(String), part: String) -> Nil {
  let #(code, out) = lyngl(args)
  bench.contains(out, part)
  #(args, code) |> should.equal(#(args, 1))
}

fn with(files: List(#(String, String)), test_it: fn(String) -> Nil) -> Nil {
  bench.clean()
  let dir = bench.folder("command é", files)
  use <- bench.after_all(fn() {
    bench.clean()
    batteries.schedule_reset()
    ffi.rm_rf(dir)
  })
  test_it(dir)
}

fn read(path: String) -> String {
  result.unwrap(ffi.read_file_utf8(path), "(no file)")
}

const with_database = "{\"database\": \"database/app.sqlite\"}"

const home = "module app/pages\n\npub fn Home() {\n  return <p>home é</p>\n}\n"

pub fn help_and_version_test() {
  list.each([[], ["help"], ["--help"], ["-h"]], fn(args) {
    says(args, ["lyngl: the command line of lyn-gleam", "migrate:status"])
  })
  list.each(["version", "--version", "-v"], fn(a) {
    says([a], ["lyn-gleam " <> batteries.version])
  })
  fails(["nope"], "There is no command nope (see lyngl help)")
  fails(["new"], "Say how the folder is called: lyngl new my-app")
  list.each(
    [
      "make:page", "make:component", "make:crud", "make:migration", "make:model",
      "ui:export", "ui:install",
    ],
    fn(c) { fails([c], c <> " needs a name") },
  )
  says(["ui:list"], ["DataTable", "VirtualList"])
  says(["service:keygen"], ["\"Ed25519\"", "private_key"])
}

/// Every command that works on a project: the folder isn't there, and lyn.json is wrong.
pub fn no_project_test() {
  use dir <- with([#("lyn.json", "{\"port\": \"many\"")])
  let gone = dir <> "/gone"
  list.each(
    [
      ["check"],
      ["list"],
      ["build"],
      ["dev"],
      ["serve"],
      ["migrate"],
      ["migrate:status"],
      ["queue:work"],
      ["schedule:run"],
      ["split:plan"],
      ["make:page", "X"],
      ["ui:add", "Card"],
    ],
    fn(args) { fails(list.append(args, [gone]), "There is no folder " <> gone) },
  )
  list.each(
    [
      ["check"],
      ["build"],
      ["list"],
      ["serve"],
      ["dev"],
      ["migrate"],
      ["make:component", "X"],
      ["make:model", "X"],
    ],
    fn(args) { fails(list.append(args, [dir]), "lyn.json") },
  )
}

pub fn checking_and_listing_test() {
  use dir <- with([
    #("ui/pages/index.lyngl", home),
    #(
      "ui/components/hello.lyngl",
      "module app/components\n\n/// @Server\npub fn cmd_hello(name: String) -> String {\n  return name\n}\n\n/// @Server\n/// @Service(\"billing\")\npub fn cmd_pay() -> Int {\n  return 1\n}\n",
    ),
  ])
  says(["check", dir], ["OK: Checked 2 source files (1 components), 0 errors."])
  says(["list", dir], ["PAGE  / -> ", "=== Endpoints (", "RPC   cmd_hello"])
  says(["split:plan", dir], ["[monolith]", "[billing] cmd_pay"])
  says(["build", dir], ["Built 1 pages into " <> dir <> "/.lyn-cache"])
  bench.write(dir, [
    #("ui/pages/bad.lyngl", "pub fn Bad() {\n  return <p>\n}\n"),
  ])
  fails(["check", dir], "ui/pages/bad.lyngl:")
  fails(["build", dir], "The app didn't start: ")
  fails(["list", dir], "ui/pages/bad.lyngl:")
}

pub fn migrations_from_the_command_line_test() {
  use dir <- with([#("lyn.json", with_database)])
  let is = fn(args, part) { says(list.append(args, [dir]), [part]) }
  is(["migrate"], "Nothing to do")
  is(["migrate:status"], "There are no migrations")
  is(["make:migration", "Cups"], "Created " <> dir <> "/database/migrations/")
  let assert Ok(files) = ffi.list_dir(dir <> "/database/migrations")
  let assert [file] = list.filter(files, string.ends_with(_, "_cups.sql"))
  let name = string.drop_end(file, 4)
  is(["migrate:status"], "waits        " <> name)
  is(["migrate"], "Migrated: " <> name)
  is(["migrate:status"], "ran, batch 1  " <> name)
  is(["migrate"], "Nothing to do")
  is(["migrate:rollback"], "Undone: " <> name)
  is(["migrate:rollback"], "Nothing to do")
  bench.write(dir, [#("database/migrations/9_bad.sql", "CREATE TABL x;")])
  fails(["migrate", dir], "syntax error")
  fails(["make:migration", "../x", dir], "isn't a name")
}

pub fn no_database_test() {
  use dir <- with([#("ui/pages/index.lyngl", home)])
  list.each(
    [
      "migrate", "migrate:rollback", "migrate:status", "queue:status",
      "queue:work",
    ],
    fn(c) { fails([c, dir], "This app has no database") },
  )
  // One that can't be opened
  bench.write(dir, [
    #("lyn.json", "{\"database\": \"plain.txt/app.sqlite\"}"),
    #("plain.txt", "a file"),
  ])
  let #(code, _) = lyngl(["migrate", dir])
  code |> should.equal(1)
}

pub fn jobs_and_tasks_from_the_command_line_test() {
  use dir <- with([#("lyn.json", with_database)])
  db.connect(dir <> "/database/app.sqlite") |> should.be_ok
  batteries.queue_register("cmd_job", fn(_, _) { Ok(JNull) })
  let add = fn(queue) {
    batteries.queue_dispatch("cmd_job", JNull, queue, 0, "") |> should.be_ok
  }
  add("default")
  add("reports")
  says(["queue:status", dir], ["\"pending\":2"])
  says(["queue:work", "--once", dir], ["Ran 1 job(s)"])
  says(["queue:work", "--queue=reports, mail", "--once", dir], ["Ran 1 job(s)"])
  says(["queue:status", dir], ["\"completed\":2"])
  // Without --once it goes on: a job that comes later runs too
  let #(code, _) =
    command(
      ["queue:work", "--queue", "later", dir],
      "Waiting for jobs in later",
      fn(_) {
        add("later")
        until(fn() {
          json.get(batteries.queue_status(), "completed") == JInt(3)
        })
      },
      20_000,
    )
  code |> should.equal(-1)

  batteries.schedule_call("cmd_now", "* * * * *", "Each minute é", fn() { Nil })
  batteries.schedule_call("cmd_never", "0 0 30 2 *", "", fn() { Nil })
  says(["schedule:list", dir], ["* * * * *", "cmd_now  Each minute é"])
  says(["schedule:run", "--all", dir], ["Ran 2 task(s)"])
  says(["schedule:run", dir], ["cmd_now"])
  batteries.schedule_reset()
  batteries.schedule_call("cmd_never", "0 0 30 2 *", "", fn() { Nil })
  says(["schedule:run", dir], ["No task is due this minute"])
  // One that fails: the command says so to whoever started it (cron sends a mail then)
  batteries.schedule_call("cmd_bad", "* * * * *", "", fn() { panic as "no" })
  batteries.schedule_call("cmd_odd", "wat", "", fn() { Nil })
  says(["schedule:list", dir], [
    "cmd_odd",
    "Never runs: \"wat\" isn't a cron time",
  ])
  fails(["schedule:run", dir], "Failed: cmd_bad, cmd_odd")
  fails(["schedule:run", "--all", dir], "Failed: cmd_bad")
  let #(code, _) =
    command(["schedule:work", dir], "at their times", fn(_) { Nil }, 20_000)
  code |> should.equal(-1)
}

fn until(done: fn() -> Bool) -> Nil {
  until_within(done, 200)
}

fn until_within(done: fn() -> Bool, tries: Int) -> Nil {
  case done(), tries {
    True, _ -> Nil
    _, 0 -> panic as "it didn't happen"
    _, _ -> {
      ffi.sleep_ms(50)
      until_within(done, tries - 1)
    }
  }
}

pub fn new_files_test() {
  use dir <- with([#("lyn.json", with_database)])
  let made = fn(args, file) {
    says(list.append(args, [dir]), ["Created " <> dir <> "/" <> file])
  }
  made(["make:page", "orders"], "ui/pages/orders.lyngl")
  bench.contains(read(dir <> "/ui/pages/orders.lyngl"), "pub fn Orders()")
  made(["make:component", "Panel"], "ui/components/panel.lyngl")
  made(["make:model", "Cup"], "src/models/cup.gleam")
  made(["ui:add", "Card"], "ui/components/card.lyngl")
  fails(["ui:add", "Card", dir], "already exists")
  made(["ui:add", "Card", "--force"], "ui/components/card.lyngl")
  fails(["make:page", "orders", dir], "is there already")
  list.each(["1x", "a b", "é", "x;y", "../../x"], fn(name) {
    fails(["make:page", name, dir], "isn't a name")
  })
  // A table that isn't there yet comes with its migration
  let #(code, out) =
    lyngl(["make:crud", "Tea", "--fields", "name:string,price:float", dir])
  code |> should.equal(0)
  list.each(
    [
      "ui/pages/", "_create_teas.sql",
      "Next:\n  lyngl migrate\n  lyngl dev\nThen open http://127.0.0.1:8080/teas",
      ".manage",
    ],
    bench.contains(out, _),
  )
  says(["migrate", dir], ["Migrated: "])
  let #(code, out) = lyngl(["make:crud", "Tea", "--force", "--virtual", dir])
  code |> should.equal(0)
  bench.contains(
    out,
    "Next:\n  lyngl dev\nThen open http://127.0.0.1:8080/teas",
  )
  fails(["make:crud", "Tea", dir], "is there already")
  fails(["make:crud", "Pot", "--fields", "a:nope", dir], "nope")
  says(["check", dir], ["0 errors"])
  // Where a project has no pages, no page is made
  bench.write(dir, [#("lyn.json", "{\"pages\": false}")])
  fails(["make:page", "more", dir], "\"pages\": false")
  // A file where the folder should be
  bench.write(dir, [#("lyn.json", "{\"components\": \"lyn.json/x\"}")])
  let #(code, _) = lyngl(["make:component", "Other", dir])
  code |> should.equal(1)
}

pub fn sharing_components_test() {
  use dir <- with([#("ui/components/a.txt", "")])
  let file = dir <> "/tile.lyngl"
  bench.write(dir, [
    #(
      "tile.lyngl",
      "module x\n\npub fn Tile(title: String) {\n  return <b>{title}</b>\n}\n",
    ),
  ])
  says(["ui:export", file, "--name", "Big Tile", "--tags=a, b"], [
    "Created " <> dir <> "/tile.lyn-ui.json",
  ])
  let assert Ok(bundle) = json.parse(read(dir <> "/tile.lyn-ui.json"))
  json.get_str(bundle, "name", "") |> should.equal("Big Tile")
  list.length(json.get_arr(bundle, "tags")) |> should.equal(2)
  let out = dir <> "/out/other.lyn-ui.json"
  says(["ui:export", file, "--out", out], ["Created " <> out])
  says(["ui:install", dir <> "/tile.lyn-ui.json", dir], [
    "Created " <> dir <> "/ui/components/big_tile.lyngl",
  ])
  fails(["ui:install", dir <> "/tile.lyn-ui.json", dir], "already exists")
  fails(["ui:install", dir <> "/gone.json", dir], "gone.json: ")
  fails(["ui:install", file, dir], "not a JSON object")
  fails(["ui:export", dir <> "/gone.lyngl"], "no such file")
  fails(["ui:export", file, "--out", file <> "/x"], file <> "/x: ")
}

/// A new project in an empty folder, or one that isn't there; not among other files.
pub fn a_new_project_test() {
  use dir <- with([#("full/mine.txt", "mine"), #("file", "x")])
  ffi.mkdir_p(dir <> "/empty") |> should.be_ok
  says(["new", dir <> "/empty"], [
    "Next:\n  cd '" <> dir <> "/empty'\n  lyngl migrate\n  lyngl dev\n",
  ])
  let shop = dir <> "/my café-shop 2"
  says(["new", shop], ["Made " <> shop, "  lyn.json\n", "  .env\n"])
  let cfg = config.load(shop)
  cfg.name |> should.equal("My Café Shop 2")
  config.check(cfg) |> should.equal(Ok(Nil))
  bench.contains(read(shop <> "/gleam.toml"), "name = \"my_caf_shop_2_app\"")
  ffi.file_mode(shop <> "/.env") |> should.equal(Ok(0o600))
  project.check(project.load_config(shop)) |> result.is_ok |> should.be_true
  fails(["new", dir <> "/full"], "isn't empty")
  read(dir <> "/full/mine.txt") |> should.equal("mine")
  ffi.list_dir(dir <> "/full") |> should.equal(Ok(["mine.txt"]))
  fails(["new", dir <> "/file"], "is a file")
  fails(["new", dir <> "/file/x"], dir <> "/file/x")
  // A second time: there is a project now
  fails(["new", shop], "isn't empty")
}

fn port_of(printed: String) -> Int {
  let assert Ok(#(_, rest)) =
    string.split_once(printed, "listening on http://127.0.0.1:")
  let assert Ok(#(port, _)) = string.split_once(rest, " ")
  let assert Ok(n) = int.parse(port)
  n
}

/// Starts a server with the command, asks it, and stops it.
fn serving(
  args: List(String),
  ask: fn(String, fn(String) -> Int) -> Nil,
) -> Nil {
  let #(code, out) =
    command(
      args,
      ")\n",
      fn(printed) {
        let port = port_of(printed)
        use <- bench.after_all(fn() { stop_listening(port) })
        ask(printed, fn(path) {
          http_get("http://127.0.0.1:" <> int.to_string(port) <> path, [])
          |> result.map(fn(a) { a.0 })
          |> result.unwrap(0)
        })
      },
      45_000,
    )
  case code {
    -1 -> Nil
    _ -> panic as { "The server didn't go on: " <> out }
  }
}

/// `lyngl new`, then `lyngl dev`: the app is there, with Studio and the console.
pub fn a_new_project_runs_test() {
  use dir <- with([])
  let shop = dir <> "/shop"
  says(["new", shop], ["  lyngl dev\n"])
  serving(["dev", "--port", "0", shop], fn(printed, ask) {
    bench.contains(printed, " (dev)")
    ask("/") |> should.equal(200)
    ask("/_lyn/studio") |> should.equal(200)
    ask("/_lyn/admin") |> should.equal(200)
    ask("/gone") |> should.equal(404)
  })
}

pub fn a_server_for_real_use_test() {
  use dir <- with([
    #("ui/pages/index.lyngl", home),
    // What the developer's computer says doesn't count for `serve`
    #(".env", "APP_ENV=development\n"),
  ])
  env.unset_var("APP_ENV")
  serving(["serve", "-p", "0", dir], fn(printed, ask) {
    bench.contains(printed, " (production)")
    ask("/") |> should.equal(200)
    ask("/_lyn/studio") |> should.equal(404)
    ask("/_lyn/admin") |> should.equal(404)
  })
  bench.clean()
  // With an account of its settings the console is there, and asks for it
  env.unset_var("APP_ENV")
  env.set_var("LYN_ADMIN_EMAIL", "a@example.com")
  env.set_var("LYN_ADMIN_PASSWORD", "a long password 123")
  serving(["serve", "--port=0", dir], fn(_, ask) {
    ask("/_lyn/admin") |> should.equal(200)
    ask("/_lyn/admin/api/schema") |> should.equal(401)
    ask("/_lyn/studio") |> should.equal(404)
  })
}

pub fn a_port_that_is_taken_or_none_test() {
  use dir <- with([#("ui/pages/index.lyngl", home)])
  let id = app.create(dir)
  let assert Ok(handle) = app.serve(id, "127.0.0.1", 0)
  let taken = int.to_string(handle.port)
  use <- bench.after_all(fn() { stop_listening(handle.port) })
  fails(
    ["dev", "--port", taken, dir],
    "address already in use. Something runs there already: stop it, or take another port with --port ",
  )
  list.each(["x", "-1", "65536", "80.5"], fn(p) {
    fails(["dev", "--port", p, dir], "\"" <> p <> "\" isn't a port")
  })
  fails(["dev", "--port", "0", "--host", "not a host", dir], "Not an address")
}

/// Sign-ins are kept in a file; where there can't be one, the server says so and starts.
pub fn a_folder_that_cannot_be_written_test() {
  use dir <- with([#("ui/pages/index.lyngl", home), #("file", "x")])
  env.set_var("LYN_SESSION_FILE", dir <> "/file/sessions")
  use <- bench.after_all(fn() {
    env.unset_var("LYN_SESSION_FILE")
    auth.session_reset()
  })
  serving(["dev", "--port", "0", dir], fn(printed, ask) {
    bench.contains(printed, "Sign-ins end with the server: ")
    ask("/") |> should.equal(200)
  })
}
