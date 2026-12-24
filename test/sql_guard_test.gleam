//// Studio's SQL Runner: `sql_guard` decides what is a single read, and what it lets
//// through runs with SQLite's query_only on, so that a write which got past the rules is
//// refused all the same. A read that is stopped, or that nobody waits for any more,
//// changes nothing for the next query: each gets its own answer.

import gleam/int
import gleam/list
import gleam/result
import gleam/string
import gleeunit/should
import lyn/db
import lyn/ffi
import lyn/json.{JInt}
import lyn/sql_guard

@external(erlang, "lyn_test_ffi", "crash_in_process")
fn crash_in_process(run: fn() -> a) -> Nil

@external(erlang, "lyn_test_ffi", "in_parallel")
fn in_parallel(n: Int, run: fn(Int) -> a) -> List(a)

const no_read =
  "a read starts with SELECT, WITH, VALUES, EXPLAIN, SHOW, DESCRIBE or PRAGMA"

const comment =
  "a comment is nested, not closed, or one that the server runs (/*! */)"

const blank = "it has a space outside quotes that is not an ordinary one"

pub fn reads_test() {
  list.each(
    [
      "SELECT 1", "select * from t;;", "  WITH x AS (SELECT 1) SELECT * FROM x",
      "VALUES (1), (2)", "EXPLAIN QUERY PLAN SELECT 1", "SHOW TABLES",
      "DESCRIBE t", "DESC t", "PRAGMA table_info(users)",
      "PRAGMA main.table_info(\"users\")", "PRAGMA user_version",
      "pragma Foreign_Key_List('t')", "SELECT 'it''s; DROP TABLE x' AS a",
      "SELECT \"a\"\"b\" FROM [my table]", "SELECT `x` FROM t",
      "SELECT 1 -- a comment; DROP\n", "SELECT 1 -- ends the text",
      "SELECT /* note */ 1", "SELECT 1 -- windows\r\n FROM t",
      "SELECT 'é ünï 🎉 </script>'", "SELECT 9007199254740993",
      "SELECT a.updated_at FROM t a", "SELECT \"insert\" FROM t",
      "SELECT max(id), count(*) FROM t", "SELECT 1e5, 2abc FROM t",
      "SHOW CREATE TABLE t",
    ],
    fn(sql) { #(sql, sql_guard.check(sql)) |> should.equal(#(sql, Ok(Nil))) },
  )
}

pub fn what_is_not_a_single_read_test() {
  list.each(
    [
      #("SELECT 1; SELECT 2", "only one statement at a time"),
      #("UPDATE t SET a = 1", no_read),
      #("", no_read),
      #(" ;; ", no_read),
      #("'SELECT'", no_read),
      #("SELECT * INTO copy FROM t", "INTO is not for reading"),
      #("SELECT 1.0INTO x", "INTO is not for reading"),
      #(
        "WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d",
        "DELETE is not for reading",
      ),
      #("SHOW x INTO y", "INTO is not for reading"),
      #("EXPLAIN ANALYZE SELECT 1", "ANALYZE is not for reading"),
      #(
        "SELECT load_extension('evil')",
        "LOAD_EXTENSION() does more than read the database",
      ),
      #(
        "SELECT \"writefile\"('x', 'y')",
        "WRITEFILE() does more than read the database",
      ),
      #("SELECT pg_sleep(10)", "PG_SLEEP() does more than read the database"),
      #("PRAGMA user_version = 5", "PRAGMA user_version would set a value"),
      #("PRAGMA journal_mode(WAL)", "PRAGMA journal_mode would set a value"),
      #("PRAGMA table_info(.)", "PRAGMA table_info would set a value"),
      #(
        "PRAGMA writable_schema",
        "PRAGMA writable_schema is not one of those that only read",
      ),
      #("PRAGMA", "PRAGMA  is not one of those that only read"),
      #("SELECT 1\u{0000}; DROP TABLE t", "it contains a NUL byte"),
      #(
        "SELECT 1 -- note\r; DROP TABLE t",
        "a comment contains a carriage return",
      ),
      #("SELECT /* a /* b */ 1", comment),
      #("SELECT /*! DROP */ 1", comment),
      #("SELECT /*+ hint */ 1", comment),
      #("SELECT 1 /* open", comment),
      #("SELECT 'open", "a quote is not closed"),
      #("SELECT [open", "a quote is not closed"),
      #("SELECT 1\u{00a0}INTO x", blank),
      #("SELECT 1\u{2028}; DROP", blank),
    ],
    fn(c) { #(c.0, sql_guard.check(c.0)) |> should.equal(#(c.0, Error(c.1))) },
  )
}

