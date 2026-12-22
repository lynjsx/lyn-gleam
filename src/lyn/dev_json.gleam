//// What a call to Studio's or the Admin Console's API sends, and values as their pages
//// can show them (the same in every Lyn port).
////
//// A body is a JSON object, read by field. A field of the wrong type is a 422 that names
//// it, never a conversion: `"allowWrite": "false"` must not allow writes, and an id in a
//// list is nobody's id.

import gleam/float
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import lyn/ffi
import lyn/http.{type Request}
import lyn/json.{type JVal, JArr, JBool, JFloat, JInt, JNull, JObj, JStr}

/// Why a call isn't answered.
pub type Refused {
  Refused(status: Int, message: String)
}

/// The largest whole number that JavaScript keeps exactly: 2^53 - 1
const max_number = 9_007_199_254_740_991

/// The request's body; an empty one has no fields.
pub fn body(req: Request) -> Result(JVal, Refused) {
  let parsed = {
    use text <- result.try(ffi.utf8_from_bin(req.body))
    case string.trim(text) {
      "" -> Ok(JObj([]))
      _ -> json.parse(text)
    }
  }
  case parsed {
    Ok(JObj(_) as fields) -> Ok(fields)
    _ -> Error(Refused(400, "Send a JSON object"))
  }
}

fn wrong(key: String, what: String) -> Result(a, Refused) {
  Error(Refused(422, "\"" <> key <> "\" " <> what))
}

/// Text (or a number, as text); "" when it is missing or null.
pub fn text(body: JVal, key: String) -> Result(String, Refused) {
  case json.get(body, key) {
    JNull -> Ok("")
    JStr(s) -> Ok(s)
    JInt(n) -> Ok(int.to_string(n))
    JFloat(f) -> Ok(float.to_string(f))
    _ -> wrong(key, "must be text")
  }
}

pub fn trimmed(body: JVal, key: String) -> Result(String, Refused) {
  text(body, key) |> result.map(string.trim)
}

/// Text that must be there: `status` and `message` say what is missing.
pub fn needed(
  body: JVal,
  key: String,
  status: Int,
  message: String,
) -> Result(String, Refused) {
  case trimmed(body, key) {
    Ok("") -> Error(Refused(status, message))
    other -> other
  }
}

/// An id as it was sent, a number or text. `JNull` when it is missing, null or empty.
pub fn id(body: JVal, key: String) -> Result(JVal, Refused) {
  case json.get(body, key) {
    JNull -> Ok(JNull)
    JInt(_) as v -> Ok(v)
    JStr(s) as v ->
      case string.trim(s) {
        "" -> Ok(JNull)
        _ -> Ok(v)
      }
    _ -> wrong(key, "must be an id: a whole number or text")
  }
}

/// The id of a row whose ids count up from 1; 0 when it is missing, null, empty or 0.
pub fn row_id(body: JVal, key: String) -> Result(Int, Refused) {
  use v <- result.try(id(body, key))
  case v, whole(v) {
    JNull, _ -> Ok(0)
    _, Ok(n) if n >= 0 && n <= 9_223_372_036_854_775_807 -> Ok(n)
    _, _ -> wrong(key, "must be a whole number, 1 or more")
  }
}

/// A whole number, brought into min..max.
pub fn number(
  body: JVal,
  key: String,
  default: Int,
  min: Int,
  max: Int,
) -> Result(Int, Refused) {
  case json.get(body, key) {
    JNull -> Ok(default)
    v ->
      case whole(v) {
        Ok(n) -> Ok(int.clamp(n, min, max))
        Error(_) -> wrong(key, "must be a whole number")
      }
  }
}

fn whole(v: JVal) -> Result(Int, Nil) {
  case v {
    JInt(n) -> Ok(n)
    JStr(s) ->
      case ffi.regex_match(string.trim(s), "\\A-?\\d{1,40}\\z") {
        True -> int.parse(string.trim(s))
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// On only for true (also 1): a field that switches something on must not do so by its
/// type.
pub fn flag(body: JVal, key: String) -> Result(Bool, Refused) {
  case json.get(body, key) {
    JBool(True) | JInt(1) | JStr("1") -> Ok(True)
    JBool(False) | JNull | JInt(0) | JStr("0") | JStr("") -> Ok(False)
    _ -> wrong(key, "must be true or false")
  }
}

/// A list of texts or whole numbers, as text; [] when it is missing or null.
pub fn texts(body: JVal, key: String) -> Result(List(String), Refused) {
  case json.get(body, key) {
    JNull -> Ok([])
    JArr(items) ->
      list.try_map(items, fn(v) {
        case v {
          JStr(s) -> Ok(s)
          JInt(n) -> Ok(int.to_string(n))
          _ -> wrong(key, "must hold only texts and whole numbers")
        }
      })
    _ -> wrong(key, "must be a list")
  }
}

/// A list of row ids (see `row_id`).
pub fn row_ids(body: JVal, key: String) -> Result(List(Int), Refused) {
  use found <- result.try(texts(body, key))
  list.try_map(found, fn(t) {
    case whole(JStr(t)) {
      Ok(n) if n >= 1 && n <= 9_223_372_036_854_775_807 -> Ok(n)
      _ -> wrong(key, "must hold ids: whole numbers, 1 or more")
    }
  })
}

/// Ids are compared as texts: 7 and "7" are the same row's, "7x" isn't 7.
pub fn same_id(a: JVal, b: JVal) -> Bool {
  case id_text(a), id_text(b) {
    Ok(x), Ok(y) -> x == y
    _, _ -> False
  }
}

pub fn id_text(v: JVal) -> Result(String, Nil) {
  case v {
    JStr(s) -> Ok(s)
    JInt(n) -> Ok(int.to_string(n))
    _ -> Error(Nil)
  }
}

/// A value as the page can show it: a whole number that JavaScript would round (past
/// 2^53) is a text. The same for what a list or an object holds.
pub fn cell(v: JVal) -> JVal {
  case v {
    JInt(n) if n > max_number || n < 0 - max_number -> JStr(int.to_string(n))
    JObj(pairs) -> JObj(list.map(pairs, fn(p) { #(p.0, cell(p.1)) }))
    JArr(items) -> JArr(list.map(items, cell))
    _ -> v
  }
}

/// `null` for an empty text.
pub fn or_null(s: String) -> JVal {
  case s {
    "" -> JNull
    _ -> JStr(s)
  }
}

pub fn strings(items: List(String)) -> JVal {
  JArr(list.map(items, JStr))
}
