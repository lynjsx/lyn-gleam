//// The database of an app made with lyn-gleam 0.3.3: its tables and rows as that version
//// wrote them, a token, and a stored file with a signed link. Every other test makes a
//// new database.

import bench.{type Bench}
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import gleeunit/should
import lyn/app
import lyn/auth
import lyn/batteries
import lyn/db
import lyn/env
import lyn/ffi
import lyn/json.{type JVal, JArr, JInt, JNull, JObj, JStr}
import lyn/permissions
import lyn/rbac
import lyn/testing

const app_key =
  "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

const token =
  "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOjIsImlhdCI6MTc5ODA0Mzc2NywiZXhwIjoyMTEzNDAzNzY3LCJqdGkiOiI5MjQwMTY0MmI2YzI4YmQzN2NjZTExYmYiLCJ1c2UiOiJhY2Nlc3MifQ.Uta0R0UqnpZCGlY8HsoqgG13rzsLDCJwu42-pApTM0k"

// /docs/a.txt?expires=…&sig=…
const expires = 2_113_403_767

const signature =
  "7f6d55c53cb934d310dc69dfdc7095060e7ff9c0afa814beea7948b86e6b63a1"

const old_tables = [
  "CREATE TABLE _lyn_migrations (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL UNIQUE, batch INTEGER NOT NULL, applied_at INTEGER NOT NULL)",
  "CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, email TEXT UNIQUE, password_hash TEXT, role TEXT)",
  "CREATE TABLE notes (id INTEGER PRIMARY KEY AUTOINCREMENT, text TEXT)",
  "CREATE TABLE _lyn_jobs (id INTEGER PRIMARY KEY AUTOINCREMENT, queue TEXT NOT NULL DEFAULT 'default', name TEXT NOT NULL, payload TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, max_attempts INTEGER NOT NULL DEFAULT 3, priority INTEGER NOT NULL DEFAULT 0, available_at INTEGER NOT NULL, reserved_at INTEGER NULL, reserved_by TEXT NULL, unique_key TEXT NULL, last_error TEXT NULL, status TEXT NOT NULL DEFAULT 'pending', owner TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL)",
  "CREATE TABLE _lyn_job_progress (job_id INTEGER PRIMARY KEY, name TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'pending', progress INTEGER NOT NULL DEFAULT 0, message TEXT NOT NULL DEFAULT '', result TEXT NOT NULL DEFAULT '', owner TEXT NOT NULL DEFAULT '', updated_at INTEGER NOT NULL)",
  "CREATE TABLE _lyn_live_events (id INTEGER PRIMARY KEY AUTOINCREMENT, channel TEXT NOT NULL, event TEXT NOT NULL DEFAULT 'update', payload TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL)",
  "CREATE TABLE _lyn_schedule_runs (name TEXT NOT NULL, minute TEXT NOT NULL, ran_at INTEGER NOT NULL, PRIMARY KEY (name, minute))",
  "INSERT INTO _lyn_migrations VALUES (1, '20260101000001_users', 1, 1798043766), (2, '20260102000001_notes', 1, 1798043766)",
  "INSERT INTO users VALUES (1, 'Ann', 'ann@x.example', 'x', 'admin'), (2, 'Ed', 'ed@x.example', 'x', 'editor'), (3, 'Greta', 'greta@x.example', 'x', 'member'), (4, 'Sue', 'sue@x.example', 'x', 'support')",
  "INSERT INTO _lyn_jobs VALUES (1, 'default', 'boom', '{\"x\":1}', 3, 3, 0, 0, 1798043767, '5a65588b2c1d8dfc52095b9e10441b57', NULL, 'no luck', 'failed', '2', 1798043767), (2, 'default', 'note', '{\"text\":\"waiting é\"}', 0, 3, 0, 1798043767, NULL, NULL, NULL, NULL, 'pending', '', 1798043767), (3, 'default', 'note', '{\"text\":\"delayed\"}', 0, 3, 0, 4102444800, NULL, NULL, NULL, NULL, 'pending', '', 1798043767), (4, 'default', 'note', '{\"text\":\"unique\"}', 0, 3, 0, 1798043767, NULL, NULL, 'u1', NULL, 'pending', '', 1798043767)",
  "INSERT INTO _lyn_job_progress VALUES (1, 'boom', 'failed', 100, 'Failed: no luck', '', '2', 1798043767), (2, 'note', 'queued', 0, 'Queued...', '', '', 1798043767), (3, 'note', 'queued', 0, 'Queued...', '', '', 1798043767), (4, 'note', 'queued', 0, 'Queued...', '', '', 1798043767)",
  "INSERT INTO _lyn_live_events VALUES (10, 'news', 'update', '{\"n\":3}', 1798043767), (11, 'news', 'update', '{\"n\":4}', 1798043767)",
  "INSERT INTO _lyn_schedule_runs VALUES ('tick', '2026-12-24-0-36', 1798043767)",
]

