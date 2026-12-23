//// SQLite3 WAL Driver, Parameterized QueryBuilder (H-21 identifier allowlist),
//// Transactions (rollback + after_commit), Migrations & ActiveRecord ORM ($fillable H-22).

import gleam/int
import gleam/list
import gleam/result
import gleam/string
import lyn/exact
import lyn/ffi
import lyn/json.{type JVal, JInt, JNull, JObj, JStr}

pub type QueryLog {
  QueryLog(sql: String, duration_ms: Int)
}

pub type ModelSpec {
  ModelSpec(table: String, primary_key: String, fillable: List(String))
}

const tx_depth_key = "db_tx_depth"

const tx_after_key = "db_tx_after"

const qlog_key = "db_query_log"

const qlog_on_key = "db_query_log_on"

@external(erlang, "lyn_sqlite_ffi", "open")
fn sqlite_open(path: String) -> Result(Nil, String)

@external(erlang, "lyn_sqlite_ffi", "close")
fn sqlite_close() -> Nil

@external(erlang, "lyn_sqlite_ffi", "is_open")
fn sqlite_is_open() -> Bool

@external(erlang, "lyn_sqlite_ffi", "run")
fn sqlite_run(
  sql: String,
  params: List(JVal),
) -> Result(#(List(JVal), Int, Int), String)

/// Runs a text of several statements, without parameters: for migrations.
@external(erlang, "lyn_sqlite_ffi", "script")
fn sqlite_script(sql: String) -> Result(#(List(JVal), Int, Int), String)

/// Compiles the SQLite driver if that wasn't done yet. `lyngl build` does it ahead.
@external(erlang, "lyn_sqlite_ffi", "build_driver")
pub fn build_driver() -> Result(String, String)

@external(erlang, "lyn_sqlite_ffi", "pin")
fn sqlite_pin() -> Result(Nil, String)

@external(erlang, "lyn_sqlite_ffi", "unpin")
fn sqlite_unpin() -> Nil

pub fn connect(dsn: String) -> Result(Nil, String) {
  let path = case string.starts_with(dsn, "sqlite:") {
    True -> exact.drop_start(dsn, 7)
    False -> dsn
  }
  sqlite_open(path)
}

pub fn disconnect() -> Nil {
  sqlite_close()
}

pub fn is_connected() -> Bool {
  sqlite_is_open()
}

/// H-21: Strict SQL identifier allowlist (letters, digits, underscore, optional dot for table.col).
pub fn safe_ident(ident: String) -> Result(String, String) {
  let trimmed = string.trim(ident)
  case
    ffi.regex_match(
      trimmed,
      "^[A-Za-z_][A-Za-z0-9_]*(\\.[A-Za-z_][A-Za-z0-9_]*)?$",
    )
  {
    True -> Ok(trimmed)
    False -> Error("Unsafe SQL identifier rejected (H-21): " <> trimmed)
  }
}

pub fn start_query_capture() -> Nil {
  ffi.pdict_put(qlog_on_key, True)
  ffi.pdict_put(qlog_key, [])
}

pub fn stop_query_capture() -> List(QueryLog) {
  ffi.pdict_put(qlog_on_key, False)
  case ffi.pdict_get(qlog_key) {
    Ok(v) -> list.reverse(ffi.unsafe_coerce(v))
    Error(_) -> []
  }
}

fn record_query(sql: String, dur_ms: Int) -> Nil {
  case ffi.pdict_get(qlog_on_key) {
    Ok(v) -> {
      let enabled: Bool = ffi.unsafe_coerce(v)
      case enabled {
        True -> {
          let cur: List(QueryLog) = case ffi.pdict_get(qlog_key) {
            Ok(l) -> ffi.unsafe_coerce(l)
            Error(_) -> []
          }
          ffi.pdict_put(qlog_key, [
            QueryLog(sql: sql, duration_ms: dur_ms),
            ..cur
          ])
        }
        False -> Nil
      }
    }
    Error(_) -> Nil
  }
}

pub fn query(sql: String, params: List(JVal)) -> Result(List(JVal), String) {
  case run(sql, params) {
    Ok(#(rows, _, _)) -> Ok(rows)
    Error(e) -> Error(e)
  }
}

fn run(
  sql: String,
  params: List(JVal),
) -> Result(#(List(JVal), Int, Int), String) {
  let t0 = ffi.now_ms()
  let res = sqlite_run(sql, params)
  record_query(sql, ffi.now_ms() - t0)
  res
}

/// The first row, or an error when there is none.
pub fn first(sql: String, params: List(JVal)) -> Result(JVal, String) {
  case query(sql, params) {
    Ok([row, ..]) -> Ok(row)
    Ok([]) -> Error("Not found")
    Error(e) -> Error(e)
  }
}

/// The first row, or `JNull` when there is none.
pub fn query_one(sql: String, params: List(JVal)) -> Result(JVal, String) {
  case query(sql, params) {
    Ok([first, ..]) -> Ok(first)
    Ok([]) -> Ok(JNull)
    Error(e) -> Error(e)
  }
}

/// Runs one writing statement. Returns the number of changed rows and the last new id.
pub fn execute(sql: String, params: List(JVal)) -> Result(#(Int, Int), String) {
  case run(sql, params) {
    Ok(#(_, changes, last_id)) -> Ok(#(changes, last_id))
    Error(e) -> Error(e)
  }
}

pub fn insert_get_id(sql: String, params: List(JVal)) -> Result(Int, String) {
  case execute(sql, params) {
    Ok(#(_, last_id)) -> Ok(last_id)
    Error(e) -> Error(e)
  }
}

pub fn scalar_int(sql: String, params: List(JVal), default: Int) -> Int {
  case query_one(sql, params) {
    Ok(JObj([#(_, v), ..])) -> json.as_int(v, default)
    _ -> default
  }
}

pub fn scalar_float(sql: String, params: List(JVal), default: Float) -> Float {
  case query_one(sql, params) {
    Ok(JObj([#(_, v), ..])) -> json.as_float(v, default)
    _ -> default
  }
}

pub fn scalar_str(sql: String, params: List(JVal), default: String) -> String {
  case query_one(sql, params) {
    Ok(JObj([#(_, v), ..])) -> json.as_str(v)
    _ -> default
  }
}

// --- Transactions (nested savepoint-safe + after_commit hooks) ---

pub fn after_commit(cb: fn() -> Nil) -> Nil {
  let depth: Int = case ffi.pdict_get(tx_depth_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> 0
  }
  case depth > 0 {
    True -> {
      let cur: List(fn() -> Nil) = case ffi.pdict_get(tx_after_key) {
        Ok(v) -> ffi.unsafe_coerce(v)
        Error(_) -> []
      }
      ffi.pdict_put(tx_after_key, list.append(cur, [cb]))
    }
    False -> cb()
  }
}

/// Runs `body` in a transaction of its own connection. An `Error` or a crash undoes
/// it all; inside another transaction it is a savepoint. `after_commit` callbacks run
/// only when the outermost transaction was committed.
pub fn transaction(body: fn() -> Result(a, String)) -> Result(a, String) {
  case tx_depth() {
    0 -> outer_transaction(body)
    depth -> savepoint(depth, body)
  }
}

fn tx_depth() -> Int {
  case ffi.pdict_get(tx_depth_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> 0
  }
}

fn outer_transaction(body: fn() -> Result(a, String)) -> Result(a, String) {
  use _ <- result.try(sqlite_pin())
  let outcome =
    ffi.ensure(
      fn() {
        use _ <- result.try(execute("BEGIN IMMEDIATE", []))
        ffi.pdict_put(tx_depth_key, 1)
        ffi.pdict_put(tx_after_key, [])
        case ffi.ensure_ok(body, fn() { execute("ROLLBACK", []) }) {
          Ok(val) ->
            case execute("COMMIT", []) {
              Ok(_) -> Ok(val)
              Error(e) -> {
                let _ = execute("ROLLBACK", [])
                Error(e)
              }
            }
          Error(e) -> {
            let _ = execute("ROLLBACK", [])
            Error(e)
          }
        }
      },
      fn() {
        ffi.pdict_put(tx_depth_key, 0)
        sqlite_unpin()
      },
    )
  let hooks: List(fn() -> Nil) = case ffi.pdict_get(tx_after_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
  ffi.pdict_put(tx_after_key, [])
  case outcome {
    Ok(_) -> list.each(hooks, fn(h) { h() })
    Error(_) -> Nil
  }
  outcome
}

fn savepoint(depth: Int, body: fn() -> Result(a, String)) -> Result(a, String) {
  let name = "lyn_sp_" <> int.to_string(depth)
  let hooks_before = ffi.pdict_get(tx_after_key)
  let undo = fn() {
    let _ = execute("ROLLBACK TO SAVEPOINT " <> name, [])
    let _ = execute("RELEASE SAVEPOINT " <> name, [])
    // Callbacks that the undone part asked for must not run.
    case hooks_before {
      Ok(h) -> ffi.pdict_put(tx_after_key, h)
      Error(_) -> Nil
    }
  }
  use _ <- result.try(execute("SAVEPOINT " <> name, []))
  ffi.pdict_put(tx_depth_key, depth + 1)
  let outcome =
    ffi.ensure(fn() { ffi.ensure_ok(body, undo) }, fn() {
      ffi.pdict_put(tx_depth_key, depth)
    })
  case outcome {
    Ok(val) ->
      case execute("RELEASE SAVEPOINT " <> name, []) {
        Ok(_) -> Ok(val)
        Error(e) -> Error(e)
      }
    Error(e) -> {
      undo()
      Error(e)
    }
  }
}

// --- Parameterized QueryBuilder Helpers (H-21) ---

pub fn select_where(
  table: String,
  cols: List(String),
  wheres: List(#(String, JVal)),
  order_by: String,
  limit: Int,
) -> Result(List(JVal), String) {
  case safe_ident(table) {
    Error(e) -> Error(e)
    Ok(t) -> {
      let col_res = case cols {
        [] -> Ok("*")
        cs ->
          case list.try_map(cs, safe_ident) {
            Ok(safe_cs) -> Ok(string.join(safe_cs, ", "))
            Error(e) -> Error(e)
          }
      }
      case col_res {
        Error(e) -> Error(e)
        Ok(col_sql) ->
          case build_where(wheres) {
            Error(e) -> Error(e)
            Ok(#(w_sql, params)) -> {
              let ord_res = case string.trim(order_by) {
                "" -> Ok("")
                o ->
                  case exact.split(string.trim(o), " ") {
                    [c] ->
                      case safe_ident(c) {
                        Ok(sc) -> Ok(" ORDER BY " <> sc)
                        Error(e) -> Error(e)
                      }
                    [c, dir] -> {
                      let du = string.uppercase(dir)
                      case safe_ident(c), du == "ASC" || du == "DESC" {
                        Ok(sc), True -> Ok(" ORDER BY " <> sc <> " " <> du)
                        Error(e), _ -> Error(e)
                        _, False -> Error("Unsafe ORDER BY direction (H-21)")
                      }
                    }
                    _ -> Error("Unsafe ORDER BY clause (H-21)")
                  }
              }
              case ord_res {
                Error(e) -> Error(e)
                Ok(ord_sql) -> {
                  let lim_sql = case limit > 0 {
                    True -> " LIMIT " <> int.to_string(limit)
                    False -> ""
                  }
                  query(
                    "SELECT "
                      <> col_sql
                      <> " FROM "
                      <> t
                      <> w_sql
                      <> ord_sql
                      <> lim_sql,
                    params,
                  )
                }
              }
            }
          }
      }
    }
  }
}

pub fn insert_row(
  table: String,
  data: List(#(String, JVal)),
) -> Result(Int, String) {
  case safe_ident(table) {
    Error(e) -> Error(e)
    Ok(t) ->
      case list.try_map(data, fn(p) { safe_ident(p.0) }) {
        Error(e) -> Error(e)
        Ok(cols) -> {
          let phs = list.map(cols, fn(_) { "?" })
          let vals = list.map(data, fn(p) { p.1 })
          let sql =
            "INSERT INTO "
            <> t
            <> " ("
            <> string.join(cols, ", ")
            <> ") VALUES ("
            <> string.join(phs, ", ")
            <> ")"
          insert_get_id(sql, vals)
        }
      }
  }
}

pub fn update_rows(
  table: String,
  data: List(#(String, JVal)),
  wheres: List(#(String, JVal)),
) -> Result(Int, String) {
  case safe_ident(table) {
    Error(e) -> Error(e)
    Ok(t) ->
      case list.try_map(data, fn(p) { safe_ident(p.0) }) {
        Error(e) -> Error(e)
        Ok(cols) ->
          case build_where(wheres) {
            Error(e) -> Error(e)
            Ok(#(w_sql, w_params)) -> {
              let sets = list.map(cols, fn(c) { c <> " = ?" })
              let vals = list.append(list.map(data, fn(p) { p.1 }), w_params)
              let sql =
                "UPDATE " <> t <> " SET " <> string.join(sets, ", ") <> w_sql
              case execute(sql, vals) {
                Ok(#(changes, _)) -> Ok(changes)
                Error(e) -> Error(e)
              }
            }
          }
      }
  }
}

pub fn delete_rows(
  table: String,
  wheres: List(#(String, JVal)),
) -> Result(Int, String) {
  case safe_ident(table) {
    Error(e) -> Error(e)
    Ok(t) ->
      case build_where(wheres) {
        Error(e) -> Error(e)
        Ok(#(w_sql, w_params)) ->
          case execute("DELETE FROM " <> t <> w_sql, w_params) {
            Ok(#(changes, _)) -> Ok(changes)
            Error(e) -> Error(e)
          }
      }
  }
}

fn build_where(
  wheres: List(#(String, JVal)),
) -> Result(#(String, List(JVal)), String) {
  case wheres {
    [] -> Ok(#("", []))
    ws ->
      case list.try_map(ws, fn(p) { safe_ident(p.0) }) {
        Error(e) -> Error(e)
        Ok(cols) -> {
          let clauses = list.map(cols, fn(c) { c <> " = ?" })
          let params = list.map(ws, fn(p) { p.1 })
          Ok(#(" WHERE " <> string.join(clauses, " AND "), params))
        }
      }
  }
}

// --- ActiveRecord ORM with H-22 $fillable Mass-Assignment Protection ---

pub fn model_create(
  spec: ModelSpec,
  attrs: List(#(String, JVal)),
) -> Result(JVal, String) {
  let allowed = list.filter(attrs, fn(p) { list.contains(spec.fillable, p.0) })
  case allowed {
    [] ->
      Error("No fillable attributes provided for " <> spec.table <> " (H-22)")
    _ ->
      case insert_row(spec.table, allowed) {
        Error(e) -> Error(e)
        Ok(id) -> model_find(spec, id)
      }
  }
}

pub fn model_find(spec: ModelSpec, id: Int) -> Result(JVal, String) {
  case select_where(spec.table, [], [#(spec.primary_key, JInt(id))], "", 1) {
    Ok([row, ..]) -> Ok(row)
    Ok([]) -> Ok(JNull)
    Error(e) -> Error(e)
  }
}

pub fn model_update(
  spec: ModelSpec,
  id: Int,
  attrs: List(#(String, JVal)),
) -> Result(JVal, String) {
  let allowed = list.filter(attrs, fn(p) { list.contains(spec.fillable, p.0) })
  case allowed {
    [] -> model_find(spec, id)
    _ ->
      case update_rows(spec.table, allowed, [#(spec.primary_key, JInt(id))]) {
        Error(e) -> Error(e)
        Ok(_) -> model_find(spec, id)
      }
  }
}

pub fn model_delete(spec: ModelSpec, id: Int) -> Result(Int, String) {
  delete_rows(spec.table, [#(spec.primary_key, JInt(id))])
}

// --- SQL Migrations ---

pub fn ensure_migrations_table() -> Result(Nil, String) {
  case
    execute(
      "CREATE TABLE IF NOT EXISTS _lyn_migrations (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL UNIQUE, batch INTEGER NOT NULL, applied_at INTEGER NOT NULL)",
      [],
    )
  {
    Ok(_) -> Ok(Nil)
    Error(e) -> Error(e)
  }
}

pub fn migrate(
  migrations: List(#(String, String, String)),
) -> Result(List(String), String) {
  case ensure_migrations_table() {
    Error(e) -> Error(e)
    Ok(_) -> {
      let applied = case query("SELECT name FROM _lyn_migrations", []) {
        Ok(rows) -> list.map(rows, fn(r) { json.get_str(r, "name", "") })
        Error(_) -> []
      }
      let next_batch =
        scalar_int("SELECT COALESCE(MAX(batch), 0) FROM _lyn_migrations", [], 0)
        + 1
      let pending =
        list.filter(migrations, fn(m) { !list.contains(applied, m.0) })
      list.try_map(pending, fn(m) {
        let #(name, up_sql, _) = m
        // all of a migration or none of it
        transaction(fn() {
          use _ <- result.try(sqlite_script(up_sql))
          execute(
            "INSERT INTO _lyn_migrations (name, batch, applied_at) VALUES (?, ?, ?)",
            [JStr(name), JInt(next_batch), JInt(ffi.now_sec())],
          )
        })
        |> result.replace(name)
        |> result.map_error(fn(e) { "Migration " <> name <> " failed: " <> e })
      })
    }
  }
}

/// The migrations of a folder, in the order of their names: `<name>.sql` files.
/// What follows a line `-- down` undoes the rest.
pub fn migration_files(dir: String) -> List(#(String, String, String)) {
  ffi.list_dir(dir)
  |> result.unwrap([])
  |> list.filter(string.ends_with(_, ".sql"))
  |> list.sort(string.compare)
  |> list.filter_map(fn(file) {
    use text <- result.map(ffi.read_file_utf8(dir <> "/" <> file))
    let #(up, down) =
      exact.split_once(exact.replace(text, "\r\n", "\n"), "\n-- down\n")
      |> result.unwrap(#(text, ""))
    #(exact.drop_end(file, 4), up, down)
  })
}

pub fn rollback(
  migrations: List(#(String, String, String)),
) -> Result(List(String), String) {
  case ensure_migrations_table() {
    Error(e) -> Error(e)
    Ok(_) -> {
      let last_batch =
        scalar_int("SELECT COALESCE(MAX(batch), 0) FROM _lyn_migrations", [], 0)
      case last_batch == 0 {
        True -> Ok([])
        False ->
          case
            query(
              "SELECT name FROM _lyn_migrations WHERE batch = ? ORDER BY id DESC",
              [JInt(last_batch)],
            )
          {
            Error(e) -> Error(e)
            Ok(rows) ->
              list.try_map(rows, fn(r) {
                let name = json.get_str(r, "name", "")
                case list.find(migrations, fn(m) { m.0 == name }) {
                  Ok(#(_, _, down_sql)) if down_sql != "" ->
                    transaction(fn() {
                      use _ <- result.try(sqlite_script(down_sql))
                      execute("DELETE FROM _lyn_migrations WHERE name = ?", [
                        JStr(name),
                      ])
                    })
                    |> result.replace(name)
                  _ ->
                    Error(
                      "Migration "
                      <> name
                      <> " can't be undone: it has no `-- down` part",
                    )
                }
              })
          }
      }
    }
  }
}
