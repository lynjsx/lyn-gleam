//// While developing: hot reloading (a fingerprint of the source and CSS at /_lyn/hmr), and the page that
//// shows an error.

import gleam/float
import gleam/int
import gleam/list
import gleam/string
import lyn/crypto
import lyn/db.{type QueryLog}
import lyn/env
import lyn/exact
import lyn/ffi
import lyn/html
import lyn/http.{type Request, type Response}
import lyn/json.{type JVal, JBool, JObj, JStr}
import lyn/mask
import lyn/source_file
import lyn/visitor

pub type HmrState {
  HmrState(root_dir: String, public_dir: String)
}

pub fn hmr_new(root_dir: String, public_dir: String) -> HmrState {
  HmrState(root_dir: root_dir, public_dir: public_dir)
}

fn scan_fingerprint(dir: String, exts: List(String)) -> List(String) {
  case dir == "" || !ffi.is_dir(dir) {
    True -> []
    False -> scan_walk([dir], exts, [])
  }
}

fn scan_walk(
  queue: List(String),
  exts: List(String),
  acc: List(String),
) -> List(String) {
  case queue {
    [] -> list.sort(acc, string.compare)
    [cur, ..rest] ->
      case ffi.list_dir(cur) {
        Error(_) -> scan_walk(rest, exts, acc)
        Ok(names) -> {
          let #(next_q, next_acc) =
            list.fold(names, #(rest, acc), fn(st, name) {
              let #(q, a) = st
              let skip =
                list.contains(
                  [
                    "node_modules", "vendor", ".git", "storage", "data",
                    ".lyn-cache", "build",
                  ],
                  name,
                )
              case skip {
                True -> st
                False -> {
                  let full = cur <> "/" <> name
                  case ffi.is_dir(full) {
                    True -> #(list.append(q, [full]), a)
                    False -> {
                      let ext = string.lowercase(html.extension_of(name))
                      case list.contains(exts, ext) {
                        True -> {
                          let entry =
                            full
                            <> ":"
                            <> int.to_string(ffi.file_mtime(full))
                            <> ":"
                            <> int.to_string(ffi.file_size(full))
                          #(q, [entry, ..a])
                        }
                        False -> st
                      }
                    }
                  }
                }
              }
            })
          scan_walk(next_q, exts, next_acc)
        }
      }
  }
}

pub fn hmr_fingerprint(hmr: HmrState) -> JVal {
  let code_entries =
    scan_fingerprint(hmr.root_dir, ["gleam", ..source_file.extensions])
  let css_entries = scan_fingerprint(hmr.public_dir, ["css"])
  let code_hash =
    exact.slice(crypto.sha256_hex(string.join(code_entries, "\n")), 0, 16)
  let css_hash =
    exact.slice(crypto.sha256_hex(string.join(css_entries, "\n")), 0, 16)
  JObj([#("code", JStr(code_hash)), #("css", JStr(css_hash))])
}

pub fn hmr_response(hmr: HmrState) -> Response {
  http.response_json(hmr_fingerprint(hmr), 200)
  |> http.set_header("Cache-Control", "no-store")
  |> http.set_header("X-Content-Type-Options", "nosniff")
}

// --- Errors ---

/// What everybody but the developer reads about an error.
pub const says_nothing = "Something went wrong"

/// Whether the visitor may read what an error tells (its message, files, lines, SQL): in
/// development, and at this computer. A guard that lets others into Studio changes nothing
/// here.
pub fn is_developer(req: Request) -> Bool {
  !env.is_production() && visitor.is_local(req)
}

/// The message of an error without passwords and tokens: they are nobody's to read, the
/// terminal's neither.
pub fn told(message: String) -> String {
  mask.start(message, 65_536).0 |> mask.secrets
}

/// The answer to a request that failed: with the details for the developer at this
/// computer, and without them for everybody else. JSON for what reads JSON.
pub fn failed(
  req: Request,
  message: String,
  queries: List(QueryLog),
) -> Response {
  let accepts = string.lowercase(http.header(req, "accept", ""))
  let wants_json =
    string.starts_with(req.path, "/_lyn/")
    || string.starts_with(req.path, "/api/")
    || {
      exact.contains(accepts, "application/json")
      && !exact.contains(accepts, "text/html")
    }
  case wants_json, is_developer(req) {
    True, developer ->
      http.response_json(
        JObj([
          #("ok", JBool(False)),
          #(
            "error",
            JStr(case developer {
              True -> message
              False -> says_nothing
            }),
          ),
        ]),
        500,
      )
    False, True -> error_page(message, req, queries)
    False, False ->
      case env.is_production() {
        True -> http.response_text("Internal Server Error", 500)
        False -> plain_page()
      }
  }
}

// (the titles: a page that is open shows this text over itself while it is reloaded, see
// errorText() in runtime/hmr.js)
fn plain_page() -> Response {
  http.response_html(
    "<!doctype html>\n<html lang=\"en\">\n<head><meta charset=\"utf-8\"><title>Lyn error</title></head>\n<body>\n<h1>"
      <> says_nothing
      <> "</h1>\n<p>The details are in the terminal of the development server, and in a browser on the developer's own computer.</p>\n</body>\n</html>\n",
    500,
  )
  |> http.set_header("Cache-Control", "no-store")
}

fn error_page(
  message: String,
  req: Request,
  queries: List(QueryLog),
) -> Response {
  let q_html =
    queries
    |> list.map(fn(q) {
      "<li><code>"
      <> html.escape(told(q.sql))
      <> "</code> <small>("
      <> float.to_string(q.duration_ms)
      <> "ms)</small></li>"
    })
    |> string.concat
  let body =
    "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><title>Lyn error</title><style>body{font-family:system-ui,sans-serif;background:#1e1e26;color:#e5e7eb;padding:32px;max-width:860px;margin:auto}pre{background:#111827;padding:16px;border-radius:10px;overflow:auto;white-space:pre-wrap;color:#fca5a5}code{color:#93c5fd}</style></head><body><h1>Error on <code>"
    <> html.escape(told(req.path))
    <> "</code></h1><pre>"
    <> html.escape(message)
    <> "</pre><h3>Captured SQL Queries ("
    <> int.to_string(list.length(queries))
    <> ")</h3><ul>"
    <> q_html
    <> "</ul></body></html>"
  http.response_html(body, 500)
  |> http.set_header("Cache-Control", "no-store")
}