const files = [
  #("lyn.json", "{\"sources\": [\"ui/pages\"]}"),
  #("ui/pages/index.lyngl", "pub fn Home() { return <p>home</p> }\n"),
  #(
    "migrations/20260101000001_users.sql",
    "CREATE TABLE users (id INTEGER);\n-- down\nDROP TABLE users;\n",
  ),
  #(
    "migrations/20260102000001_notes.sql",
    "CREATE TABLE notes (id INTEGER);\n-- down\nDROP TABLE notes;\n",
  ),
  #(
    "migrations/20261224000002_more.sql",
    "CREATE TABLE more (id INTEGER);\n-- down\nDROP TABLE more;\n",
  ),
]

fn with_old(test_it: fn(Bench) -> Nil) -> Nil {
  bench.with(
    "upgrade",
    files,
    fn(b) {
      env.set_var("APP_KEY", app_key)
      app.enable_studio(b.app) |> should.be_ok
      let data = b.dir <> "/data"
      ffi.mkdir_p(data) |> should.be_ok
      env.data_dir(b.dir) |> should.equal(data)
      db.connect("sqlite:" <> data <> "/app.sqlite") |> should.be_ok
      list.each(old_tables, fn(sql) { db.execute(sql, []) |> should.be_ok })
      permissions.define_role("editor", ["reports.view", "Pages.Edit"])
      permissions.define_role("admin", ["*"])
      batteries.queue_register("note", fn(p, _) {
        note(json.get_str(p, "text", ""))
      })
      batteries.queue_register("boom", fn(_, _) { note("boom") })
    },
    fn(b) {
      test_it(b)
      env.unset_var("APP_KEY")
    },
  )
}

fn note(text: String) -> Result(JVal, String) {
  db.execute("INSERT INTO notes (text) VALUES (?)", [JStr(text)])
  |> result.replace(JNull)
}

fn user(id: Int) -> JVal {
  let assert Ok(u) =
    db.first("SELECT id, name, role FROM users WHERE id = ?", [JInt(id)])
  u
}

pub fn a_token_and_a_link_from_before_test() {
  use b <- with_old
  let assert Ok(key) = env.key_for("api")
  let assert Ok(claims) = auth.jwt_verify(token, key)
  json.get_int(claims, "sub", 0) |> should.equal(2)
  let docs = b.dir <> "/data/docs"
  batteries.storage_register_local("docs", docs, "/docs", "")
  ffi.write_file_utf8(docs <> "/a.txt", "old file") |> should.be_ok
  batteries.storage_verify_temporary_url("docs", "a.txt", expires, signature)
  |> should.be_true
}

