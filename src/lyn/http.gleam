//// HTTP Request/Response Types, Cookies, Multipart Parser (H-06 max 64 parts),
//// Header CRLF Guard (H-08), Open-Redirect Guard (H-09) & Hardened Static File Server (H-10).

import gleam/int
import gleam/list
import gleam/string
import lyn/env
import lyn/exact
import lyn/ffi
import lyn/html
import lyn/json.{type JVal}

pub const max_multipart_parts = 64

pub type UploadedFile {
  UploadedFile(
    field_name: String,
    filename: String,
    content_type: String,
    data: BitArray,
    size: Int,
  )
}

pub type Request {
  Request(
    method: String,
    path: String,
    raw_target: String,
    query: List(#(String, String)),
    headers: List(#(String, String)),
    cookies: List(#(String, String)),
    body: BitArray,
    files: List(UploadedFile),
    fields: List(#(String, String)),
    /// The visitor's address: with `LYN_TRUSTED_PROXIES`, the one a proxy passed on.
    remote_addr: String,
    scheme: String,
    host: String,
    /// The address that connected, whatever the headers say.
    peer: String,
  )
}

pub type Response {
  Response(status: Int, headers: List(#(String, String)), body: BitArray)
}

// --- Request Helpers ---

pub fn new_request(
  method: String,
  target: String,
  headers: List(#(String, String)),
  body: BitArray,
  remote_addr: String,
) -> Request {
  let #(raw_path, qs) = case exact.split_once(target, "?") {
    Ok(#(p, q)) -> #(p, q)
    Error(_) -> #(target, "")
  }
  let norm_headers =
    list.map(headers, fn(h) { #(string.lowercase(string.trim(h.0)), h.1) })
  let cookie_hdr = header_from(norm_headers, "cookie", "")
  let cookies = parse_cookies(cookie_hdr)
  let host = header_from(norm_headers, "host", "127.0.0.1")
  let #(client_ip, scheme) = client_of(norm_headers, remote_addr)
  let ct_raw = header_from(norm_headers, "content-type", "")
  let ct = string.lowercase(ct_raw)
  let #(fields, files) = case string.starts_with(ct, "multipart/form-data") {
    True ->
      case parse_multipart(ct_raw, body) {
        Ok(parsed) -> parsed
        Error(_) -> #([], [])
      }
    False ->
      case string.starts_with(ct, "application/x-www-form-urlencoded") {
        True ->
          case ffi.utf8_from_bin(body) {
            Ok(s) -> #(html.parse_query_string(s), [])
            Error(_) -> #([], [])
          }
        False -> #([], [])
      }
  }
  Request(
    method: string.uppercase(method),
    path: raw_path,
    raw_target: target,
    query: html.parse_query_string(qs),
    headers: norm_headers,
    cookies: cookies,
    body: body,
    files: files,
    fields: fields,
    remote_addr: client_ip,
    scheme: scheme,
    host: host,
    peer: remote_addr,
  )
}

pub fn header_from(
  headers: List(#(String, String)),
  name: String,
  default: String,
) -> String {
  let target = string.lowercase(name)
  case list.find(headers, fn(h) { string.lowercase(h.0) == target }) {
    Ok(#(_, v)) -> v
    Error(_) -> default
  }
}

pub fn header(req: Request, name: String, default: String) -> String {
  header_from(req.headers, name, default)
}

pub fn query_param(req: Request, name: String, default: String) -> String {
  case list.key_find(req.query, name) {
    Ok(v) -> v
    Error(_) -> default
  }
}

pub fn cookie(req: Request, name: String, default: String) -> String {
  case list.key_find(req.cookies, name) {
    Ok(v) -> v
    Error(_) -> default
  }
}

pub fn body_text(req: Request) -> String {
  case ffi.utf8_from_bin(req.body) {
    Ok(s) -> s
    Error(_) -> ""
  }
}

pub fn expects_json(req: Request) -> Bool {
  let accept = string.lowercase(header(req, "accept", ""))
  let ct = string.lowercase(header(req, "content-type", ""))
  exact.contains(accept, "application/json")
  || exact.contains(ct, "application/json")
  || header(req, "x-lyn-rpc", "") == "1"
}

/// The visitor's address and scheme. `X-Forwarded-*` counts only when the connection
/// comes from a proxy listed in `LYN_TRUSTED_PROXIES` (addresses or CIDR ranges): the
/// address is then the rightmost one that isn't itself a trusted proxy.
fn client_of(
  headers: List(#(String, String)),
  peer: String,
) -> #(String, String) {
  let proxies = env.list("LYN_TRUSTED_PROXIES")
  let trusted = fn(ip) { list.any(proxies, fn(p) { ffi.ip_in_range(ip, p) }) }
  case proxies != [] && trusted(peer) {
    False -> #(peer, "http")
    True -> {
      let hops =
        headers
        |> list.filter(fn(h) { h.0 == "x-forwarded-for" })
        |> list.flat_map(fn(h) { exact.split(h.1, ",") })
        |> list.map(string.trim)
        |> list.reverse
      let ip = case list.find(hops, fn(h) { !trusted(h) }) {
        Ok(h) ->
          case ffi.is_ip(h) {
            True -> h
            False -> peer
          }
        Error(_) -> peer
      }
      let scheme = case
        string.lowercase(
          string.trim(header_from(headers, "x-forwarded-proto", "http")),
        )
      {
        "https" -> "https"
        _ -> "http"
      }
      #(ip, scheme)
    }
  }
}

/// True when a browser says that this request was started by another site
/// (`Sec-Fetch-Site`, `Origin`, or without it `Referer`). Origins listed in
/// `LYN_ALLOWED_ORIGINS` count as our own. Programs like curl send none of these.
pub fn is_cross_site(req: Request) -> Bool {
  let site = string.lowercase(string.trim(header(req, "sec-fetch-site", "")))
  let origin = string.lowercase(string.trim(header(req, "origin", "")))
  let referer = string.lowercase(string.trim(header(req, "referer", "")))
  let host = string.lowercase(req.host)
  let ours = fn(o) {
    o == "http://" <> host
    || o == "https://" <> host
    || list.contains(env.list("LYN_ALLOWED_ORIGINS"), o)
  }
  case origin {
    "" ->
      site == "cross-site"
      || site == "same-site"
      || { referer != "" && !ours(origin_of(referer)) }
    o -> !ours(o)
  }
}

fn origin_of(url: String) -> String {
  case exact.split_once(url, "://") {
    Ok(#(scheme, rest)) -> {
      let host = case exact.split_once(rest, "/") {
        Ok(#(h, _)) -> h
        Error(_) -> rest
      }
      scheme <> "://" <> host
    }
    Error(_) -> url
  }
}

pub fn parse_cookies(raw: String) -> List(#(String, String)) {
  case string.trim(raw) {
    "" -> []
    s ->
      s
      |> exact.split(";")
      |> list.filter_map(fn(part) {
        case exact.split_once(string.trim(part), "=") {
          Ok(#(k, v)) -> Ok(#(string.trim(k), string.trim(v)))
          Error(_) -> Error(Nil)
        }
      })
  }
}

// --- Multipart Parser (H-06: max 64 parts) ---

pub fn parse_multipart(
  content_type: String,
  body: BitArray,
) -> Result(#(List(#(String, String)), List(UploadedFile)), String) {
  case extract_boundary(content_type) {
    Error(e) -> Error(e)
    Ok(boundary) -> {
      let delim = ffi.bin_from_utf8("--" <> boundary)
      let chunks = ffi.bin_split(body, delim)
      let parts =
        chunks
        |> list.drop(1)
        |> list.filter(fn(c) {
          let sz = ffi.bin_size(c)
          sz > 2 && ffi.bin_slice(c, 0, 2) != <<"--":utf8>>
        })
      case list.length(parts) > max_multipart_parts {
        True -> Error("Multipart part limit (64) exceeded (H-06)")
        False -> {
          let #(fields, files) =
            list.fold(parts, #([], []), fn(acc, part) {
              let #(fs, fls) = acc
              let sz0 = ffi.bin_size(part)
              let trimmed = case ffi.bin_slice(part, 0, 2) == <<"\r\n":utf8>> {
                True -> ffi.bin_slice(part, 2, sz0 - 2)
                False ->
                  case ffi.bin_slice(part, 0, 1) == <<"\n":utf8>> {
                    True -> ffi.bin_slice(part, 1, sz0 - 1)
                    False -> part
                  }
              }
              let split_res = case
                ffi.bin_split_once(trimmed, <<"\r\n\r\n":utf8>>)
              {
                Ok(p) -> Ok(p)
                Error(_) -> ffi.bin_split_once(trimmed, <<"\n\n":utf8>>)
              }
              case split_res {
                Error(_) -> acc
                Ok(#(hdr_bin, val_bin0)) -> {
                  let vsz = ffi.bin_size(val_bin0)
                  let val_bin = case
                    vsz >= 2
                    && ffi.bin_slice(val_bin0, vsz - 2, 2) == <<"\r\n":utf8>>
                  {
                    True -> ffi.bin_slice(val_bin0, 0, vsz - 2)
                    False ->
                      case
                        vsz >= 1
                        && ffi.bin_slice(val_bin0, vsz - 1, 1) == <<"\n":utf8>>
                      {
                        True -> ffi.bin_slice(val_bin0, 0, vsz - 1)
                        False -> val_bin0
                      }
                  }
                  let hdr_str = case ffi.utf8_from_bin(hdr_bin) {
                    Ok(s) -> s
                    Error(_) -> ""
                  }
                  let phdrs = parse_header_lines(hdr_str)
                  let cd = header_from(phdrs, "content-disposition", "")
                  let field_name = extract_quoted_param(cd, "name")
                  let filename = extract_quoted_param(cd, "filename")
                  case filename != "" {
                    True -> {
                      let sniffed = html.sniff_mime(val_bin, filename)
                      let uf =
                        UploadedFile(
                          field_name: field_name,
                          filename: filename,
                          content_type: sniffed,
                          data: val_bin,
                          size: ffi.bin_size(val_bin),
                        )
                      #(fs, [uf, ..fls])
                    }
                    False ->
                      case field_name != "" {
                        True -> {
                          let val_s = case ffi.utf8_from_bin(val_bin) {
                            Ok(s) -> s
                            Error(_) -> ""
                          }
                          #([#(field_name, val_s), ..fs], fls)
                        }
                        False -> acc
                      }
                  }
                }
              }
            })
          Ok(#(list.reverse(fields), list.reverse(files)))
        }
      }
    }
  }
}

fn extract_boundary(ct: String) -> Result(String, String) {
  case exact.split_once(ct, "boundary=") {
    Ok(#(_, rest)) -> {
      let b = case exact.split_once(rest, ";") {
        Ok(#(p, _)) -> p
        Error(_) -> rest
      }
      let clean =
        b
        |> string.trim
        |> exact.replace("\"", "")
      case clean == "" {
        True -> Error("Empty multipart boundary")
        False -> Ok(clean)
      }
    }
    Error(_) -> Error("Missing multipart boundary")
  }
}

fn parse_header_lines(raw: String) -> List(#(String, String)) {
  raw
  |> exact.replace("\r\n", "\n")
  |> exact.split("\n")
  |> list.filter_map(fn(line) {
    case exact.split_once(line, ":") {
      Ok(#(k, v)) -> Ok(#(string.lowercase(string.trim(k)), string.trim(v)))
      Error(_) -> Error(Nil)
    }
  })
}

fn extract_quoted_param(hdr: String, key: String) -> String {
  case exact.split_once(hdr, key <> "=\"") {
    Ok(#(_, rest)) ->
      case exact.split_once(rest, "\"") {
        Ok(#(v, _)) -> v
        Error(_) -> ""
      }
    Error(_) -> ""
  }
}

// --- Response Builders (H-08 CRLF/NUL guard, H-09 Open-Redirect guard) ---

pub fn validate_header(name: String, val: String) -> Result(Nil, String) {
  case html.has_crlf_nul(name) || html.has_crlf_nul(val) {
    True -> Error("Header injection blocked: CR/LF/NUL in header (H-08)")
    False -> Ok(Nil)
  }
}

pub fn set_header(res: Response, name: String, val: String) -> Response {
  case validate_header(name, val) {
    Error(_) -> res
    Ok(_) -> {
      let target = string.lowercase(name)
      let filtered = case target == "set-cookie" {
        True -> res.headers
        False ->
          list.filter(res.headers, fn(h) { string.lowercase(h.0) != target })
      }
      Response(..res, headers: list.append(filtered, [#(name, val)]))
    }
  }
}

pub fn add_header(res: Response, name: String, val: String) -> Response {
  case validate_header(name, val) {
    Error(_) -> res
    Ok(_) -> Response(..res, headers: list.append(res.headers, [#(name, val)]))
  }
}

pub fn response_header(res: Response, name: String) -> String {
  header_from(res.headers, name, "")
}

pub fn response_text(body: String, status: Int) -> Response {
  Response(
    status: status,
    headers: [#("Content-Type", "text/plain; charset=utf-8")],
    body: ffi.bin_from_utf8(body),
  )
}

pub fn response_html(body: String, status: Int) -> Response {
  Response(
    status: status,
    headers: [#("Content-Type", "text/html; charset=utf-8")],
    body: ffi.bin_from_utf8(body),
  )
}

pub fn response_json(val: JVal, status: Int) -> Response {
  Response(
    status: status,
    headers: [
      #("Content-Type", "application/json; charset=utf-8"),
      #("Cache-Control", "no-store"),
    ],
    body: ffi.bin_from_utf8(json.encode(val)),
  )
}

pub fn response_sse(body: String) -> Response {
  Response(
    status: 200,
    headers: [
      #("Content-Type", "text/event-stream; charset=utf-8"),
      #("Cache-Control", "no-cache"),
      #("X-Accel-Buffering", "no"),
    ],
    body: ffi.bin_from_utf8(body),
  )
}

/// Whom an address counts as, for a limit: an IPv6 visitor has a whole network of them
/// (`2001:db8:1:2::/64`), and may use another one for each request.
@external(erlang, "lyn_http_ffi", "network")
pub fn network(address: String) -> String

pub fn response_redirect(location: String, status: Int) -> Response {
  case html.safe_redirect_location(location) {
    Ok(safe) ->
      Response(
        status: status,
        headers: [#("Location", safe), #("Cache-Control", "no-store")],
        body: <<>>,
      )
    Error(msg) -> response_text(msg, 400)
  }
}

pub fn response_body_text(res: Response) -> String {
  case ffi.utf8_from_bin(res.body) {
    Ok(s) -> s
    Error(_) -> ""
  }
}

// --- HTTP/1.1 Wire Parsing & Serialization ---

/// Reads a whole request: the head must be text, the body may hold any bytes.
pub fn parse_raw_http(
  raw: BitArray,
  remote_addr: String,
) -> Result(Request, String) {
  let parts = case ffi.bin_split_once(raw, <<"\r\n\r\n":utf8>>) {
    Ok(#(head, body)) ->
      case ffi.utf8_from_bin(head) {
        Ok(text) -> Ok(#(text, body))
        Error(_) -> Error("Malformed HTTP request")
      }
    Error(_) -> Error("Malformed HTTP request")
  }
  case parts {
    Error(e) -> Error(e)
    Ok(#(head, body)) ->
      case exact.split(head, "\r\n") {
        [line, ..header_lines] ->
          case exact.split(line, " "), parse_headers(header_lines) {
            [method, target, "HTTP/1." <> _], Ok(headers) ->
              case
                ffi.regex_match(method, "\\A[A-Z]{1,20}\\z")
                && string.starts_with(target, "/")
                && list.count(headers, fn(h) { string.lowercase(h.0) == "host" })
                <= 1
              {
                True ->
                  Ok(new_request(method, target, headers, body, remote_addr))
                False -> Error("Malformed request line")
              }
            _, _ -> Error("Malformed request line")
          }
        [] -> Error("Empty HTTP request")
      }
  }
}

fn parse_headers(lines: List(String)) -> Result(List(#(String, String)), Nil) {
  list.try_map(lines, fn(l) {
    case exact.split_once(l, ":") {
      Ok(#(k, v)) ->
        case k == "" || string.trim(k) != k {
          True -> Error(Nil)
          False -> Ok(#(k, string.trim(v)))
        }
      Error(_) -> Error(Nil)
    }
  })
}

pub fn serialize_http(res: Response) -> BitArray {
  let reason = status_reason(res.status)
  let body_len = ffi.bin_size(res.body)
  let hdr_lines =
    res.headers
    |> list.filter(fn(h) {
      let l = string.lowercase(h.0)
      // H-08: whatever put it there, a line break never leaves in a header
      l != "content-length"
      && l != "connection"
      && validate_header(h.0, h.1) == Ok(Nil)
    })
    |> list.map(fn(h) {
      case string.lowercase(h.0) {
        "location" -> h.0 <> ": " <> in_ascii(h.1) <> "\r\n"
        _ -> h.0 <> ": " <> h.1 <> "\r\n"
      }
    })
    |> string.concat
  let head =
    "HTTP/1.1 "
    <> int.to_string(res.status)
    <> " "
    <> reason
    <> "\r\n"
    <> hdr_lines
    <> "Content-Length: "
    <> int.to_string(body_len)
    <> "\r\nConnection: close\r\n\r\n"
  ffi.bin_concat([ffi.bin_from_utf8(head), res.body])
}

/// An address as a header can hold it: every character outside ASCII is percent-encoded,
/// and what is encoded already stays as it is.
fn in_ascii(address: String) -> String {
  ffi.bin_byte_list(ffi.bin_from_utf8(address))
  |> list.map(fn(b) {
    case b < 128 {
      True -> ffi.codepoint_to_utf8(b)
      False -> "%" <> ffi.int_to_hex_byte(b)
    }
  })
  |> string.concat
}

pub fn status_reason(code: Int) -> String {
  case code {
    200 -> "OK"
    201 -> "Created"
    204 -> "No Content"
    301 -> "Moved Permanently"
    302 -> "Found"
    304 -> "Not Modified"
    400 -> "Bad Request"
    401 -> "Unauthorized"
    403 -> "Forbidden"
    404 -> "Not Found"
    405 -> "Method Not Allowed"
    409 -> "Conflict"
    413 -> "Payload Too Large"
    419 -> "Session Expired"
    422 -> "Unprocessable Entity"
    429 -> "Too Many Requests"
    500 -> "Internal Server Error"
    502 -> "Bad Gateway"
    503 -> "Service Unavailable"
    504 -> "Gateway Timeout"
    508 -> "Loop Detected"
    _ -> "OK"
  }
}

// --- H-10 Hardened Static File Serving ---

pub fn serve_static_file(
  req_path: String,
  public_dir: String,
  is_head: Bool,
) -> Result(Response, Nil) {
  case public_dir == "" {
    True -> Error(Nil)
    False -> {
      let decoded = html.url_decode(req_path)
      // Reject NUL, backslash, raw traversal attempts, and dotfile segments
      case
        html.has_crlf_nul(decoded)
        || exact.contains(decoded, "\\")
        || exact.contains(decoded, "..")
      {
        True -> Error(Nil)
        False -> {
          let segs =
            decoded
            |> exact.split("/")
            |> list.filter(fn(s) { s != "" })
          let has_dotfile = list.any(segs, fn(s) { string.starts_with(s, ".") })
          // (every page and endpoint comes by here: one look is enough for those)
          let named = fn() {
            ffi.is_file(public_dir <> "/" <> string.join(segs, "/"))
          }
          case segs == [] || has_dotfile || !named() {
            True -> Error(Nil)
            False -> {
              let real_root = ffi.realpath(public_dir)
              let candidate = real_root <> "/" <> string.join(segs, "/")
              let real_cand = ffi.realpath(candidate)
              let inside =
                string.starts_with(real_cand, real_root <> "/")
                && ffi.is_file(real_cand)
              case inside {
                False -> Error(Nil)
                True ->
                  case ffi.read_file_bin(real_cand) {
                    Error(_) -> Error(Nil)
                    Ok(bin) -> {
                      let mime = mime_for_static(real_cand)
                      let body = case is_head {
                        True -> <<>>
                        False -> bin
                      }
                      Ok(Response(
                        status: 200,
                        headers: [
                          #("Content-Type", mime),
                          #("X-Content-Type-Options", "nosniff"),
                          #("Cache-Control", "public, max-age=3600"),
                        ],
                        body: body,
                      ))
                    }
                  }
              }
            }
          }
        }
      }
    }
  }
}

fn mime_for_static(path: String) -> String {
  case string.lowercase(html.extension_of(path)) {
    "css" -> "text/css; charset=utf-8"
    "js" | "mjs" -> "application/javascript; charset=utf-8"
    "svg" -> "image/svg+xml"
    "png" -> "image/png"
    "jpg" | "jpeg" -> "image/jpeg"
    "gif" -> "image/gif"
    "webp" -> "image/webp"
    "ico" -> "image/x-icon"
    "json" -> "application/json; charset=utf-8"
    "txt" -> "text/plain; charset=utf-8"
    "html" | "htm" -> "text/html; charset=utf-8"
    "woff2" -> "font/woff2"
    _ -> "application/octet-stream"
  }
}
