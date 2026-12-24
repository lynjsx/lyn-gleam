//// `lyngl test` runs this program. When a check in it fails, so do the tests.

import gleam/io
import lyn/app
import lyn/json.{JStr}
import lyn/testing

pub fn main() -> Nil {
  let id = app.create(".")
  let assert Ok(_) = app.boot(id)
  let visitor = testing.client(id)

  assert testing.get(visitor, "/").status == 200
  assert testing.get(visitor, "/login").status == 200
  // Signed out: this page sends to /login
  assert testing.get(visitor, "/dashboard").status == 302

  // A server function, as a page calls it
  let answer = testing.rpc_result(visitor, "greeting", [JStr("Ann")])
  assert answer == JStr("Hello, Ann!")

  io.println("The tests passed")
}
