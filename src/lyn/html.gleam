//// HTML Escaping, URL Encoding, CRLF/NUL Guard (H-08), Open-Redirect Guard (H-09),
//// Canonical Path (H-10), MIME Magic-Byte Sniffer (H-29) & SSRF Guard (H-31).

import gleam/int
import gleam/list
import gleam/string
import lyn/ffi
import lyn/json.{type JVal, JArr, JBool, JFloat, JInt, JNull, JObj, JStr}
import lyn/lang

pub fn escape(s: String) -> String {
  s
  |> string.replace("&", "&amp;")
  |> string.replace("<", "&lt;")
  |> string.replace(">", "&gt;")
  |> string.replace("\"", "&quot;")
  |> string.replace("'", "&#39;")
}

pub fn has_crlf_nul(s: String) -> Bool {
  string.contains(s, "\r")
  || string.contains(s, "\n")
  || string.contains(s, ffi.codepoint_to_utf8(0))
}

/// H-09: Only an address of this site. Browsers leave tabs and newlines out of an address
/// (`/<tab>/evil.example` is `//evil.example`), read a backslash as a slash, and take
/// `https:evil.example` for another site.
pub fn safe_redirect_location(loc: String) -> Result(String, String) {
  let trimmed = string.trim(loc)
  case
    trimmed == ""
    || ffi.regex_match(
      trimmed,
      "[\\x00-\\x1f\\x7f\\\\]|\\A//|\\A[A-Za-z][A-Za-z0-9+.-]*:",
    )
  {
    True -> Error("Unsafe redirect location blocked (H-09): " <> trimmed)
    False -> starts_plainly(loc, trimmed)
  }
}

/// With a blank or a control character before it, an address isn't one that this app wrote
/// down: refused, although a browser would leave them out.
fn starts_plainly(loc: String, trimmed: String) -> Result(String, String) {
  case string.starts_with(loc, trimmed) {
    True -> Ok(trimmed)
    False ->
      Error("Unsafe redirect location blocked (H-09): it starts with a blank")
  }
}

