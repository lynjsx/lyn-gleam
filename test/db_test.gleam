//// SQLite: values, transactions between processes, refused statements.

import gleam/dynamic.{type Dynamic}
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

@external(erlang, "file", "rename")
fn rename(from: String, to: String) -> Dynamic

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

/// Another file in the database's place while the server runs, as when a backup is put
/// back: that one is read and written, not the old one, which has no name any more.
pub fn another_file_in_its_place_test() {
  let path = ffi.temporary_folder() <> "/lyn-gleam-dbr-" <> ffi.random_hex(6)
  let values = fn() {
    db.query("SELECT v FROM t ORDER BY v", [])
    |> result.map(list.map(_, json.get_int(_, "v", 0)))
  }
  let add = fn(n) {
    db.execute("INSERT INTO t (v) VALUES (?)", [JInt(n)]) |> should.be_ok
    Nil
  }
  let make = fn(name, n) {
    db.connect(path <> name) |> should.be_ok
    db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, v)", [])
    |> should.be_ok
    add(n)
    db.disconnect()
  }
  let put = fn(name) { rename(path <> name, path) }
  use <-
    ffi.ensure(_, fn() {
      db.disconnect()
      ["", ".a", ".b", ".c"]
      |> list.each(fn(name) {
        list.each(["", "-wal", "-shm"], fn(x) { ffi.rm_rf(path <> name <> x) })
      })
    })
  make(".a", 100)
  make(".b", 200)
  make(".c", 300)
  db.connect(path) |> should.be_ok
  db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, v, more)", [])
  |> should.be_ok
  // (several connections, and a log that is still on the disk)
  in_parallel(20, add) |> list.length |> should.equal(20)
  put(".a")
  values() |> should.equal(Ok([100]))
  add(101)

  // Not in the middle of a transaction: that one is the old file's to its end
  db.transaction(fn() {
    add(102)
    put(".b")
    add(103)
    values()
  })
  |> should.equal(Ok([100, 101, 102, 103]))
  values() |> should.equal(Ok([200]))

  // Without a file in its place, the open one goes on
  ffi.rm_rf(path)
  add(201)
  values() |> should.equal(Ok([200, 201]))

  // A damaged one says so, and a good one after it is read without a restart
  ffi.write_file_utf8(path, string.repeat("no database ", 1000))
  |> should.be_ok
  values() |> should.equal(Error("file is not a database"))
  values() |> should.equal(Error("file is not a database"))
  put(".c")
  values() |> should.equal(Ok([300]))

  // The same when the file stays and only what is in it is damaged, and good again. (Read
  // by several connections, which look into the file after a write)
  let everyone = fn() {
    use _ <- in_parallel(8)
    db.query(
      "SELECT v, (WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 300000) SELECT COUNT(*) FROM n) AS slow FROM t",
      [],
    )
    |> result.map(list.map(_, json.get_int(_, "v", 0)))
  }
  everyone() |> should.equal(list.repeat(Ok([300]), 8))
  db.execute("UPDATE t SET v = 301", []) |> should.be_ok
  db.query("PRAGMA wal_checkpoint(TRUNCATE)", []) |> should.be_ok
  let assert Ok(good) = ffi.read_file_bin(path)
  ffi.write_file_utf8(path, string.repeat("no database ", 1000))
  |> should.be_ok
  list.any(everyone(), result.is_error) |> should.be_true
  values() |> should.equal(Error("file is not a database"))
  db.transaction(fn() { values() }) |> should.be_error
  ffi.write_file_bin(path, good) |> should.be_ok
  everyone() |> should.equal(list.repeat(Ok([301]), 8))
}
