//// The projects of whoever is signed in: each query asks for that person's id, which comes
//// from the session and never from the browser.

import accounts
import gleam/bool
import gleam/result
import gleam/string
import lyn/db
import lyn/json.{type JVal, JArr, JObj, JStr}
import lyn/ssr

pub fn register() -> Nil {
  ssr.register_fn("my_projects", fn(_args) { mine("") })
  ssr.register_fn("add_project", fn(args) {
    let assert [JStr(name), JStr(plan)] = args
    add(string.trim(name), plan)
  })
  ssr.register_fn("remove_project", fn(args) {
    let assert [id] = args
    changed("DELETE FROM projects WHERE id = ? AND user_id = ?", [
      id,
      accounts.my_id(),
    ])
  })
}

fn add(name: String, plan: String) -> JVal {
  use <- bool.lazy_guard(name == "" || string.length(name) > 120, fn() {
    mine("Give a name of at most 120 characters")
  })
  use <- bool.lazy_guard(plan != "free" && plan != "pro", fn() {
    mine("The plan is free or pro")
  })
  changed("INSERT INTO projects (user_id, name, plan) VALUES (?, ?, ?)", [
    accounts.my_id(),
    JStr(name),
    JStr(plan),
  ])
}

fn changed(sql: String, values: List(JVal)) -> JVal {
  case db.execute(sql, values) {
    Ok(_) -> mine("")
    Error(_) -> mine("Please try again")
  }
}

/// The projects as they are now, and what went wrong.
fn mine(error: String) -> JVal {
  let rows =
    db.query(
      "SELECT id, name, plan FROM projects WHERE user_id = ? ORDER BY id DESC",
      [accounts.my_id()],
    )
    |> result.unwrap([])
  JObj([#("rows", JArr(rows)), #("error", JStr(error))])
}
