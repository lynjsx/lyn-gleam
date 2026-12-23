//// What a `.env` file says, however it was saved: a line that isn't understood would run a production app as in
//// development.

import gleam/dynamic.{type Dynamic}
import gleam/list
import gleeunit/should
import lyn/env
import lyn/ffi

@external(erlang, "os", "putenv")
fn putenv(name: List(Int), value: List(Int)) -> Bool

@external(erlang, "os", "unsetenv")
fn unsetenv(name: List(Int)) -> Bool

@external(erlang, "unicode", "characters_to_list")
fn chars(text: String) -> List(Int)

@external(erlang, "file", "delete")
fn delete(path: String) -> Dynamic

fn with_file(bytes: BitArray, then: fn() -> Nil) -> Nil {
  let dir = "build/env_test"
  let path = dir <> "/.env"
  let assert Ok(_) = ffi.mkdir_p(dir)
  let assert Ok(_) = ffi.write_file_bin(path, bytes)
  env.reset()
  env.load(path) |> should.be_ok
  then()
  env.reset()
  let _ = delete(path)
  Nil
}

pub fn production_is_production_however_it_is_written_test() {
  use line <- list.each([
    "APP_ENV=production", "APP_ENV=\"production\"", "APP_ENV='production'",
    "APP_ENV=production # live", "APP_ENV=\"production\" # live",
    "APP_ENV='production'\t# it's \"live\"", "APP_ENV = production",
    "export APP_ENV=production", "\u{FEFF}APP_ENV=production",
    "# first\r\nAPP_ENV=\"production\" # live\r\nB=1\r",
  ])
  use <- with_file(<<line:utf8, "\nNEXT=1\n":utf8>>)
  #(line, env.is_production(), env.get("NEXT", "-"))
  |> should.equal(#(line, True, "1"))
}

pub fn values_keep_what_belongs_to_them_test() {
  use <- with_file(<<
    "A=\"a # b\" # why\nB=a#b\nC='it''s'\nD=\nE=# nothing\nF=\"\nG=x=y # z\nH=\"a\" b\nI='#1'\n":utf8,
  >>)
  ["A", "B", "C", "D", "E", "F", "G", "H", "I"]
  |> list.map(env.get(_, "-"))
  |> should.equal([
    "a # b", "a#b", "it''s", "", "", "\"", "x=y", "\"a\" b", "#1",
  ])
}

pub fn the_process_wins_over_the_file_test() {
  putenv(chars("LYN_ENV_TEST"), chars("process"))
  with_file(<<"LYN_ENV_TEST=file\nLYN_ENV_OTHER=file\n":utf8>>, fn() {
    env.get("LYN_ENV_TEST", "-") |> should.equal("process")
    env.get("LYN_ENV_OTHER", "-") |> should.equal("file")
  })
  unsetenv(chars("LYN_ENV_TEST"))
}

pub fn no_file_test() {
  env.load("build/env_test/none") |> should.be_error
}
