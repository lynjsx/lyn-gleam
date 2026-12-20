//// Dev HMR (JSON source/CSS fingerprint /_lyn/hmr), Request/SQL Profiler & Dev ErrorPage.

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import lyn/crypto
import lyn/db.{type QueryLog}
import lyn/ffi
import lyn/html
import lyn/http.{type Request, type Response}
import lyn/json.{type JVal, JArr, JInt, JObj, JStr}

pub type HmrState {
  HmrState(root_dir: String, public_dir: String)
}

pub type ProfileEntry {
  ProfileEntry(
    id: String,
    time: String,
    method: String,
    path: String,
    status: Int,
    duration_ms: Int,
    kind: String,
    handler: String,
    queries: List(QueryLog),
    error: String,
  )
}

const prof_prefix = "profiler:"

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
  |> http.set_header("X-Lyn-Project", project_id(hmr.root_dir))
}

/// Which project a development server serves, for `lyngl dev --reuse`. A hash, so that
/// the folder stays private.
pub fn project_id(root_dir: String) -> String {
  string.slice(crypto.sha256_hex(ffi.file_identity(root_dir)), 0, 16)
}

pub type Answer {
  /// The development server of this project
  ThisProject
  AnotherServer
  Nobody
}

/// What answers at a port of this computer.
pub fn who_answers(root_dir: String, host: String, port: Int) -> Answer {
  let ask =
    "GET /_lyn/hmr HTTP/1.1\r\nHost: 127.0.0.1:"
    <> int.to_string(port)
    <> "\r\nConnection: close\r\n\r\n"
  case ffi.tcp_exchange(host, port, <<ask:utf8>>) {
    Error(_) -> Nobody
    Ok(answer) -> {
      let head =
        bit_array.to_string(answer)
        |> result.unwrap("")
        |> string.lowercase
      case
        string.contains(
          head,
          "\r\nx-lyn-project: " <> project_id(root_dir) <> "\r\n",
        )
      {
        True -> ThisProject
        False -> AnotherServer
      }
    }
  }
}

// --- Request & SQL Profiler ---

pub fn profiler_new() -> String {
  let id = "prof_" <> crypto.random_hex(6)
  ffi.kv_put(prof_prefix <> id, [])
  id
}

pub fn profiler_record(
  prof_id: String,
  req: Request,
  res: Response,
  duration_ms: Int,
  kind: String,
  handler: String,
  queries: List(QueryLog),
  err_msg: String,
) -> Nil {
  let cur: List(ProfileEntry) = case ffi.kv_get(prof_prefix <> prof_id) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
  let entry =
    ProfileEntry(
      id: crypto.random_hex(6),
      time: ffi.datetime_iso(),
      method: req.method,
      path: req.path,
      status: res.status,
      duration_ms: duration_ms,
      kind: kind,
      handler: handler,
      queries: queries,
      error: err_msg,
    )
  ffi.kv_put(prof_prefix <> prof_id, list.take([entry, ..cur], 100))
}

pub fn profiler_entries(prof_id: String) -> List(ProfileEntry) {
  case ffi.kv_get(prof_prefix <> prof_id) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
}

pub fn profiler_entries_jval(prof_id: String) -> JVal {
  JArr(
    list.map(profiler_entries(prof_id), fn(e) {
      JObj([
        #("id", JStr(e.id)),
        #("time", JStr(e.time)),
        #("method", JStr(e.method)),
        #("path", JStr(e.path)),
        #("status", JInt(e.status)),
        #("durationMs", JInt(e.duration_ms)),
        #("kind", JStr(e.kind)),
        #("handler", JStr(e.handler)),
        #("queryCount", JInt(list.length(e.queries))),
        #(
          "queries",
          JArr(
            list.map(e.queries, fn(q) {
              JObj([#("sql", JStr(q.sql)), #("durationMs", JInt(q.duration_ms))])
            }),
          ),
        ),
        #("error", JStr(e.error)),
      ])
    }),
  )
}

pub fn profiler_clear(prof_id: String) -> Nil {
  ffi.kv_put(prof_prefix <> prof_id, [])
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
      <> int.to_string(q.duration_ms)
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
