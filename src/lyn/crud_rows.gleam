//// The rows behind the pages that `lyngl make:crud` and Studio write (`lyn/crud`):
//// `call("crud_list", …)`, `call("crud_save", …)` and `call("crud_delete", …)`.
////
//// They read and write one table, and only the columns that the page names. They don't ask
//// who is there: the page's own functions carry `@Permission`, and only those can be
//// called by a browser.

import gleam/bool
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import lyn/db.{type Column}
import lyn/dev_json
import lyn/exact
import lyn/ffi
import lyn/json.{type JVal, JArr, JBool, JFloat, JInt, JNull, JObj, JStr}
import lyn/ssr

/// The functions this gives to every app.
pub const names = ["crud_list", "crud_save", "crud_delete"]

pub const per_page = 25

/// The most rows of a list that isn't cut into pages.
const max_rows = 10_000

/// Gives the functions to the app's pages.
pub fn ready() -> Nil {
  ssr.register_fn("crud_list", fn(args) {
    case args {
      [JStr(table), columns, JObj(_) as query] ->
        case page_of(table, texts(columns), query) {
          Ok(page) -> page
          Error(why) -> panic as why
        }
      _ -> panic as "crud_list needs a table, its columns and what to show"
    }
  })
  ssr.register_fn("crud_save", fn(args) {
    case args {
      [JStr(table), columns, key, JObj(_) as values] ->
        case save(table, texts(columns), key, values) {
          Ok(_) -> JStr("")
          Error(why) -> JStr(why)
        }
      _ -> panic as "crud_save needs a table, its columns, a key and the values"
    }
  })
  ssr.register_fn("crud_delete", fn(args) {
    case args {
      [JStr(table), key] ->
        case delete(table, key) {
          Ok(_) -> JStr("")
          Error(why) -> JStr(why)
        }
      _ -> panic as "crud_delete needs a table and a key"
    }
  })
}

fn texts(v: JVal) -> List(String) {
  json.as_list(v) |> list.map(json.as_str)
}

// --- Columns ---

/// What a column holds, by its declared type.
pub type Kind {
  Text
  Whole
  Number
  Switch
  Bytes
}

pub fn kind(column_type: String) -> Kind {
  let t = string.uppercase(column_type)
  let has = fn(words) { list.any(words, exact.contains(t, _)) }
  case
    has(["BOOL"]),
    has(["INT"]),
    has(["REAL", "FLOA", "DOUB", "NUM", "DEC"])
  {
    True, _, _ -> Switch
    _, True, _ -> Whole
    _, _, True -> Number
    _, _, _ ->
      case has(["BLOB"]) {
        True -> Bytes
        False -> Text
      }
  }
}

/// How a table's rows are told apart: its primary key, or the row's number.
pub type Key {
  /// `counted`: SQLite gives a new row its number.
  KeyColumn(column: Column, counted: Bool)
  RowNumber(name: String)
}

pub fn key_of(table: String, columns: List(Column)) -> Result(Key, String) {
  // (a column can have the name of the row's number: then another of its names is free)
  let free =
    list.find(["rowid", "_rowid_", "oid"], fn(name) {
      !list.any(columns, fn(c) { string.lowercase(c.name) == name })
    })
  let numbered = case free {
    Error(_) -> Error(Nil)
    Ok(name) ->
      db.query(
        "SELECT " <> name <> " FROM " <> db.quote_ident(table) <> " LIMIT 0",
        [],
      )
      |> result.replace(name)
      |> result.replace_error(Nil)
  }
  case list.filter(columns, fn(c) { c.pk > 0 }), numbered {
    [one], _ ->
      Ok(KeyColumn(
        one,
        numbered != Error(Nil) && string.uppercase(one.column_type) == "INTEGER",
      ))
    _, Ok(name) -> Ok(RowNumber(name))
    _, Error(_) ->
      Error(
        "The rows of the table "
        <> table
        <> " can't be told apart by one column: it has a primary key of several, and no rowid",
      )
  }
}

fn key_sql(key: Key) -> String {
  case key {
    KeyColumn(column, _) -> db.quote_ident(column.name)
    RowNumber(name) -> name
  }
}

/// The table's columns, its key, and those that the page names.
fn table_of(
  table: String,
  names: List(String),
) -> Result(#(Key, List(Column)), String) {
  use columns <- result.try(db.columns(table))
  use <- bool.guard(
    columns == [],
    Error("There is no table " <> table <> " yet: run `lyngl migrate`"),
  )
  use key <- result.try(key_of(table, columns))
  use used <- result.map(
    list.try_map(names, fn(name) {
      list.find(columns, fn(c) { c.name == name })
      |> result.replace_error(
        "The table " <> table <> " has no column " <> name,
      )
    }),
  )
  #(key, used)
}

// --- Reading ---

