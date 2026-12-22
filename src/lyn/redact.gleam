//// Takes secrets out of what the profiler keeps for Studio (`lyn/profiler`).
////
//// A value is a secret when its name says so (`password`, `apiKey`, `reset_token` …):
//// the name of a request field, of a server function's parameter, of the column that an
//// SQL value goes to. Text that can't be parsed (JSON that is cut off, a form, a page) is
//// searched for such names. A secret found in one place is also taken out wherever else
//// the request repeats it: its URL, a header, an SQL statement, an error message.

import gleam/bool
import gleam/float
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import lyn/db
import lyn/dev_json
import lyn/ffi
import lyn/html
import lyn/json.{type JVal, JArr, JFloat, JInt, JObj, JStr}

pub const mask = "••••••••"

const secret_headers = [
  "cookie", "set-cookie", "authorization", "x-csrf-token", "x-api-key",
  "proxy-authorization",
]

/// Parts of names, compared without their `_`, `-` and capitals.
const secret_names = [
  "password", "passwd", "pwd", "passphrase", "secret", "token", "apikey",
  "privatekey", "credential", "authorization", "creditcard", "cardnumber", "cvv",
]

const max_depth = 6

const max_entries = 100

const max_text = 1024

/// A shorter secret is in every text, so only its own place is masked.
const min_secret = 4

pub fn is_sensitive(name: String) -> Bool {
  let letters = ffi.regex_replace_all(string.lowercase(name), "[^a-z0-9]+", "")
  list.any(secret_names, string.contains(letters, _))
  // (`user_ssn` and `userSSN`, not `className`)
  || ffi.regex_match(
    name,
    "(?i:(?<![A-Za-z])ssn(?![a-z]))|(?<=[a-z])S(?:SN|sn)(?![a-z])",
  )
}

// --- What the secrets are ---

/// The values under sensitive names in this value, whose own name is given ("" for
/// none).
pub fn secrets(name: String, v: JVal) -> List(String) {
  collect(v, is_sensitive(name), 0) |> list.unique
}

