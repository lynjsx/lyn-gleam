//// Validation Engine (H-23) & RFC 4180 CSV Parser/Builder.

import gleam/float
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import lyn/exact
import lyn/ffi
import lyn/json.{type JVal, JFloat, JInt}

/// Checks the fields of an object. The rules of a field are joined with `|`:
/// `required`, `email`, `url`, `int`, `numeric`, `min:N`, `max:N`, `in:a,b,c`.
///
/// `min` and `max` count characters. They compare numbers when the value is a number, or
/// with `int` or `numeric` among the rules: the password "99999" isn't "at least 8".
/// `email`, `url`, `in` and `max` look at the value as it is, blanks and line ends
/// included; the others leave out those around it.
/// A field that is empty only fails `required`. A rule with another name stops the
/// program, because it would check nothing.
pub fn validate(
  data: JVal,
  rules: List(#(String, String)),
) -> Result(Nil, List(#(String, String))) {
  let errs =
    list.flat_map(rules, fn(pair) {
      let #(field, rule_str) = pair
      let val = json.get(data, field)
      let whole = json.as_str(val)
      let text = string.trim(whole)
      let rs = exact.split(rule_str, "|") |> list.filter(fn(r) { r != "" })
      let counts = case val {
        JInt(_) | JFloat(_) -> True
        _ -> list.any(rs, list.contains(["int", "integer", "numeric"], _))
      }
      list.filter_map(rs, fn(rule) {
        case broken(rule, text, whole, counts) {
          "" -> Error(Nil)
          said -> Ok(#(field, field <> " " <> said))
        }
      })
    })
  case errs {
    [] -> Ok(Nil)
    _ -> Error(errs)
  }
}

/// What is wrong with the value, or "".
fn broken(rule: String, text: String, whole: String, counts: Bool) -> String {
  let unless = fn(ok, said) {
    case ok || text == "" {
      True -> ""
      False -> said
    }
  }
  case rule, exact.split_once(rule, ":") {
    "required", _ ->
      case text {
        "" -> "is required"
        _ -> ""
      }
    "email", _ ->
      unless(
        ffi.regex_match(whole, "\\A[^@\\s]+@[^@\\s]+\\.[^@\\s]+\\z"),
        "must be a valid email",
      )
    "int", _ | "integer", _ ->
      unless(result.is_ok(int.parse(text)), "must be an integer")
    "numeric", _ -> unless(result.is_ok(number(text)), "must be numeric")
    "url", _ ->
      unless(
        ffi.regex_match(whole, "\\Ahttps?://[^\\s]+\\z"),
        "must be a valid URL",
      )
    _, Ok(#("min", n)) ->
      unless(
        size(text, counts) >=. limit(rule, n),
        "must be at least " <> n <> unit(counts),
      )
    _, Ok(#("max", n)) ->
      unless(
        size(whole_or(text, whole, counts), counts) <=. limit(rule, n),
        "must be at most " <> n <> unit(counts),
      )
    _, Ok(#("in", names)) ->
      unless(
        list.contains(exact.split(names, ","), whole),
        "must be one of: " <> names,
      )
    _, _ -> panic as { "There is no validation rule \"" <> rule <> "\"" }
  }
}

fn whole_or(text: String, whole: String, counts: Bool) -> String {
  case counts {
    True -> text
    False -> whole
  }
}

fn number(text: String) -> Result(Float, Nil) {
  result.lazy_or(float.parse(text), fn() {
    result.map(int.parse(text), int.to_float)
  })
}

/// Text that should be a number and isn't has no size: `int` says what is wrong.
fn size(text: String, counts: Bool) -> Float {
  case counts {
    True -> result.unwrap(number(text), 0.0)
    False -> int.to_float(string.length(text))
  }
}

fn limit(rule: String, n: String) -> Float {
  case number(n) {
    Ok(v) -> v
    Error(_) ->
      panic as { "The validation rule \"" <> rule <> "\" needs a number" }
  }
}

fn unit(counts: Bool) -> String {
  case counts {
    True -> ""
    False -> " characters"
  }
}

// --- RFC 4180 CSV Builder & Parser ---

/// One cell. Text that a spreadsheet would run as a formula (it starts with = + - @, a
/// tab or a line break) gets a ' in front; numbers stay as they are.
pub fn csv_escape(cell: String) -> String {
  let runs =
    ffi.regex_match(cell, "^[=+\\-@\\t\\r\\n]") && result.is_error(number(cell))
  let cell = case runs {
    True -> "'" <> cell
    False -> cell
  }
  case ffi.regex_match(cell, "[,\"\\r\\n]") {
    True -> "\"" <> exact.replace(cell, "\"", "\"\"") <> "\""
    False -> cell
  }
}

pub fn csv_row(cells: List(String)) -> String {
  string.join(list.map(cells, csv_escape), ",")
}

/// The names in the first line, and the rows below it. A cell in quotes can hold
/// commas, quotes and line breaks.
pub fn csv_parse(raw: String) -> #(List(String), List(List(String))) {
  let rows =
    exact.replace(raw, "\r\n", "\n")
    |> string.to_graphemes
    |> csv_chars(False, [], [], [])
    |> list.filter(fn(row) { list.any(row, fn(c) { string.trim(c) != "" }) })
  case rows {
    [] -> #([], [])
    [names, ..rest] -> #(names, rest)
  }
}

fn csv_chars(
  chars: List(String),
  quoted: Bool,
  cell: List(String),
  row: List(String),
  rows: List(List(String)),
) -> List(List(String)) {
  let done = fn() { [string.concat(list.reverse(cell)), ..row] }
  case chars {
    [] -> list.reverse([list.reverse(done()), ..rows])
    ["\"", "\"", ..rest] if quoted ->
      csv_chars(rest, True, ["\"", ..cell], row, rows)
    ["\"", ..rest] -> csv_chars(rest, !quoted, cell, row, rows)
    [",", ..rest] if !quoted -> csv_chars(rest, False, [], done(), rows)
    ["\n", ..rest] if !quoted ->
      csv_chars(rest, False, [], [], [list.reverse(done()), ..rows])
    [c, ..rest] -> csv_chars(rest, quoted, [c, ..cell], row, rows)
  }
}
