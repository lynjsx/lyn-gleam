//// While developing: hot reloading (a fingerprint of the source and CSS at /_lyn/hmr), and the page that
//// shows an error.

import gleam/float
import gleam/int
import gleam/list
import gleam/string
import lyn/crypto
import lyn/db.{type QueryLog}
import lyn/ffi
import lyn/html
import lyn/http.{type Request, type Response}
import lyn/json.{type JVal, JObj, JStr}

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
  let code_entries = scan_fingerprint(hmr.root_dir, ["lyngl", "gleam"])
  let css_entries = scan_fingerprint(hmr.public_dir, ["css"])
  let code_hash =
    string.slice(crypto.sha256_hex(string.join(code_entries, "\n")), 0, 16)
  let css_hash =
    string.slice(crypto.sha256_hex(string.join(css_entries, "\n")), 0, 16)
  JObj([#("code", JStr(code_hash)), #("css", JStr(css_hash))])
}

pub fn hmr_response(hmr: HmrState) -> Response {
  http.response_json(hmr_fingerprint(hmr), 200)
  |> http.set_header("Cache-Control", "no-store")
  |> http.set_header("X-Content-Type-Options", "nosniff")
}

pub fn render_error_page(
  err_msg: String,
  req: Request,
  queries: List(QueryLog),
) -> Response {
  let q_html =
    queries
    |> list.map(fn(q) {
      "<li><code>"
      <> html.escape(q.sql)
      <> "</code> <small>("
      <> float.to_string(q.duration_ms)
      <> "ms)</small></li>"
    })
    |> string.concat
  let body =
    "<!doctype html><html><head><meta charset=\"utf-8\"><title>Lyn-Gleam Dev Error</title><style>body{font-family:system-ui,sans-serif;background:#1e1e26;color:#e5e7eb;padding:32px;max-width:860px;margin:auto}pre{background:#111827;padding:16px;border-radius:10px;overflow:auto;color:#fca5a5}code{color:#93c5fd}</style></head><body><h1>Error on <code>"
    <> html.escape(req.path)
    <> "</code></h1><pre>"
    <> html.escape(err_msg)
    <> "</pre><h3>Captured SQL Queries ("
    <> int.to_string(list.length(queries))
    <> ")</h3><ul>"
    <> q_html
    <> "</ul></body></html>"
  http.response_html(body, 500)
  |> http.set_header("Cache-Control", "no-store")
}