pub fn pair_secrets(pairs: List(#(String, String))) -> List(String) {
  secrets("", JObj(list.map(pairs, fn(p) { #(p.0, JStr(p.1)) })))
}

fn collect(v: JVal, secret: Bool, depth: Int) -> List(String) {
  use <- bool.guard(depth > max_depth, [])
  case v {
    JObj(pairs) ->
      list.flat_map(pairs, fn(p) {
        collect(p.1, secret || is_sensitive(p.0), depth + 1)
      })
    JArr(items) -> list.flat_map(items, collect(_, secret, depth + 1))
    JStr(s) if secret && s != "" -> [s]
    JInt(_) | JFloat(_) if secret -> {
      let text = number(v)
      case string.length(text) >= min_secret {
        True -> [text]
        False -> []
      }
    }
    _ -> []
  }
}

// --- Values ---

/// A value small enough to keep, with every secret masked.
pub fn value(v: JVal, secrets: List(String)) -> JVal {
  shown(v, secrets, 0)
}

fn shown(v: JVal, secrets: List(String), depth: Int) -> JVal {
  use <- bool.guard(depth > max_depth, JStr("…"))
  case v {
    JObj(pairs) -> {
      let kept =
        list.take(pairs, max_entries)
        |> list.map(fn(p) {
          case is_sensitive(p.0) {
            True -> #(p.0, JStr(mask))
            False -> #(p.0, shown(p.1, secrets, depth + 1))
          }
        })
      case list.length(pairs) - max_entries {
        more if more > 0 -> JObj(list.append(kept, [#("…", more_of(more))]))
        _ -> JObj(kept)
      }
    }
    JArr(items) -> {
      let kept =
        list.take(items, max_entries) |> list.map(shown(_, secrets, depth + 1))
      case list.length(items) - max_entries {
        more if more > 0 -> JArr(list.append(kept, [more_of(more)]))
        _ -> JArr(kept)
      }
    }
    JStr(s) -> {
      let text = forget(s, secrets)
      let part = ffi.cut(text, max_text)
      case part == text {
        True -> JStr(text)
        False -> JStr(part <> "…")
      }
    }
    JInt(_) | JFloat(_) ->
      case list.contains(secrets, number(v)) {
        True -> JStr(mask)
        False -> dev_json.cell(v)
      }
    _ -> v
  }
}

fn more_of(n: Int) -> JVal {
  JStr("(" <> int.to_string(n) <> " more)")
}

fn number(v: JVal) -> String {
  case v {
    JInt(n) -> int.to_string(n)
    JFloat(f) -> float.to_string(f)
    _ -> ""
  }
}

/// Headers: those that sign somebody in, and any with a sensitive name, are masked; the
/// others are text (Referer and Location have URLs in them).
pub fn headers(
  headers: List(#(String, String)),
  secrets: List(String),
) -> JVal {
  list.fold(headers, [], fn(acc, h) {
    let secret =
      list.contains(secret_headers, string.lowercase(h.0)) || is_sensitive(h.0)
    let shown = case secret {
      True -> mask
      False -> text(h.1, secrets)
    }
    let all = case list.key_find(acc, h.0) {
      Ok(before) if before != shown -> before <> ", " <> shown
      _ -> shown
    }
    list.key_set(acc, h.0, all)
  })
  |> list.map(fn(p) { #(p.0, JStr(p.1)) })
  |> JObj
}

// --- Text ---

/// Masks the values of sensitive names in text that isn't parsed: JSON that is cut off
/// or broken, a form or a URL's query, the parts of a multipart body, the fields of a
/// page; and tokens and password hashes anywhere.
pub fn text(text: String, secrets: List(String)) -> String {
  let done = {
    // "password": "abc, the end may be missing
    use t <- result.try(mask_named(
      forget(text, secrets),
      "(\"((?:[^\"\\\\]|\\\\.)*+)\"\\s*:\\s*)(?:\"(?:[^\"\\\\]|\\\\.)*+\"?|[^\\s,}\\]\"\\[{]+)",
    ))
    use t <- result.try(mask_open_list(t))
    use t <- result.try(mask_named(
      t,
      "((?:^|[?&;\\s])([^=&?;\\s\"<>]{1,200})=)[^&;\\s\"<>]+",
    ))
    use t <- result.try(mask_named(
      t,
      "(\\bname=\"([^\"]*)\"[^\\r\\n]*(?:\\r?\\n[^\\r\\n]+)*\\r?\\n\\r?\\n)(?:(?!\\r?\\n--).)+",
    ))
    use t <- result.try(mask_named(
      t,
      "(\\bname=\"([^\"]*)\"[^<>]*?\\s(?:value|content)=\")[^\"]+",
    ))
    ffi.regex_replace_with(
      t,
      "\\$(?:2[abxy]|argon2id?)\\$[^\\s\"'<>&]+|pbkdf2_sha256\\$[^\\s\"'<>&]+|\\beyJ[\\w-]+\\.[\\w-]+\\.[\\w-]*",
      fn(_) { mask },
    )
  }
  // (a pattern that gives up on a text says nothing about it)
  result.unwrap(done, mask)
}

/// Group 1 is what comes before the value, group 2 the name.
fn mask_named(text: String, pattern: String) -> Result(String, Nil) {
  use groups <- ffi.regex_replace_with(text, "(?s)" <> pattern)
  case groups {
    [whole, before, name] ->
      case is_sensitive(html.url_decode(name)) {
        True -> before <> mask
        False -> whole
      }
    _ -> mask
  }
}

/// "tokens": [… or "args": […: where it ends isn't known here, and arguments go by
/// position. All that follows goes.
fn mask_open_list(text: String) -> Result(String, Nil) {
  use groups <- ffi.regex_replace_with(
    text,
    "(?s)(\"((?:[^\"\\\\]|\\\\.)*+)\"\\s*:\\s*[\\[{])(.*)\\z",
  )
  case groups {
    [_, before, name, rest] ->
      case name == "args" || is_sensitive(name) {
        True -> before <> mask
        False -> before <> result.unwrap(mask_open_list(rest), mask)
      }
    _ -> mask
  }
}

/// Takes out the values masked elsewhere, also as a URL, JSON or a page writes them.
pub fn forget(text: String, secrets: List(String)) -> String {
  let forms =
    secrets
    |> list.filter(fn(s) { ffi.bin_size(<<s:utf8>>) >= min_secret })
    |> list.flat_map(fn(s) {
      let quoted = html.url_encode(s)
      let in_json = json.encode(JStr(s))
      [
        s,
        quoted,
        string.replace(quoted, "%20", "+"),
        string.slice(in_json, 1, string.length(in_json) - 2),
        html.escape(s),
      ]
    })
    |> list.unique
  ffi.replace_any(text, forms, mask)
}

// --- SQL ---

/// The values of a statement: masked when they go to a sensitive column (`password =
/// ?`, the column list of an INSERT), repeat a secret of the request, or are a password
/// hash.
pub fn bindings(
  sql: String,
  bindings: List(JVal),
  secrets: List(String),
) -> JVal {
  let kept = list.take(bindings, max_entries)
  let columns = case kept {
    [] -> []
    _ -> columns(sql)
  }
  let shown =
    list.index_map(kept, fn(v, i) {
      let named =
        list.key_find(columns, i + 1)
        |> result.map(is_sensitive)
        |> result.unwrap(False)
      let secret = case v {
        JStr(s) ->
          list.contains(secrets, s)
          || ffi.regex_match(
            s,
            "\\A(?:pbkdf2_sha256|\\$(?:2[abxy]|argon2id?))\\$",
          )
        _ -> list.contains(secrets, number(v))
      }
      case named || secret {
        True -> JStr(mask)
        False -> shown(v, secrets, 1)
      }
    })
  case list.length(bindings) - max_entries {
    more if more > 0 -> JArr(list.append(shown, [more_of(more)]))
    _ -> JArr(shown)
  }
}

/// The number of each placeholder and the column it is compared with or written to.
fn columns(sql: String) -> List(#(Int, String)) {
  // Without texts and comments, so that a `?` in one isn't counted
  let plain =
    ffi.regex_replace_all(
      sql,
      "(?s)'(?:[^']|'')*+'|--[^\\n]*|/\\*.*?\\*/",
      "''",
    )
  let bare = ffi.regex_replace_all(_, "[\\s\"`\\[\\]]+", "")
  let #(names, values) = case
    ffi.regex_find_all(
      plain,
      "(?is)\\A\\s*(?:INSERT(?:\\s+OR\\s+\\w+)?|REPLACE)\\s+INTO\\s+([^\\s(]+)(?:\\s+AS\\s+\\w+)?\\s*(\\(([^)]*)\\)\\s*)?VALUES(.*)\\z",
    )
  {
    // Without a list of columns the values are the table's, in its order
    [[table, "", _, values]] -> {
      let table = bare(table)
      let table = result.unwrap(list.last(string.split(table, ".")), table)
      #(
        db.columns(table)
          |> result.unwrap([])
          |> list.map(fn(c) { c.name }),
        values,
      )
    }
    [[_, _, names, values]] -> #(
      string.split(names, ",") |> list.map(bare),
      values,
    )
    _ -> #([], "")
  }
  let head = string.length(plain) - string.length(values)
  let #(first, rest) = case string.split(plain, "?") {
    [first, ..rest] -> #(first, rest)
    [] -> #("", [])
  }
  list.take(rest, max_entries)
  |> list.fold(#(0, first, []), fn(state, part) {
    let #(last, before, acc) = state
    let n = case ffi.regex_find_all(part, "\\A(\\d{1,9})") {
      [[digits]] -> result.unwrap(int.parse(digits), last + 1)
      _ -> last + 1
    }
    let in_rows = string.drop_start(before, head)
    let column = case
      values != ""
      && string.length(before) >= head
      && !ffi.regex_match(in_rows, "(?i)\\b(?:ON\\s+CONFLICT|RETURNING)\\b")
    {
      True ->
        list.drop(names, row_position(<<in_rows:utf8>>, 0, 0))
        |> list.first
        |> result.unwrap("")
      False -> compared(before)
    }
    #(int.max(n, last), before <> "?" <> part, [#(n, column), ..acc])
  })
  |> fn(state) { state.2 }
}

/// How many values of the row that is open at the end of this text came before:
/// `(1, lower(?), ?`.
fn row_position(text: BitArray, depth: Int, n: Int) -> Int {
  case text {
    <<"(":utf8, rest:bytes>> if depth == 0 -> row_position(rest, 1, 0)
    <<"(":utf8, rest:bytes>> -> row_position(rest, depth + 1, n)
    <<")":utf8, rest:bytes>> -> row_position(rest, int.max(0, depth - 1), n)
    <<",":utf8, rest:bytes>> if depth == 1 -> row_position(rest, 1, n + 1)
    <<_, rest:bytes>> -> row_position(rest, depth, n)
    _ -> n
  }
}

fn compared(before: String) -> String {
  let tail = string.slice(before, int.max(0, string.length(before) - 200), 200)
  case
    ffi.regex_find_all(
      tail,
      "(?i)([A-Za-z_][A-Za-z0-9_]*)[\"`\\]]?\\s*(?:=|==|<>|!=|<=|>=|<|>|\\bLIKE|\\bGLOB|\\bIS(?:\\s+NOT)?|\\bIN\\s*\\((?:\\s*\\?\\d*\\s*,)*)\\s*(?:\\w+\\s*\\(\\s*)?\\z",
    )
  {
    [[column]] -> column
    _ -> ""
  }
}
