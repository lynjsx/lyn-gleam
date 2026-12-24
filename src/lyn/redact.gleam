//// Takes secrets out of what the profiler keeps for Studio (`lyn/profiler`).
////
//// A value is a secret when its name says so (`password`, `apiKey`, `reset_token` …):
//// the name of a request field, of a server function's parameter, of the column that an
//// SQL value goes to. Text that can't be parsed (JSON that is cut off, a form, a page) is
//// searched for such names. A secret found in one place is also taken out wherever else
//// the request repeats it: its URL, a header, an SQL statement, an error message.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/float
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import lyn/dev_json
import lyn/exact
import lyn/ffi
import lyn/html
import lyn/json.{type JVal, JArr, JFloat, JInt, JObj, JStr}
import lyn/mask

const max_statement = 100_000

/// More of a text than this isn't searched.
const max_searched = 65_536

/// A column that isn't known (see `columns`).
const unknown = "?"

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
  list.any(secret_names, exact.contains(letters, _))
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
    JStr(s) -> inner_secrets(s, 0)
    JInt(_) | JFloat(_) if secret -> {
      let text = number(v)
      case exact.length(text) >= min_secret {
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
            True -> #(p.0, JStr(mask.dots))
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
      let text = queries(forget(s, secrets))
      let text = case holds_secret(text) {
        True -> mask.dots
        False -> text
      }
      let part = ffi.cut(text, max_text)
      case part == text {
        True -> JStr(text)
        False -> JStr(part <> "…")
      }
    }
    JInt(_) | JFloat(_) ->
      case list.contains(secrets, number(v)) {
        True -> JStr(mask.dots)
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
      True -> mask.dots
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
  let known = forget(text, secrets)
  let part = ffi.cut(known, max_searched)
  searched(part)
  <> case part == known {
    True -> ""
    False -> "… (truncated)"
  }
}

fn searched(text: String) -> String {
  let done = {
    // "password": "abc, the end may be missing
    use t <- result.try(mask_named(
      text,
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
      mask.urls(t),
      "\\$(?:2[abxy]|argon2id?)\\$[^\\s\"'<>&]+|pbkdf2_sha256\\$[^\\s\"'<>&]+|\\beyJ[\\w-]+\\.[\\w-]+\\.[\\w-]*",
      fn(_) { mask.dots },
    )
  }
  // (a pattern that gives up on a text says nothing about it)
  result.unwrap(done, mask.dots)
}

// --- An address in an address ---

/// How often an address may be encoded within others: `/login?next=%252Freset%253F…`.
const max_encoded = 4

/// `?name=value` or `&name=value`, as in the query of an address
const query_pattern = "([?&;]([^=&;?#\\s\"'<>]{1,200})=)([^&;#\\s\"'<>]+)"

/// A text without the values of sensitive names in the queries of its addresses, and
/// without an address in such a value that has a secret itself: `/login?next=/reset?token=`.
pub fn queries(text: String) -> String {
  use <- bool.guard(!exact.contains(text, "="), text)
  ffi.regex_replace_with(text, query_pattern, fn(groups) {
    case groups {
      [whole, before, name, value] ->
        case is_sensitive(html.url_decode(name)) || holds_secret(value) {
          True -> before <> mask.dots
          False -> whole
        }
      _ -> mask.dots
    }
  })
  |> result.unwrap(mask.dots)
}

/// Whether a value is an address with a secret in its query, however often it is encoded.
pub fn holds_secret(value: String) -> Bool {
  inner_secrets(value, 0) != []
}

/// The secrets in the queries of a value's addresses, as they are and encoded.
fn inner_secrets(value: String, decoded: Int) -> List(String) {
  let value = ffi.cut(value, max_searched)
  let has_one = exact.contains(value, "=") || exact.contains(value, "%")
  use <- bool.guard(!has_one || string.starts_with(value, mask.dots), [])
  let here =
    // (`?next=/x?token=abc` has two: a value ends at the next `?`)
    ffi.regex_find_all(
      value,
      "[?&;]([^=&;?#\\s\"'<>]{1,200})=([^&;?#\\s\"'<>]+)",
    )
    |> list.flat_map(fn(groups) {
      case groups {
        [name, inner] ->
          case is_sensitive(html.url_decode(name)) && inner != mask.dots {
            True -> [inner]
            False -> []
          }
        _ -> []
      }
    })
  case html.url_decode(value) {
    next if next == value -> here
    // (encoded more often than any program does: what it says isn't known)
    _ if decoded >= max_encoded -> [value]
    next -> list.append(here, inner_secrets(next, decoded + 1))
  }
}

/// Group 1 is what comes before the value, group 2 the name.
fn mask_named(text: String, pattern: String) -> Result(String, Nil) {
  use groups <- ffi.regex_replace_with(text, "(?s)" <> pattern)
  case groups {
    [whole, before, name] ->
      case
        is_sensitive(html.url_decode(name))
        || holds_secret(exact.drop_start(whole, exact.length(before)))
      {
        True -> before <> mask.dots
        False -> whole
      }
    _ -> mask.dots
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
        True -> before <> mask.dots
        False -> before <> result.unwrap(mask_open_list(rest), mask.dots)
      }
    _ -> mask.dots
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
        exact.replace(quoted, "%20", "+"),
        exact.slice(in_json, 1, exact.length(in_json) - 2),
        html.escape(s),
      ]
    })
    |> list.unique
  ffi.replace_any(text, forms, mask.dots)
}

// --- SQL ---

/// The columns that each placeholder's value is stored in or compared with, by its
/// number; `?` for one that the statement doesn't tell. `Error` for a statement that can't
/// be read, or has another number of placeholders than `given`.
@external(erlang, "lyn_sql_columns_ffi", "columns")
pub fn columns(sql: String, given: Int) -> Result(Dict(Int, List(String)), Nil)

/// A statement without secrets, at most 100,000 characters of it.
pub fn statement(sql: String, secrets: List(String)) -> String {
  // (the secrets go before the cut, which could leave half of one)
  mask.head(sql, 4 * max_statement + 4096)
  |> forget(secrets)
  |> mask.cut_with(max_statement, "… (cut at 100,000 characters)")
}

/// The values of a statement: masked when one of the columns they are stored in or
/// compared with is a sensitive one, when they repeat a secret of the request, or are a
/// password hash; and texts whose column isn't known (`INSERT INTO users VALUES (?)`).
pub fn bindings(
  sql: String,
  bindings: List(JVal),
  secrets: List(String),
) -> JVal {
  let kept = list.take(bindings, max_entries)
  let given = list.length(bindings)
  let columns = case kept {
    [] -> dict.new()
    _ -> columns(sql, given) |> result.unwrap(dict.new())
  }
  let shown =
    list.index_map(kept, fn(v, i) {
      let of = dict.get(columns, i + 1) |> result.unwrap([unknown])
      let secret = case v {
        JStr(s) ->
          list.contains(of, unknown)
          || list.contains(secrets, s)
          || ffi.regex_match(
            s,
            "\\A(?:pbkdf2_sha256|\\$(?:2[abxy]|argon2id?))\\$",
          )
        _ -> list.contains(secrets, number(v))
      }
      case secret || list.any(of, is_sensitive) {
        True -> JStr(mask.dots)
        False -> shown(v, secrets, 1)
      }
    })
  case given - max_entries {
    more if more > 0 -> JArr(list.append(shown, [more_of(more)]))
    _ -> JArr(shown)
  }
}