/// Studio looks first. Then the jobs run, once.
pub fn jobs_from_before_test() {
  use b <- with_old
  let assert #(200, queue) = bench.studio(b, "queue", JNull)
  let assert JArr([failed]) = json.get(queue, "failed")
  json.get_int(failed, "id", 0) |> should.equal(1)
  json.get_str(failed, "name", "") |> should.equal("boom")
  json.get_int(failed, "failed_at", 0) |> should.equal(1_798_043_767)
  let stats = json.get(queue, "stats")
  json.get_int(stats, "pending", 0) |> should.equal(2)
  json.get_int(stats, "delayed", 0) |> should.equal(1)

  let text = JObj([#("text", JStr("new"))])
  let unique = fn() {
    batteries.queue_dispatch_unique("u1", "note", text, "default", 0, "")
  }
  unique() |> should.equal(Ok(4))
  batteries.queue_retry_all() |> should.equal(Ok(1))
  batteries.queue_work("default", 20) |> should.equal(3)
  batteries.queue_work("default", 20) |> should.equal(0)
  db.query("SELECT text FROM notes", [])
  |> result.unwrap([])
  |> list.map(json.get_str(_, "text", ""))
  |> list.sort(string.compare)
  |> should.equal(["boom", "unique", "waiting é"])
  unique() |> should.equal(Ok(5))
}

/// Their numbers go on from the clock, so that no page misses one.
pub fn live_events_from_before_test() {
  use b <- with_old
  batteries.live_current_cursor() |> should.equal(11)
  let assert #(200, live) = bench.studio(b, "live", JNull)
  let assert JArr([_, _]) = json.get(live, "events")
  let id = batteries.live_publish("news", "update", JNull)
  { id > 1_700_000_000_000 } |> should.be_true
  batteries.live_current_cursor() |> should.equal(id)
}

pub fn migrations_from_before_test() {
  use b <- with_old
  let assert #(200, shown) = bench.studio(b, "migrations", JNull)
  let assert JArr(rows) = json.get(shown, "migrations")
  list.map(rows, json.get_str(_, "status", ""))
  |> should.equal(["ran", "ran", "pending"])
  let all = db.migration_files(b.dir <> "/migrations")
  db.migrate(all) |> should.equal(Ok(["20261224000002_more"]))
  db.migrate(all) |> should.equal(Ok([]))
}

/// 0.3 had no roles in the database: their tables come with the first one that is saved.
pub fn roles_in_an_old_database_test() {
  use _ <- with_old
  permissions.effective_permissions_for(user(4)) |> should.equal([])
  rbac.list_roles() |> should.equal(Ok([]))
  let role =
    rbac.save_role(None, "Support", "support", "", ["tickets.view"])
    |> should.be_ok
  let id = json.get_int(role, "id", 0)
  rbac.save_group(None, "Team", "team", "", [id], ["3"]) |> should.be_ok
  // Sue had the role before it was defined
  list.each([3, 4], fn(who) {
    permissions.effective_permissions_for(user(who))
    |> should.equal(["tickets.view"])
  })
  permissions.effective_permissions_for(user(2))
  |> list.map(string.lowercase)
  |> should.equal(["reports.view", "pages.edit"])
}

/// `lyngl make:migration` in an app without a folder of migrations makes database/: the
/// app's database is still the one in data/.
pub fn a_new_folder_does_not_hide_the_database_test() {
  use b <- with_old
  ffi.mkdir_p(b.dir <> "/database/migrations") |> should.be_ok
  env.data_dir(b.dir) |> should.equal(b.dir <> "/data")
  testing.get(b.tc, "/").status |> should.equal(200)
}

/// Lyn is a clone: after `git pull` its `build/` is still the version from before.
pub fn an_updated_lyn_is_compiled_test() {
  let dir =
    bench.folder("launcher", [
      #("gleam.toml", "version = \"1\"\n"),
      #("src/lyn.gleam", "// 1\n"),
      #("build/dev/erlang/lyn_gleam/ebin/lyn_gleam.beam", ""),
      #("path/gleam", "#!/bin/sh\necho built >> built\nexit $FAIL\n"),
      #("path/erl", "#!/bin/sh\necho ran\n"),
    ])
  let lyngl = fn(setting) {
    let command =
      "cd "
      <> dir
      <> "/build && chmod +x ../path/* && cp ../../../../bin/lyngl ../path/ && "
      <> "mkdir -p ../bin && mv ../path/lyngl ../bin/ && "
      <> setting
      <> " PATH=\"$PWD/../path:$PATH\" bash ../bin/lyngl version 2>&1"
    let #(code, out) = bench.run("bash", ["-c", command], 20_000)
    code |> should.equal(0)
    let builds =
      ffi.read_file_utf8(dir <> "/built")
      |> result.unwrap("")
      |> string.split("\n")
      |> list.length
    #(string.trim(out), builds - 1)
  }
  lyngl("FAIL=0") |> should.equal(#("ran", 1))
  lyngl("FAIL=0") |> should.equal(#("ran", 1))
  // an update, a second later
  let assert #(0, _) =
    bench.run(
      "bash",
      ["-c", "touch -t 203001010000 " <> dir <> "/src/lyn.gleam"],
      20_000,
    )
  lyngl("LYN_PREBUILT=1 FAIL=0") |> should.equal(#("ran", 1))
  let assert #(said, 2) = lyngl("FAIL=1")
  bench.contains(said, "couldn't compile the changes in")
  bench.contains(said, "ran")
  ffi.rm_rf(dir)
}
