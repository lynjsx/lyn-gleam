//// Where browser code came from, so that DevTools and VS Code show the `.lyngl` file and
//// stop on its lines.
////
//// The compiler marks each statement of an event with its place in the source (`mark`),
//// and where the event's code ends (`end_mark`). `strip` takes the marks out: that is what
//// production gets. `debug_script` starts a line at each mark, so that no line holds both
//// an event's statement and code that runs while the page loads, and adds a source map.
////
//// A mark is the character 1, the place (nothing at the end of an event), and the
//// character 2. Texts in browser code are JSON, which escapes both.

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/string
import lyn/ffi
import lyn/json.{JArr, JInt, JObj, JStr}

pub fn mark(place: Int) -> String {
  "\u{1}" <> int.to_string(place) <> "\u{2}"
}

pub const end_mark = "\u{1}\u{2}"

pub fn strip(code: String) -> String {
  case string.split(code, "\u{1}") {
    [_] | [] -> code
    [first, ..rest] ->
      string.concat([first, ..list.map(rest, fn(piece) { after(piece).1 })])
  }
}

/// The line of a piece, 0 at the end of an event, and its code.
fn after(piece: String) -> #(String, String) {
  case string.split_once(piece, "\u{2}") {
    Ok(found) -> found
    Error(_) -> #("", piece)
  }
}

/// The script of one component while developing, and its map. `line_of` gives the line of
/// a place. The map has the text of the events, at their lines, and nothing of the lines
/// between them: what only the server does stays off the page, also where a development
/// server is exposed by mistake.
pub fn debug_script(
  code: String,
  name: String,
  file: String,
  source: String,
  line_of: fn(Int) -> Int,
) -> #(String, String) {
  // browsers don't take a name with a space
  let url = "lyn:///" <> string.replace(name, " ", "-") <> ".js"
  let #(first, rest) = case string.split(code, "\u{1}") {
    [first, ..rest] -> #(first, rest)
    [] -> #("", [])
  }
  let pieces =
    list.map(rest, fn(piece) {
      let #(place, code) = after(piece)
      case int.parse(place) {
        Ok(p) -> #(line_of(p), code)
        Error(_) -> #(0, code)
      }
    })
  let script =
    string.join([first, ..list.map(pieces, fn(p) { p.1 })], "\n")
    <> "\n//# sourceURL="
    <> url
  case pieces {
    [] -> #(script, "")
    _ -> {
      let map =
        JObj([
          #("version", JInt(3)),
          #("file", JStr(url)),
          #("sources", JArr([JStr(ffi.file_url(file))])),
          #("sourcesContent", JArr([JStr(only_events(source, pieces))])),
          #("names", JArr([])),
          #("mappings", JStr(mappings([#(0, first), ..pieces]))),
        ])
        |> json.encode
      let inline = bit_array.base64_encode(<<map:utf8>>, True)
      #(
        script
          <> "\n//# sourceMappingURL=data:application/json;charset=utf-8;base64,"
          <> inline,
        map,
      )
    }
  }
}

/// Only the first line of a piece has a place in the source; those of events have one line.
fn mappings(pieces: List(#(Int, String))) -> String {
  let #(segments, _) =
    list.fold(pieces, #([], 1), fn(acc, piece) {
      let #(line, code) = piece
      let more = string.repeat(";", list.length(string.split(code, "\n")) - 1)
      case line {
        0 -> #([more, ..acc.0], acc.1)
        _ -> #(["AA" <> encode_vlq(line - acc.1) <> "A" <> more, ..acc.0], line)
      }
    })
  string.join(list.reverse(segments), ";")
}

fn only_events(source: String, pieces: List(#(Int, String))) -> String {
  let #(ranges, last) =
    list.fold(pieces, #([], Error(Nil)), fn(acc, piece) {
      let #(ranges, open) = acc
      case piece.0, open {
        0, Ok(range) -> #([range, ..ranges], Error(Nil))
        0, Error(_) -> acc
        n, Ok(#(from, to)) -> #(ranges, Ok(#(int.min(from, n), int.max(to, n))))
        n, Error(_) -> #(ranges, Ok(#(n, n)))
      }
    })
  let ranges = case last {
    Ok(range) -> [range, ..ranges]
    Error(_) -> ranges
  }
  string.split(source, "\n")
  |> list.index_map(fn(text, i) {
    case list.any(ranges, fn(r) { i + 1 >= r.0 && i + 1 <= r.1 }) {
      True -> text
      False -> ""
    }
  })
  |> string.join("\n")
}

const vlq_chars =
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

pub fn encode_vlq(value: Int) -> String {
  case value < 0 {
    True -> vlq(-value * 2 + 1, "")
    False -> vlq(value * 2, "")
  }
}

fn vlq(v: Int, acc: String) -> String {
  case v > 31 {
    True -> vlq(v / 32, acc <> string.slice(vlq_chars, v % 32 + 32, 1))
    False -> acc <> string.slice(vlq_chars, v, 1)
  }
}
