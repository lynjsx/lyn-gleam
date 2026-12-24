//// `lyngl test` runs this program. When a check in it fails, so do the tests.

import gleam/io
import lyn/app
import lyn/testing

pub fn main() -> Nil {
  let id = app.create(".")
  let assert Ok(_) = app.boot(id)
  let visitor = testing.client(id)

  assert testing.get(visitor, "/").status == 200
  assert testing.get(visitor, "/api/health").status == 200

  io.println("The tests passed")
}
