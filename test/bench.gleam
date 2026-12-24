//// Projects for tests: a folder of their own, an app that runs in it, and nothing left
//// of what other tests put into the framework's memory.

import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import lyn/activity
import lyn/admin
import lyn/app
import lyn/auth
import lyn/batteries
import lyn/crypto
import lyn/db
import lyn/env
import lyn/ffi
import lyn/http.{type Response}
import lyn/json.{type JVal, JNull}
import lyn/middleware
import lyn/permissions
import lyn/rpc
import lyn/service
import lyn/testing.{type TestClient}
import lyn/ui_kit

pub type Bench {
  Bench(dir: String, app: String, tc: TestClient)
}

@external(erlang, "lyn_test_ffi", "after_all")
pub fn after_all(cleanup: fn() -> b, run: fn() -> a) -> a

@external(erlang, "lyn_test_ffi", "run")
pub fn run(
  program: String,
  args: List(String),
  milliseconds: Int,
) -> #(Int, String)

/// Settings that decide who gets in: a test says them itself.
const settings = [
  "APP_ENV", "DB_DSN", "DATABASE_URL", "REDIS_URL", "LYN_ADMIN_USER",
  "LYN_ADMIN_EMAIL", "LYN_ADMIN_PASSWORD", "LYN_ADMIN_PASSWORD_HASH",
  "LYN_ADMIN_HOSTS", "LYN_STUDIO_HOSTS",
]

pub fn clean() -> Nil {
  db.disconnect()
  db.clear_default()
  env.reset()
  list.each(settings, env.unset_var)
  env.set_var("APP_ENV", "development")
  admin.reset()
  rpc.reset()
  auth.reset()
  auth.session_reset()
  permissions.reset()
  service.reset()
  middleware.rate_limit_reset()
  batteries.cache_reset()
  batteries.queue_reset()
  batteries.schedule_reset()
  batteries.live_reset()
  batteries.mail_reset()
  activity.for_test(False)
  ui_kit.use_github()
}

/// A folder with these files, new each time.
pub fn folder(name: String, files: List(#(String, String))) -> String {
  let dir = ffi.cwd() <> "/build/bench/" <> name <> "-" <> crypto.random_hex(4)
  ffi.rm_rf(dir)
  ffi.mkdir_p(dir) |> should.be_ok
  write(dir, files)
  dir
}

pub fn write(dir: String, files: List(#(String, String))) -> Nil {
  list.each(files, fn(f) {
    ffi.write_file_utf8(dir <> "/" <> f.0, f.1) |> should.be_ok
  })
}

/// An app that runs in a folder with these files, for one test. `prepare` comes before it
/// starts, as an app's own `boot` does.
pub fn with(
  name: String,
  files: List(#(String, String)),
  prepare: fn(Bench) -> Nil,
  test_it: fn(Bench) -> Nil,
) -> Nil {
  clean()
  let dir = folder(name, files)
  use <- after_all(fn() {
    clean()
    ffi.rm_rf(dir)
  })
  let id = app.create(dir)
  let b = Bench(dir, id, testing.client(id))
  prepare(b)
  app.boot(id) |> should.equal(Ok(Nil))
  test_it(b)
}

/// A request to Studio's API as its page sends it: a GET without a body.
pub fn studio(b: Bench, action: String, body: JVal) -> #(Int, JVal) {
  ask(b.tc, "/_lyn/studio/api/" <> action, "x-lyn-studio", "", body)
}

pub fn admin(b: Bench, action: String, body: JVal) -> #(Int, JVal) {
  ask(b.tc, "/_lyn/admin/api/" <> action, "x-lyn-admin", "", body)
}

/// As `studio` and `admin`; `method` "" is GET without a body and POST with one.
pub fn ask(
  tc: TestClient,
  path: String,
  header: String,
  method: String,
  body: JVal,
) -> #(Int, JVal) {
  let #(usual, bytes) = case body {
    JNull -> #("GET", <<>>)
    _ -> #("POST", ffi.bin_from_utf8(json.encode(body)))
  }
  let method = case method {
    "" -> usual
    m -> m
  }
  let res =
    testing.request(
      tc,
      method,
      path,
      [
        #(header, "1"),
        #("content-type", "application/json"),
        #("origin", "http://localhost"),
        #("sec-fetch-site", "same-origin"),
      ],
      bytes,
    )
  #(res.status, testing.body_json(res))
}

/// The text of an error answer.
pub fn error_of(answer: #(Int, JVal)) -> String {
  json.get_str(answer.1, "error", "")
}

pub fn contains(text: String, part: String) -> Nil {
  case string.contains(text, part) {
    True -> Nil
    False -> panic as { "\"" <> part <> "\" isn't in: " <> text }
  }
}

/// Fails with the answer's text when its status is another one.
pub fn is(res: Response, status: Int) -> Nil {
  case res.status == status {
    True -> Nil
    False ->
      panic as {
        int.to_string(res.status)
        <> " instead of "
        <> int.to_string(status)
        <> ": "
        <> string.slice(testing.body_str(res), 0, 2000)
      }
  }
}