/// H-10: Canonicalize URL path, collapsing `//`, `.`, and `..` segments.
pub fn canonical_path(raw: String) -> String {
  let base = case string.split_once(raw, "?") {
    Ok(#(p, _)) -> p
    Error(_) -> raw
  }
  let segs =
    base
    |> string.split("/")
    |> list.fold([], fn(acc, seg) {
      case seg {
        "" | "." -> acc
        ".." ->
          case acc {
            [] -> []
            [_, ..tail] -> tail
          }
        s -> [s, ..acc]
      }
    })
    |> list.reverse
  "/" <> string.join(segs, "/")
}

pub fn url_encode(s: String) -> String {
  let bytes = ffi.bin_byte_list(ffi.bin_from_utf8(s))
  bytes
  |> list.map(fn(b) {
    case is_unreserved_byte(b) {
      True -> ffi.codepoint_to_utf8(b)
      False -> "%" <> ffi.int_to_hex_byte(b)
    }
  })
  |> string.concat
}

fn is_unreserved_byte(b: Int) -> Bool {
  { b >= 65 && b <= 90 }
  || { b >= 97 && b <= 122 }
  || { b >= 48 && b <= 57 }
  || b == 45
  || b == 95
  || b == 46
  || b == 126
}

pub fn url_decode(s: String) -> String {
  let plus_fixed = string.replace(s, "+", " ")
  let bytes =
    decode_pct_bytes(ffi.bin_byte_list(ffi.bin_from_utf8(plus_fixed)), [])
  case ffi.utf8_from_bin(ffi.bin_from_bytes(bytes)) {
    Ok(str) -> str
    Error(_) -> plus_fixed
  }
}

fn decode_pct_bytes(bs: List(Int), acc: List(Int)) -> List(Int) {
  case bs {
    [] -> list.reverse(acc)
    [37, h1, h2, ..rest] ->
      case hex_nibble(h1), hex_nibble(h2) {
        Ok(a), Ok(b) -> decode_pct_bytes(rest, [a * 16 + b, ..acc])
        _, _ -> decode_pct_bytes([h1, h2, ..rest], [37, ..acc])
      }
    [b, ..rest] -> decode_pct_bytes(rest, [b, ..acc])
  }
}

fn hex_nibble(b: Int) -> Result(Int, Nil) {
  case b {
    x if x >= 48 && x <= 57 -> Ok(x - 48)
    x if x >= 65 && x <= 70 -> Ok(x - 55)
    x if x >= 97 && x <= 102 -> Ok(x - 87)
    _ -> Error(Nil)
  }
}

pub fn parse_query_string(qs: String) -> List(#(String, String)) {
  case string.trim(qs) {
    "" -> []
    q ->
      q
      |> string.split("&")
      |> list.filter_map(fn(part) {
        case part {
          "" -> Error(Nil)
          _ ->
            case string.split_once(part, "=") {
              Ok(#(k, v)) -> Ok(#(url_decode(k), url_decode(v)))
              Error(_) -> Ok(#(url_decode(part), ""))
            }
        }
      })
  }
}

/// H-29: Magic-byte MIME sniffer (never trusts client-supplied Content-Type blindly).
pub fn sniff_mime(data: BitArray, filename: String) -> String {
  let bytes = ffi.bin_byte_list(ffi.bin_slice(data, 0, 16))
  case bytes {
    [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, ..] -> "image/png"
    [0xff, 0xd8, 0xff, ..] -> "image/jpeg"
    [0x47, 0x49, 0x46, 0x38, ..] -> "image/gif"
    [0x25, 0x50, 0x44, 0x46, 0x2d, ..] -> "application/pdf"
    [0x50, 0x4b, 0x03, 0x04, ..] -> "application/zip"
    [0x52, 0x49, 0x46, 0x46, _, _, _, _, 0x57, 0x45, 0x42, 0x50, ..] ->
      "image/webp"
    _ -> {
      let ext =
        filename
        |> string.lowercase
        |> extension_of
      case ext {
        "txt" | "log" | "md" -> "text/plain"
        "csv" -> "text/csv"
        "json" -> "application/json"
        "css" -> "text/css"
        "js" | "mjs" -> "application/javascript"
        "svg" -> "image/svg+xml"
        "html" | "htm" -> "text/html"
        _ -> "application/octet-stream"
      }
    }
  }
}

pub fn extension_of(path: String) -> String {
  case list.last(string.split(path, ".")) {
    Ok(e) ->
      case string.contains(path, ".") {
        True -> e
        False -> ""
      }
    Error(_) -> ""
  }
}

/// H-31: SSRF guard — blocks private/loopback/link-local/metadata IPs, non-http(s) schemes, and private DNS resolutions.
pub fn validate_outbound_url(raw_url: String) -> Result(String, String) {
  let u = string.trim(raw_url)
  let lower = string.lowercase(u)
  case
    string.starts_with(lower, "http://")
    || string.starts_with(lower, "https://")
  {
    False ->
      Error("SSRF blocked (H-31): only http:// and https:// schemes allowed")
    True -> {
      let after = case string.split_once(u, "://") {
        Ok(#(_, rest)) -> rest
        Error(_) -> ""
      }
      let authority = case string.split_once(after, "/") {
        Ok(#(a, _)) -> a
        Error(_) -> after
      }
      let host_port = case string.split_once(authority, "@") {
        Ok(#(_, hp)) -> hp
        Error(_) -> authority
      }
      let host = extract_host(host_port)
      let hl = string.lowercase(host)
      case
        hl == ""
        || hl == "localhost"
        || string.ends_with(hl, ".localhost")
        || string.ends_with(hl, ".internal")
        || hl == "metadata.google.internal"
        || is_private_ip(hl)
      {
        True -> Error("SSRF blocked (H-31): forbidden host '" <> host <> "'")
        False -> {
          let resolved = ffi.dns_lookup_ips(host)
          case list.any(resolved, is_private_ip) {
            True ->
              Error(
                "SSRF blocked (H-31): host '"
                <> host
                <> "' resolves to private/internal IP",
              )
            False -> Ok(u)
          }
        }
      }
    }
  }
}

fn extract_host(hp: String) -> String {
  case string.starts_with(hp, "[") {
    True ->
      case string.split_once(string.drop_start(hp, 1), "]") {
        Ok(#(h, _)) -> h
        Error(_) -> hp
      }
    False ->
      case string.split_once(hp, ":") {
        Ok(#(h, _)) -> h
        Error(_) -> hp
      }
  }
}

pub fn is_loopback_ip(ip: String) -> Bool {
  let s = string.lowercase(string.trim(ip))
  s == "127.0.0.1"
  || string.starts_with(s, "127.")
  || s == "::1"
  || s == "0:0:0:0:0:0:0:1"
  || s == "::ffff:127.0.0.1"
}

pub fn is_private_ip(ip: String) -> Bool {
  let s = string.lowercase(string.trim(ip))
  case
    is_loopback_ip(s)
    || s == "0.0.0.0"
    || s == "::"
    || string.starts_with(s, "10.")
    || string.starts_with(s, "192.168.")
    || string.starts_with(s, "169.254.")
    || string.starts_with(s, "fe80:")
    || string.starts_with(s, "fc")
    || string.starts_with(s, "fd")
    || string.starts_with(s, "::ffff:10.")
    || string.starts_with(s, "::ffff:192.168.")
    || string.starts_with(s, "::ffff:169.254.")
  {
    True -> True
    False ->
      case string.split(s, ".") {
        ["172", second, _, _] ->
          case int.parse(second) {
            Ok(n) -> n >= 16 && n <= 31
            Error(_) -> False
          }
        ["100", second, _, _] ->
          case int.parse(second) {
            Ok(n) -> n >= 64 && n <= 127
            Error(_) -> False
          }
        _ -> False
      }
  }
}

pub fn initials(name: String) -> String {
  let parts =
    name
    |> string.trim
    |> string.split(" ")
    |> list.filter(fn(p) { p != "" })
  let chars =
    parts
    |> list.take(2)
    |> list.map(fn(p) { string.slice(p, 0, 1) })
    |> string.concat
    |> string.uppercase
  case chars {
    "" -> "??"
    s -> s
  }
}

pub fn fmt_money2(amount: Float) -> String {
  ffi.float_format2(amount)
}

const switches = [
  "disabled", "checked", "selected", "readonly", "required", "multiple",
  "hidden", "open", "autofocus", "novalidate",
]

const addresses = [
  "href", "xlink:href", "src", "action", "formaction", "poster", "cite",
  "srcset",
]

/// An attribute with its value, or nothing when the value leaves it out. The browser
/// runtime (applyAttr) follows the same rules.
pub fn attribute(name: String, value: JVal) -> String {
  let name = case name {
    "className" -> "class"
    "htmlFor" -> "for"
    n -> n
  }
  let low = string.lowercase(name)
  let with = fn(s) { " " <> name <> "=\"" <> escape(s) <> "\"" }
  let worded =
    list.contains(["draggable", "spellcheck", "contenteditable"], low)
    || string.starts_with(low, "aria-")
  case low, value {
    "on" <> _, _ if low != "on" -> ""
    "srcdoc", _ | "html", _ -> ""
    _, _ ->
      case list.contains(switches, low) {
        True ->
          case on(value) {
            True -> " " <> name
            False -> ""
          }
        False ->
          case low, value {
            "value", JNull | "value", JBool(False) -> with("")
            _, JBool(True) if worded -> with("true")
            _, JBool(False) if worded -> with("false")
            _, JNull | _, JBool(False) -> ""
            _, JBool(True) -> with("")
            "style", JObj(ps) -> with(style(ps))
            "class", _ ->
              case tokens(value) {
                "" -> ""
                s -> with(s)
              }
            _, _ ->
              case list.contains(addresses, low) {
                True -> with(safe_url(tokens(value), low))
                False -> with(tokens(value))
              }
          }
      }
  }
}

fn on(v: JVal) -> Bool {
  case v {
    JNull
    | JBool(False)
    | JInt(0)
    | JStr("")
    | JStr("0")
    | JArr([])
    | JObj([]) -> False
    JFloat(f) -> f != 0.0
    _ -> True
  }
}

fn tokens(v: JVal) -> String {
  case v {
    JArr(xs) -> list.filter(xs, on) |> list.map(json.as_str) |> string.join(" ")
    JObj(ps) ->
      list.filter(ps, fn(p) { on(p.1) })
      |> list.map(fn(p) { p.0 })
      |> string.join(" ")
    JStr(s) -> s
    JFloat(f) -> lang.js_number(f)
    _ -> json.as_str(v)
  }
}

fn style(pairs: List(#(String, JVal))) -> String {
  list.filter_map(pairs, fn(p) {
    case p.1 {
      JNull | JBool(False) -> Error(Nil)
      v -> Ok(css_escape(p.0) <> ":" <> css_escape(tokens(v)))
    }
  })
  |> string.join(";")
}

/// A ; { or } in a value stays part of the value.
fn css_escape(s: String) -> String {
  css_chars(string.to_graphemes(s), [])
  |> list.reverse
  |> string.concat
}

fn css_chars(chars: List(String), acc: List(String)) -> List(String) {
  case chars {
    [] -> acc
    ["\\"] -> ["\\\\", ..acc]
    ["\\", c, ..rest] -> css_chars(rest, ["\\" <> c, ..acc])
    [c, ..rest] if c == ";" || c == "{" || c == "}" ->
      css_chars(rest, ["\\" <> c, ..acc])
    [c, ..rest] -> css_chars(rest, [c, ..acc])
  }
}

/// The address, or about:blank when opening it could run script on the page.
pub fn safe_url(url: String, attr: String) -> String {
  let bare = ffi.regex_replace_all(url, "[\\x00-\\x20]", "")
  let allowed = case attr {
    "srcset" ->
      string.split(url, ",")
      |> list.all(fn(part) { scheme_ok(string.trim(part), "src") })
    _ -> scheme_ok(bare, attr)
  }
  case allowed {
    True -> url
    False -> "about:blank"
  }
}

fn scheme_ok(bare: String, attr: String) -> Bool {
  case ffi.regex_find_all(bare, "^([A-Za-z][A-Za-z0-9+.\\-]*):") {
    [[scheme, ..], ..] ->
      case string.lowercase(scheme) {
        "http" | "https" | "mailto" | "tel" | "sms" | "blob" -> True
        "data" ->
          list.contains(["src", "poster"], attr)
          && string.starts_with(string.lowercase(bare), "data:image/")
        _ -> False
      }
    _ -> True
  }
}