/// One page of a table: `{rows: [{key, values}], page, pages, total}`. `query` is
/// `{page, search, sort, down}`; page 0 is all rows (10,000 at most).
pub fn page_of(
  table: String,
  names: List(String),
  query: JVal,
) -> Result(JVal, String) {
  use #(key, columns) <- result.try(table_of(table, names))
  let from = " FROM " <> db.quote_ident(table)
  let search = case json.get(query, "search") {
    JStr(s) -> string.trim(s)
    _ -> ""
  }
  let #(where, params) = case search, columns {
    "", _ | _, [] -> #("", [])
    _, _ -> {
      let like = "%" <> escape_like(search) <> "%"
      #(
        " WHERE "
          <> string.join(
          list.map(columns, fn(c) {
            "CAST(" <> db.quote_ident(c.name) <> " AS TEXT) LIKE ? ESCAPE '\\'"
          }),
          " OR ",
        ),
        list.map(columns, fn(_) { JStr(like) }),
      )
    }
  }
  // (a name that the page doesn't show isn't sorted by)
  let sort = case json.get(query, "sort") {
    JStr(name) ->
      list.find(columns, fn(c) { c.name == name })
      |> result.map(fn(c) {
        db.quote_ident(c.name)
        <> case json.get(query, "down") {
          JBool(True) -> " DESC, "
          _ -> " ASC, "
        }
      })
      |> result.unwrap("")
    _ -> ""
  }
  use counted <- result.try(db.query(
    "SELECT COUNT(*) AS n" <> from <> where,
    params,
  ))
  let total = case counted {
    [row, ..] -> json.get_int(row, "n", 0)
    [] -> 0
  }
  let pages = int.max(1, { total + per_page - 1 } / per_page)
  let #(page, limit) = case json.get(query, "page") {
    JInt(0) -> #(0, max_rows)
    JInt(n) -> #(int.clamp(n, 1, pages), per_page)
    _ -> #(1, per_page)
  }
  use rows <- result.map(db.query(
    "SELECT "
      <> string.join(
      // (by place, not by name: a column can have the name of another's alias)
      list.index_map(
        [key_sql(key), ..list.map(columns, fn(c) { db.quote_ident(c.name) })],
        fn(sql, i) { sql <> " AS c" <> int.to_string(i) },
      ),
      ", ",
    )
      <> from
      <> where
      <> " ORDER BY "
      <> sort
      <> key_sql(key)
      <> " DESC LIMIT ? OFFSET ?",
    list.append(params, [
      JInt(limit),
      JInt(int.max(0, page - 1) * per_page),
    ]),
  ))
  JObj([
    #(
      "rows",
      JArr(
        list.map(rows, fn(row) {
          JObj([
            #("key", dev_json.cell(json.get(row, "c0"))),
            #(
              "values",
              JObj(
                list.index_map(columns, fn(c, i) {
                  let v = json.get(row, "c" <> int.to_string(i + 1))
                  #(c.name, shown(c, v))
                }),
              ),
            ),
          ])
        }),
      ),
    ),
    #("page", JInt(int.max(1, page))),
    #(
      "pages",
      JInt(case page {
        0 -> 1
        _ -> pages
      }),
    ),
    #("total", JInt(total)),
  ])
}

fn shown(column: Column, v: JVal) -> JVal {
  case kind(column.column_type), v {
    Switch, JInt(n) -> JBool(n != 0)
    _, _ -> dev_json.cell(v)
  }
}

fn escape_like(text: String) -> String {
  text
  |> exact.replace("\\", "\\\\")
  |> exact.replace("%", "\\%")
  |> exact.replace("_", "\\_")
}

// --- Writing ---

