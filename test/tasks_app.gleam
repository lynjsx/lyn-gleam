//// The app that activity_test runs tasks of: Studio's Run now starts it in an Erlang of
//// its own, so what its tasks do is seen in the files of its folder.

import gleam/int
import gleam/io
import gleam/result
import gleam/string
import lyn/auth
import lyn/batteries
import lyn/db
import lyn/env
import lyn/ffi
import lyn/json
import lyn/middleware

@external(erlang, "lyn_test_ffi", "leave_running")
fn leave_running(program: String, args: List(String)) -> Nil

@external(erlang, "lyn_test_ffi", "kill_me")
fn kill_me() -> Nil

@external(erlang, "lyn_test_ffi", "clear_run_files")
fn clear_run_files(of: String) -> Nil

pub fn boot(_app_id: String, dir: String) -> Nil {
  let note = fn(name, text) {
    let _ = ffi.append_file_utf8(dir <> "/" <> name, text <> "\n")
    Nil
  }
  let there = fn(name) { ffi.is_file(dir <> "/" <> name) }
  case there("no-start") {
    True -> panic as "nothing works, password=hunter2"
    False -> Nil
  }
  case there("slow-start") {
    True -> ffi.sleep_ms(2500)
    False -> Nil
  }
  // (the app of contract_test has a page with this one)
  middleware.register_named("contract_open", fn(req, next) { next(req) })
  let task = fn(name, run) {
    batteries.schedule_call(name, "0 3 * * *", "", run)
  }
  task("works", fn() {
    io.println("printed by the task")
    note("works.txt", env.get("APP_ENV", ""))
  })
  task("fails", fn() { panic as "it broke: redis://app:S3cr/et@1@host" })
  task("exits", fn() {
    leave_running("sleep", ["5"])
    ffi.halt_code(3)
  })
  task("is killed", kill_me)
  task("clears the temporary files", fn() { clear_run_files(dir) })
  task("who", fn() { note("who.txt", json.encode(auth.user())) })
  task("waits", fn() {
    note("waits.txt", "began")
    wait_for(dir <> "/go", 200)
    note("waits.txt", "ended")
  })
  task("leaves a transaction", fn() {
    let _ =
      db.transaction(fn() {
        use _ <- result.map(db.execute("INSERT INTO marks VALUES ('half')", []))
        kill_me()
      })
    Nil
  })
  task("mails", fn() {
    let _ = batteries.mail_send("ann@example.com", "From a task", "Hi")
    Nil
  })
  case there("no-tasks") {
    True -> batteries.schedule_reset()
    False -> Nil
  }
}

fn wait_for(file: String, times: Int) -> Nil {
  case ffi.is_file(file) || times == 0 {
    True -> Nil
    False -> {
      ffi.sleep_ms(50)
      wait_for(file, times - 1)
    }
  }
}

/// Puts this module where `gleam build` would, for a folder whose lyn.json has
/// `"bootstrap": "src/tasks_app.gleam"`.
pub fn install(dir: String) -> Nil {
  let beam = "/build/dev/erlang/lyn_gleam/ebin/tasks_app.beam"
  let assert Ok(code) = ffi.read_file_bin(ffi.cwd() <> beam)
  let assert Ok(_) = ffi.write_file_bin(dir <> beam, code)
  Nil
}

/// How often a word is in one of the folder's files.
pub fn times(dir: String, file: String, word: String) -> Int {
  let text = result.unwrap(ffi.read_file_utf8(dir <> "/" <> file), "")
  int.max(0, count(string.split(text, word)) - 1)
}

fn count(parts: List(a)) -> Int {
  case parts {
    [] -> 0
    [_, ..rest] -> 1 + count(rest)
  }
}
