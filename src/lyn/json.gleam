//// Strict JSON Parser (H-06 maxDepth=64) & HTML-Safe JSON Encoder (H-27).

import gleam/float
import gleam/int
import gleam/list
import gleam/string
import lyn/exact
import lyn/ffi

pub const max_depth = 64

pub type JVal {
  JNull
  JBool(Bool)
  JInt(Int)
  JFloat(Float)
  JStr(String)
  JArr(List(JVal))
  JObj(List(#(String, JVal)))
}

// --- Constructors & Accessors ---

pub fn obj(pairs: List(#(String, JVal))) -> JVal {
  JObj(pairs)
}

pub fn arr(items: List(JVal)) -> JVal {
  JArr(items)
}

pub fn get(v: JVal, key: String) -> JVal {
  case v {
    JObj(pairs) ->
      case list.key_find(pairs, key) {
        Ok(found) -> found
        Error(_) -> JNull
      }
    _ -> JNull
  }
}

pub fn has_key(v: JVal, key: String) -> Bool {
  case v {
    JObj(pairs) ->
      case list.key_find(pairs, key) {
        Ok(_) -> True
        Error(_) -> False
      }
    _ -> False
  }
}

pub fn set(v: JVal, key: String, val: JVal) -> JVal {
  case v {
    JObj(pairs) -> JObj(list.key_set(pairs, key, val))
    _ -> JObj([#(key, val)])
  }
}

pub fn get_str(v: JVal, key: String, default: String) -> String {
  case get(v, key) {
    JStr(s) -> s
    JInt(i) -> int.to_string(i)
    JFloat(f) -> float.to_string(f)
    JBool(True) -> "true"
    JBool(False) -> "false"
    _ -> default
  }
}

pub fn get_int(v: JVal, key: String, default: Int) -> Int {
  case get(v, key) {
    JInt(i) -> i
    JFloat(f) -> float.truncate(f)
    JStr(s) ->
      case int.parse(string.trim(s)) {
        Ok(i) -> i
        Error(_) -> default
      }
    JBool(True) -> 1
    JBool(False) -> 0
    _ -> default
  }
}

pub fn get_float(v: JVal, key: String, default: Float) -> Float {
  case get(v, key) {
    JFloat(f) -> f
    JInt(i) -> int.to_float(i)
    JStr(s) ->
      case float.parse(string.trim(s)) {
        Ok(f) -> f
        Error(_) ->
          case int.parse(string.trim(s)) {
            Ok(i) -> int.to_float(i)
            Error(_) -> default
          }
      }
    _ -> default
  }
}

pub fn get_bool(v: JVal, key: String, default: Bool) -> Bool {
  case get(v, key) {
    JBool(b) -> b
    JInt(i) -> i != 0
    JStr("true") | JStr("1") -> True
    JStr("false") | JStr("0") | JStr("") -> False
    _ -> default
  }
}

/// The items of a list, or none when it is something else.
pub fn as_list(v: JVal) -> List(JVal) {
  case v {
    JArr(xs) -> xs
    _ -> []
  }
}

pub fn get_arr(v: JVal, key: String) -> List(JVal) {
  case get(v, key) {
    JArr(xs) -> xs
    _ -> []
  }
}

pub fn get_pairs(v: JVal) -> List(#(String, JVal)) {
  case v {
    JObj(pairs) -> pairs
    _ -> []
  }
}

pub fn as_str(v: JVal) -> String {
  case v {
    JStr(s) -> s
    JInt(i) -> int.to_string(i)
    JFloat(f) -> float.to_string(f)
    JBool(True) -> "true"
    JBool(False) -> "false"
    JNull -> ""
    _ -> encode(v)
  }
}

pub fn as_int(v: JVal, default: Int) -> Int {
  case v {
    JInt(i) -> i
    JFloat(f) -> float.truncate(f)
    JStr(s) ->
      case int.parse(string.trim(s)) {
        Ok(i) -> i
        Error(_) -> default
      }
    JBool(True) -> 1
    JBool(False) -> 0
    _ -> default
  }
}

pub fn as_float(v: JVal, default: Float) -> Float {
  case v {
    JFloat(f) -> f
    JInt(i) -> int.to_float(i)
    JStr(s) ->
      case float.parse(string.trim(s)) {
        Ok(f) -> f
        Error(_) ->
          case int.parse(string.trim(s)) {
            Ok(i) -> int.to_float(i)
            Error(_) -> default
          }
      }
    _ -> default
  }
}

pub fn as_bool(v: JVal) -> Bool {
  case v {
    JBool(b) -> b
    JInt(i) -> i != 0
    JFloat(f) -> f != 0.0
    JStr("") | JStr("0") | JStr("false") -> False
    JStr(_) -> True
    JArr([]) -> False
    JArr(_) -> True
    JObj(_) -> True
    JNull -> False
  }
}

pub fn type_name(v: JVal) -> String {
  case v {
    JNull -> "null"
    JBool(_) -> "bool"
    JInt(_) -> "int"
    JFloat(_) -> "float"
    JStr(_) -> "string"
    JArr(_) -> "array"
    JObj(_) -> "object"
  }
}

// --- Encoder (Standard + H-27 HTML-Safe Mode) ---

pub fn encode(v: JVal) -> String {
  encode_opts(v, False)
}

/// As encode, on several lines, for a file that people read.
pub fn encode_pretty(v: JVal) -> String {
  pretty(v, "")
}

fn pretty(v: JVal, indent: String) -> String {
  let inner = indent <> "  "
  let lines = fn(open, items, close) {
    open
    <> "\n"
    <> string.join(list.map(items, fn(i) { inner <> i }), ",\n")
    <> "\n"
    <> indent
    <> close
  }
  case v {
    JObj([_, ..] as pairs) ->
      lines(
        "{",
        list.map(pairs, fn(p) {
          encode(JStr(p.0)) <> ": " <> pretty(p.1, inner)
        }),
        "}",
      )
    JArr([_, ..] as items) -> lines("[", list.map(items, pretty(_, inner)), "]")
    _ -> encode(v)
  }
}

pub fn encode_html_safe(v: JVal) -> String {
  encode_opts(v, True)
}

pub fn encode_opts(v: JVal, html_safe: Bool) -> String {
  case v {
    JNull -> "null"
    JBool(True) -> "true"
    JBool(False) -> "false"
    JInt(i) -> int.to_string(i)
    JFloat(f) -> float.to_string(f)
    JStr(s) -> "\"" <> escape_str(s, html_safe) <> "\""
    JArr(items) ->
      "["
      <> string.join(list.map(items, fn(x) { encode_opts(x, html_safe) }), ",")
      <> "]"
    JObj(pairs) ->
      "{"
      <> string.join(
        list.map(pairs, fn(pair) {
          let #(k, val) = pair
          "\""
          <> escape_str(k, html_safe)
          <> "\":"
          <> encode_opts(val, html_safe)
        }),
        ",",
      )
      <> "}"
  }
}

pub fn escape_str(s: String, html_safe: Bool) -> String {
  let cps = ffi.utf8_codepoints(s)
  cps
  |> list.map(fn(cp) { escape_cp(cp, html_safe) })
  |> string.concat
}

fn escape_cp(cp: Int, html_safe: Bool) -> String {
  case cp {
    34 -> "\\\""
    92 -> "\\\\"
    8 -> "\\b"
    12 -> "\\f"
    10 -> "\\n"
    13 -> "\\r"
    9 -> "\\t"
    60 if html_safe -> "\\u003c"
    62 if html_safe -> "\\u003e"
    38 if html_safe -> "\\u0026"
    8232 if html_safe -> "\\u2028"
    8233 if html_safe -> "\\u2029"
    c if c < 32 -> "\\u00" <> string.lowercase(ffi.int_to_hex_byte(c))
    c -> ffi.codepoint_to_utf8(c)
  }
}

// --- Recursive-Descent Strict JSON Parser (H-06 maxDepth=64) ---

pub fn parse(input: String) -> Result(JVal, String) {
  let chars = ffi.utf8_codepoints(input)
  case parse_value(skip_ws(chars), 0) {
    Ok(#(val, rest)) ->
      case skip_ws(rest) {
        [] -> Ok(val)
        _ -> Error("Trailing characters in JSON")
      }
    Error(e) -> Error(e)
  }
}

fn skip_ws(cs: List(Int)) -> List(Int) {
  case cs {
    [32, ..t] | [9, ..t] | [10, ..t] | [13, ..t] -> skip_ws(t)
    _ -> cs
  }
}

fn parse_value(
  cs: List(Int),
  depth: Int,
) -> Result(#(JVal, List(Int)), String) {
  case depth > max_depth {
    True -> Error("JSON maxDepth (64) exceeded (H-06)")
    False -> {
      let cs = skip_ws(cs)
      case cs {
        [] -> Error("Unexpected end of JSON")
        [123, ..rest] -> parse_object(skip_ws(rest), depth + 1, [])
        [91, ..rest] -> parse_array(skip_ws(rest), depth + 1, [])
        [34, ..rest] ->
          case parse_string(rest, []) {
            Ok(#(s, r)) -> Ok(#(JStr(s), r))
            Error(e) -> Error(e)
          }
        [116, 114, 117, 101, ..rest] -> Ok(#(JBool(True), rest))
        [102, 97, 108, 115, 101, ..rest] -> Ok(#(JBool(False), rest))
        [110, 117, 108, 108, ..rest] -> Ok(#(JNull, rest))
        [c, ..] if c == 45 || { c >= 48 && c <= 57 } -> parse_number(cs)
        _ -> Error("Unexpected token in JSON")
      }
    }
  }
}

fn parse_object(
  cs: List(Int),
  depth: Int,
  acc: List(#(String, JVal)),
) -> Result(#(JVal, List(Int)), String) {
  case depth > max_depth {
    True -> Error("JSON maxDepth (64) exceeded (H-06)")
    False ->
      case cs {
        [125, ..rest] -> Ok(#(JObj(list.reverse(acc)), rest))
        [34, ..rest] ->
          case parse_string(rest, []) {
            Ok(#(key, r1)) ->
              case skip_ws(r1) {
                [58, ..r2] ->
                  case parse_value(r2, depth) {
                    Ok(#(val, r3)) ->
                      case skip_ws(r3) {
                        [44, ..r4] ->
                          parse_object(skip_ws(r4), depth, [#(key, val), ..acc])
                        [125, ..r4] ->
                          Ok(#(JObj(list.reverse([#(key, val), ..acc])), r4))
                        _ -> Error("Expected ',' or '}' in JSON object")
                      }
                    Error(e) -> Error(e)
                  }
                _ -> Error("Expected ':' in JSON object")
              }
            Error(e) -> Error(e)
          }
        _ -> Error("Expected string key or '}' in JSON object")
      }
  }
}

fn parse_array(
  cs: List(Int),
  depth: Int,
  acc: List(JVal),
) -> Result(#(JVal, List(Int)), String) {
  case depth > max_depth {
    True -> Error("JSON maxDepth (64) exceeded (H-06)")
    False ->
      case cs {
        [93, ..rest] -> Ok(#(JArr(list.reverse(acc)), rest))
        _ ->
          case parse_value(cs, depth) {
            Ok(#(val, r1)) ->
              case skip_ws(r1) {
                [44, ..r2] -> parse_array(skip_ws(r2), depth, [val, ..acc])
                [93, ..r2] -> Ok(#(JArr(list.reverse([val, ..acc])), r2))
                _ -> Error("Expected ',' or ']' in JSON array")
              }
            Error(e) -> Error(e)
          }
      }
  }
}

fn parse_string(
  cs: List(Int),
  acc: List(String),
) -> Result(#(String, List(Int)), String) {
  case cs {
    [] -> Error("Unterminated JSON string")
    [34, ..rest] -> Ok(#(string.concat(list.reverse(acc)), rest))
    [92, 34, ..rest] -> parse_string(rest, ["\"", ..acc])
    [92, 92, ..rest] -> parse_string(rest, ["\\", ..acc])
    [92, 47, ..rest] -> parse_string(rest, ["/", ..acc])
    [92, 98, ..rest] -> parse_string(rest, [ffi.codepoint_to_utf8(8), ..acc])
    [92, 102, ..rest] -> parse_string(rest, [ffi.codepoint_to_utf8(12), ..acc])
    [92, 110, ..rest] -> parse_string(rest, ["\n", ..acc])
    [92, 114, ..rest] -> parse_string(rest, ["\r", ..acc])
    [92, 116, ..rest] -> parse_string(rest, ["\t", ..acc])
    [92, 117, h1, h2, h3, h4, ..rest] ->
      case parse_hex4(h1, h2, h3, h4) {
        Ok(cp) ->
          case cp >= 0xd800 && cp <= 0xdbff {
            True ->
              case rest {
                [92, 117, l1, l2, l3, l4, ..rest2] ->
                  case parse_hex4(l1, l2, l3, l4) {
                    Ok(low) if low >= 0xdc00 && low <= 0xdfff -> {
                      let full =
                        0x10000 + { cp - 0xd800 } * 0x400 + { low - 0xdc00 }
                      parse_string(rest2, [ffi.codepoint_to_utf8(full), ..acc])
                    }
                    _ -> parse_string(rest, [ffi.codepoint_to_utf8(cp), ..acc])
                  }
                _ -> parse_string(rest, [ffi.codepoint_to_utf8(cp), ..acc])
              }
            False -> parse_string(rest, [ffi.codepoint_to_utf8(cp), ..acc])
          }
        Error(e) -> Error(e)
      }
    [92, ..] -> Error("Invalid escape in JSON string")
    [c, ..] if c < 32 -> Error("Unescaped control character in JSON string")
    [c, ..rest] -> parse_string(rest, [ffi.codepoint_to_utf8(c), ..acc])
  }
}

fn hex_val(c: Int) -> Result(Int, String) {
  case c {
    x if x >= 48 && x <= 57 -> Ok(x - 48)
    x if x >= 65 && x <= 70 -> Ok(x - 55)
    x if x >= 97 && x <= 102 -> Ok(x - 87)
    _ -> Error("Invalid unicode hex escape in JSON")
  }
}

fn parse_hex4(a: Int, b: Int, c: Int, d: Int) -> Result(Int, String) {
  case hex_val(a), hex_val(b), hex_val(c), hex_val(d) {
    Ok(v1), Ok(v2), Ok(v3), Ok(v4) -> Ok(v1 * 4096 + v2 * 256 + v3 * 16 + v4)
    _, _, _, _ -> Error("Invalid \\uXXXX escape")
  }
}

fn parse_number(cs: List(Int)) -> Result(#(JVal, List(Int)), String) {
  let #(num_chars, rest, is_float) = take_num_chars(cs, [], False)
  let s = string.concat(list.reverse(num_chars))
  case is_float {
    True ->
      case float.parse(s) {
        Ok(f) -> Ok(#(JFloat(f), rest))
        Error(_) ->
          // Handle scientific notation like 1e5 without decimal point
          case float.parse(exact.replace(string.lowercase(s), "e", ".0e")) {
            Ok(f) -> Ok(#(JFloat(f), rest))
            Error(_) -> Error("Invalid JSON number: " <> s)
          }
      }
    False ->
      case int.parse(s) {
        Ok(i) -> Ok(#(JInt(i), rest))
        Error(_) -> Error("Invalid JSON integer: " <> s)
      }
  }
}

fn take_num_chars(
  cs: List(Int),
  acc: List(String),
  is_float: Bool,
) -> #(List(String), List(Int), Bool) {
  case cs {
    [c, ..rest] if c >= 48 && c <= 57 ->
      take_num_chars(rest, [ffi.codepoint_to_utf8(c), ..acc], is_float)
    [45, ..rest] if acc == [] -> take_num_chars(rest, ["-", ..acc], is_float)
    [46, ..rest] -> take_num_chars(rest, [".", ..acc], True)
    [101, ..rest] -> take_exp(rest, ["e", ..acc])
    [69, ..rest] -> take_exp(rest, ["E", ..acc])
    _ -> #(acc, cs, is_float)
  }
}

fn take_exp(
  cs: List(Int),
  acc: List(String),
) -> #(List(String), List(Int), Bool) {
  case cs {
    [43, ..rest] -> take_exp_digits(rest, ["+", ..acc])
    [45, ..rest] -> take_exp_digits(rest, ["-", ..acc])
    _ -> take_exp_digits(cs, acc)
  }
}

fn take_exp_digits(
  cs: List(Int),
  acc: List(String),
) -> #(List(String), List(Int), Bool) {
  case cs {
    [c, ..rest] if c >= 48 && c <= 57 ->
      take_exp_digits(rest, [ffi.codepoint_to_utf8(c), ..acc])
    _ -> #(acc, cs, True)
  }
}