const endless =
  "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT COUNT(*) AS c FROM n"

fn with_table(run: fn() -> a) -> a {
  db.disconnect()
  db.connect("sqlite::memory:") |> should.be_ok
  db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, v)", []) |> should.be_ok
  use <- ffi.ensure(_, db.disconnect)
  run()
}

fn count() -> Int {
  let assert Ok(row) = db.first("SELECT COUNT(*) AS n FROM t", [])
  json.get_int(row, "n", -1)
}

/// The number that a query for this number answers.
fn own(n: Int) -> Int {
  let assert Ok(row) = db.first("SELECT ? AS mine", [JInt(n)])
  json.get_int(row, "mine", -1)
}

pub fn sqlite_refuses_a_write_in_a_read_test() {
  use <- with_table
  db.execute("INSERT INTO t (v) VALUES ('a')", []) |> should.be_ok
  let assert Ok(#([row], 1)) = db.read("SELECT * FROM t", 200, 1000)
  json.get_str(row, "v", "") |> should.equal("a")
  list.each(
    [
      "INSERT INTO t (v) VALUES ('b') RETURNING id", "DELETE FROM t",
      "DROP TABLE t", "CREATE TABLE u (a)", "WITH x AS (SELECT 1) DELETE FROM t",
      "SELECT 1; DELETE FROM t", "SELECT * FROM nothing_here", "SELEC 1", "",
    ],
    fn(sql) {
      #(sql, result.is_error(db.read(sql, 200, 1000)))
      |> should.equal(#(sql, True))
    },
  )
  count() |> should.equal(1)
  // The connection isn't left read-only
  db.execute("INSERT INTO t (v) VALUES ('c')", []) |> should.be_ok
  count() |> should.equal(2)
  // The first rows, and how many there are
  let assert Ok(#(rows, 1000)) =
    db.read(
      "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1000) SELECT i FROM n",
      2,
      5000,
    )
  list.map(rows, json.get_int(_, "i", 0)) |> should.equal([1, 2])
}

pub fn a_read_that_is_stopped_answers_nobody_else_test() {
  use <- with_table
  db.read(endless, 200, 100) |> should.be_error
  own(1) |> should.equal(1)
  own(2) |> should.equal(2)
  db.execute("INSERT INTO t (v) VALUES (1)", []) |> should.be_ok
  // The request that asked was closed: its process is gone while the read still runs
  list.each([3, 4, 5], fn(n) {
    crash_in_process(fn() { db.read(endless, 200, 400) })
    own(n) |> should.equal(n)
  })
  db.execute("INSERT INTO t (v) VALUES (2)", []) |> should.be_ok
  count() |> should.equal(2)
}

/// Slow and quick ones at once: each caller gets what it asked for.
pub fn every_caller_gets_its_own_answer_test() {
  use <- with_table
  let slow = fn(n) {
    "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 300000) SELECT COUNT(*) + "
    <> int.to_string(n)
    <> " AS mine FROM n"
  }
  in_parallel(8, fn(i) {
    case i % 2 {
      0 -> own(i)
      _ -> {
        let assert Ok(#([row], _)) = db.read(slow(i), 1, 20_000)
        json.get_int(row, "mine", -1) - 300_000
      }
    }
  })
  |> should.equal([1, 2, 3, 4, 5, 6, 7, 8])
}

pub fn what_a_read_shows_of_binary_and_large_values_test() {
  use <- with_table
  let assert Ok(#([row], _)) =
    db.read(
      "SELECT x'00ff' AS b, NULL AS n, 9007199254740993 AS big, 1.5 AS f, '</script> é 😀' AS s",
      1,
      1000,
    )
  json.get_str(row, "b", "") |> string.contains("2 bytes") |> should.be_true
  json.encode(row)
  |> string.contains("\"n\":null,\"big\":9007199254740993,\"f\":1.5")
  |> should.be_true
}
