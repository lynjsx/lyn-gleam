//// Text functions that see every sign. `gleam/string` works with characters as people see them: a quote with an accent
//// after it (U+0301) is one character to it, and not a quote. Browsers, file systems and databases read the quote. So
//// whatever looks for a sign with a meaning (quotes, slashes, dots, colons), or cuts at one, uses these functions, which
//// compare bytes and count code points.

import gleam/list
import gleam/string

/// Every `pattern` in the text becomes `with`. An empty pattern changes nothing.
@external(erlang, "lyn_exact_ffi", "replace")
pub fn replace(
  in text: String,
  each pattern: String,
  with with: String,
) -> String

/// The parts between the separators. An empty separator gives one part per code point.
pub fn split(text: String, on separator: String) -> List(String) {
  case separator {
    "" -> signs(text)
    _ -> do_split(text, separator)
  }
}

@external(erlang, "lyn_exact_ffi", "split")
fn do_split(text: String, separator: String) -> List(String)

/// What is before and after the first separator.
@external(erlang, "lyn_exact_ffi", "split_once")
pub fn split_once(
  text: String,
  on separator: String,
) -> Result(#(String, String), Nil)

@external(erlang, "lyn_exact_ffi", "contains")
pub fn contains(does text: String, contain part: String) -> Bool

/// How many code points there are.
@external(erlang, "lyn_exact_ffi", "length")
pub fn length(text: String) -> Int

/// The text without its first code points.
@external(erlang, "lyn_exact_ffi", "drop_start")
pub fn drop_start(from text: String, up_to count: Int) -> String

/// The text without its last code points.
pub fn drop_end(from text: String, up_to count: Int) -> String {
  case count <= 0 {
    True -> text
    False -> first(text, length(text) - count)
  }
}

/// Some code points from a place on. A place before 0 counts from the end.
pub fn slice(from text: String, at_index at: Int, length count: Int) -> String {
  case at < 0, count <= 0 {
    _, True -> ""
    False, _ -> first(drop_start(text, at), count)
    True, _ -> {
      let from = length(text) + at
      case from < 0 {
        True -> ""
        False -> first(drop_start(text, from), count)
      }
    }
  }
}

@external(erlang, "lyn_exact_ffi", "first")
fn first(text: String, count: Int) -> String

/// The first code point and the rest.
pub fn pop(text: String) -> Result(#(String, String), Nil) {
  case string.to_utf_codepoints(first(text, 1)) {
    [] -> Error(Nil)
    [c, ..] -> Ok(#(string.from_utf_codepoints([c]), drop_start(text, 1)))
  }
}

/// Each code point as a text of its own.
pub fn signs(text: String) -> List(String) {
  string.to_utf_codepoints(text)
  |> list.map(fn(c) { string.from_utf_codepoints([c]) })
}