/// Adds a row (`key` null) or changes one; a column that isn't among the values stays as
/// it is. The error is for the form.
pub fn save(
  table: String,
  names: List(String),
  key: JVal,
  values: JVal,
) -> Result(Nil, String) {
  use #(own_key, columns) <- result.try(table_of(table, names))
  let is_new = key == JNull
  use given <- result.try(
    columns
    |> list.filter(fn(c) {
      // A row keeps its key; a number for a new row comes from SQLite when none is given
      is_new
      || own_key_name(own_key) != Ok(c.name)
      && json.has_key(values, c.name)
    })
    |> list.try_map(fn(c) {
      let v = case json.has_key(values, c.name) {
        True -> json.get(values, c.name)
        False -> JNull
      }
      use v <- result.map(converted(c, v))
      #(c, v)
    }),
  )
  use given <- result.try(
    list.try_map(given, fn(pair) {
      let #(c, v) = pair
      let needed =
        !c.nullable
        && !{ own_key_name(own_key) == Ok(c.name) && is_counted(own_key) }
      case v, needed, c.default {
        JNull, True, Error(_) -> Error(label(c.name) <> " is required")
        // (left out: the table's own default)
        JNull, True, Ok(_) if is_new -> Ok([])
        JNull, True, Ok(_) ->
          case kind(c.column_type) {
            Text -> Ok([#(c.name, JStr(""))])
            _ -> Error(label(c.name) <> " is required")
          }
        JNull, _, _ if is_new -> Ok([])
        _, _, _ -> Ok([#(c.name, v)])
      }
    })
    |> result.map(list.flatten),
  )
  let columns_sql = list.map(given, fn(p) { db.quote_ident(p.0) })
  let params = list.map(given, fn(p) { p.1 })
  let done = case is_new, given {
    True, [] ->
      db.execute(
        "INSERT INTO " <> db.quote_ident(table) <> " DEFAULT VALUES",
        [],
      )
    True, _ ->
      db.execute(
        "INSERT INTO "
          <> db.quote_ident(table)
          <> " ("
          <> string.join(columns_sql, ", ")
          <> ") VALUES ("
          <> string.join(list.map(given, fn(_) { "?" }), ", ")
          <> ")",
        params,
      )
    False, [] -> Ok(#(1, 0))
    False, _ ->
      db.execute(
        "UPDATE "
          <> db.quote_ident(table)
          <> " SET "
          <> string.join(list.map(columns_sql, fn(c) { c <> " = ?" }), ", ")
          <> " WHERE "
          <> key_sql(own_key)
          <> " = ?",
        list.append(params, [key]),
      )
  }
  case done {
    Ok(#(0, _)) if !is_new -> Error(gone)
    // (a trigger can leave the row out without an error)
    Ok(#(0, _)) -> Error("The database didn't take the row")
    Ok(_) -> Ok(Nil)
    Error(why) -> Error(refusal(why))
  }
}

const gone = "This row isn't there any more"

pub fn delete(table: String, key: JVal) -> Result(Nil, String) {
  use #(own_key, _) <- result.try(table_of(table, []))
  let done =
    db.execute(
      "DELETE FROM "
        <> db.quote_ident(table)
        <> " WHERE "
        <> key_sql(own_key)
        <> " = ?",
      [key],
    )
  case done {
    Ok(#(0, _)) -> Error(gone)
    Ok(_) -> Ok(Nil)
    Error(why) -> Error(refusal(why))
  }
}

fn own_key_name(key: Key) -> Result(String, Nil) {
  case key {
    KeyColumn(column, _) -> Ok(column.name)
    RowNumber(_) -> Error(Nil)
  }
}

fn is_counted(key: Key) -> Bool {
  case key {
    KeyColumn(_, counted) -> counted
    RowNumber(_) -> True
  }
}

/// What a form sent, as the column's own type; null for a field that was left empty.
fn converted(column: Column, v: JVal) -> Result(JVal, String) {
  let not = fn(what) { Error(label(column.name) <> " must be " <> what) }
  case v {
    JArr(_) | JObj(_) -> not("a single value")
    JBool(b) ->
      Ok(
        JInt(case b {
          True -> 1
          False -> 0
        }),
      )
    JNull -> {
      // (a box that nobody ticked isn't sent by every form)
      case kind(column.column_type), column.nullable {
        Switch, False -> Ok(JInt(0))
        _, _ -> Ok(JNull)
      }
    }
    JInt(_) -> in_range(v, column)
    JFloat(_) -> Ok(v)
    JStr(s) ->
      case kind(column.column_type), string.trim(s) {
        Text, "" -> Ok(JNull)
        Text, _ | Bytes, _ -> Ok(v)
        _, "" -> Ok(JNull)
        Whole, t ->
          case int.parse(t) {
            Ok(n) -> in_range(JInt(n), column)
            Error(_) -> not("a whole number")
          }
        Number, t ->
          case json.parse(t) {
            Ok(JInt(n)) -> in_range(JInt(n), column)
            Ok(JFloat(n)) -> Ok(JFloat(n))
            _ -> not("a number")
          }
        Switch, t ->
          Ok(
            JInt(
              case
                list.contains(["1", "true", "yes", "on"], string.lowercase(t))
              {
                True -> 1
                False -> 0
              },
            ),
          )
      }
  }
}

fn in_range(v: JVal, column: Column) -> Result(JVal, String) {
  case v {
    // SQLite's whole numbers have 64 bits
    JInt(n) if n > 9_223_372_036_854_775_807 || n < -9_223_372_036_854_775_808 ->
      Error(label(column.name) <> " is too large a number")
    _ -> Ok(v)
  }
}

/// SQLite's refusal in the words of the form. Other errors are for the log.
fn refusal(why: String) -> String {
  case
    ffi.regex_find_all(why, "UNIQUE constraint failed: [^.]*\\.([^,]+)"),
    exact.contains(why, "constraint failed")
  {
    [[column]], _ -> label(column) <> " is taken: another row has it"
    _, True -> why
    _, False -> {
      ffi.write_stderr("crud: " <> why <> "\n")
      "The row could not be saved"
    }
  }
}

/// `order_date` and `order-date` are "Order Date".
pub fn label(name: String) -> String {
  let words =
    ffi.regex_replace_all(name, "[_\\s-]+", " ")
    |> string.trim
    |> exact.split(" ")
    |> list.map(fn(w) {
      string.uppercase(exact.slice(w, 0, 1)) <> exact.drop_start(w, 1)
    })
    |> string.join(" ")
  case words {
    "" -> name
    _ -> words
  }
}
