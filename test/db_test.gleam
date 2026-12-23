//// SQLite: values, transactions between processes, refused statements.

import gleam/list
import gleam/result
import gleam/string
import gleeunit/should
import lyn/db
import lyn/ffi
import lyn/json.{JArr, JBool, JFloat, JInt, JNull, JObj, JStr}

@external(erlang, "lyn_test_ffi", "in_parallel")
fn in_parallel(n: Int, run: fn(Int) -> a) -> List(a)

@external(erlang, "lyn_test_ffi", "crash_in_process")
fn crash_in_process(run: fn() -> a) -> Nil

fn with_db(run: fn() -> a) -> a {
  let path =
    ffi.temporary_folder()
    <> "/lyn-gleam-dbt-"
    <> ffi.random_hex(6)
    <> ".sqlite"
  let assert Ok(_) = db.connect("sqlite:" <> path)
  let assert Ok(_) =
    db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, v)", [])
  ffi.ensure(run, fn() {
    db.disconnect()
    list.each(["", "-wal", "-shm"], fn(x) { ffi.rm_rf(path <> x) })
  })
}

fn count() -> Int {
  db.scalar_int("SELECT COUNT(*) FROM t", [], -1)
}

pub fn values_come_back_as_they_went_in_test() {
  use <- with_db
  let nul = "a\u{0}b"
  [
    JStr("Grüße 🚀\n\""),
    JStr(nul),
    JStr(""),
    JInt(-9_007_199_254_740_993),
    JFloat(0.1),
    JNull,
  ]
  |> list.each(fn(v) {
    db.query("SELECT ? AS v", [v]) |> should.equal(Ok([JObj([#("v", v)])]))
  })
  db.query("SELECT ? AS v", [JBool(True)])
  |> should.equal(Ok([JObj([#("v", JInt(1))])]))
  db.query("SELECT ? AS v", [JArr([])]) |> should.be_error
  db.query("SELECT 1 AS a, 2 AS b, 3 AS a", [])
  |> should.equal(Ok([JObj([#("a", JInt(3)), #("b", JInt(2))])]))
}

pub fn wrong_statements_are_refused_test() {
  use <- with_db
  db.execute("INSERT INTO t (v) VALUES (1); DELETE FROM t", [])
  |> should.be_error
  db.execute("INSERT INTO t (v) VALUES (1); -- fine", []) |> should.be_ok
  db.query("SELECT ?", []) |> should.be_error
  db.query("SELECT 1", [JInt(1)]) |> should.be_error
  db.query("", []) |> should.be_error
  db.execute("INSERT INTO t (v) VALUES (?)", [JInt(5)])
  |> should.equal(Ok(#(1, 2)))
  count() |> should.equal(2)
}

pub fn others_do_not_see_or_join_an_open_transaction_test() {
  use <- with_db
  let seen =
    db.transaction(fn() {
      let assert Ok(_) = db.execute("INSERT INTO t (v) VALUES ('mine')", [])
      let others = in_parallel(4, fn(_) { count() })
      Ok(#(count(), others))
    })
  seen |> should.equal(Ok(#(1, [0, 0, 0, 0])))
  count() |> should.equal(1)
}

pub fn error_and_crash_undo_everything_test() {
  use <- with_db
  let insert = fn() { db.execute("INSERT INTO t (v) VALUES (1)", []) }
  db.transaction(fn() {
    let _ = insert()
    Error("no")
  })
  |> should.equal(Error("no"))
  count() |> should.equal(0)

  // The process dies in the middle of its transaction
  crash_in_process(fn() {
    db.transaction(fn() {
      let _ = insert()
      ffi.sleep_ms(5000)
      Ok(Nil)
    })
  })
  count() |> should.equal(0)
  db.transaction(insert) |> should.be_ok
  count() |> should.equal(1)
}

pub fn savepoints_and_callbacks_test() {
  use <- with_db
  let insert = fn(v) { db.execute("INSERT INTO t (v) VALUES (?)", [JStr(v)]) }
  ffi.kv_put("dbt:log", "")
  let log = fn(s) {
    let assert Ok(old) = ffi.kv_get("dbt:log")
    ffi.kv_put("dbt:log", ffi.unsafe_coerce(old) <> s)
  }
  let _ =
    db.transaction(fn() {
      let _ = insert("a")
      db.after_commit(fn() { log("a") })
      let _ =
        db.transaction(fn() {
          let _ = insert("b")
          db.after_commit(fn() { log("b") })
          Error("undo b")
        })
      let _ =
        db.transaction(fn() {
          db.after_commit(fn() { log("c") })
          insert("c")
        })
      let assert Ok(before) = ffi.kv_get("dbt:log")
      ffi.unsafe_coerce(before) |> should.equal("")
      Ok(Nil)
    })
  let assert Ok(after) = ffi.kv_get("dbt:log")
  ffi.unsafe_coerce(after) |> should.equal("ac")
  let assert Ok(rows) = db.query("SELECT v FROM t ORDER BY id", [])
  list.map(rows, fn(r) { json.get_str(r, "v", "") })
  |> string.concat
  |> should.equal("ac")
}

pub fn many_writers_at_once_test() {
  use <- with_db
  let results =
    in_parallel(40, fn(i) {
      db.transaction(fn() {
        let n = count()
        db.execute("INSERT INTO t (v) VALUES (?)", [JInt(n * 1000 + i)])
      })
    })
  list.count(results, fn(r) {
    case r {
      Ok(_) -> True
      Error(_) -> False
    }
  })
  |> should.equal(40)
  // Each one counted what was there before it: no two saw the same number
  db.scalar_int("SELECT COUNT(DISTINCT v / 1000) FROM t", [], 0)
  |> should.equal(40)
}

/// SQLite ends the whole transaction itself after some errors. The rollback that fails then
/// isn't what the caller hears of.
pub fn the_error_that_ended_a_transaction_is_told_test() {
  db.connect("sqlite::memory:") |> should.be_ok
  let assert Ok(_) =
    db.execute("CREATE TABLE once (id INTEGER PRIMARY KEY)", [])
  let twice = fn() {
    use _ <- result.try(db.execute("INSERT INTO once VALUES (1)", []))
    db.execute("INSERT OR ROLLBACK INTO once VALUES (1)", [])
  }
  let assert Error(why) = db.transaction(twice)
  string.contains(why, "UNIQUE constraint failed: once.id") |> should.be_true
  let assert Error(why) = db.transaction(fn() { db.transaction(twice) })
  string.contains(why, "UNIQUE constraint failed: once.id") |> should.be_true
  // a crash after it is told too, and the next transaction is one of its own
  let assert Error(why) =
    ffi.attempt(fn() {
      db.transaction(fn() {
        let _ = db.transaction(twice)
        panic as "the body's own"
      })
    })
  string.contains(why, "the body's own") |> should.be_true
  db.scalar_int("SELECT COUNT(*) FROM once", [], -1) |> should.equal(0)
  let assert Ok(_) =
    db.transaction(fn() { db.execute("INSERT INTO once VALUES (1)", []) })
  db.scalar_int("SELECT COUNT(*) FROM once", [], -1) |> should.equal(1)
}
