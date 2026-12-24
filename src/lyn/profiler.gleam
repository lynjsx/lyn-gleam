//// Studio's Profiler: the last requests with their SQL, parameters and answers.
////
//// Kept in memory, newest first, at most 80 requests with at most 50 queries each, and
//// only in development. Secrets stay out (`lyn/redact`): by the names of headers, fields
//// and columns, and by a server function's parameters, whose arguments go by position.

import gleam/float
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import lyn/auth
import lyn/db.{type QueryLog}
import lyn/env
import lyn/ffi
import lyn/http.{type Request, type Response}
import lyn/json.{type JVal, JArr, JBool, JFloat, JInt, JNull, JObj, JStr}
import lyn/mask
import lyn/redact
import lyn/rpc
import lyn/runtime
import lyn/trace

const prefix = "profiler:"

const compile_prefix = "last_compile:"

const max_entries = 80

const max_queries = 50

/// The bytes of a request body, and of an answer, that are looked at.
const max_body = 4096

const max_json = 262_144

const max_preview = 512

/// Notes a request that was answered. Nothing is kept in production.
pub fn record(
  id: String,
  req: Request,
  res: Response,
  duration_us: Int,
  queries: List(QueryLog),
) -> Nil {
  case env.is_production() {
    True -> Nil
    False -> {
      // (every entry has a key of its own: requests that end together are both kept)
      let key = prefix <> id <> ":"
      ffi.kv_put(
        key <> string.pad_start(int.to_string(ffi.next_number()), 20, "0"),
        entry(req, res, duration_us, queries),
      )
      ffi.kv_keys_prefix(key)
      |> list.sort(fn(a, b) { string.compare(b, a) })
      |> list.drop(max_entries)
      |> list.each(ffi.kv_del)
    }
  }
}

pub fn entries(id: String) -> List(JVal) {
  ffi.kv_keys_prefix(prefix <> id <> ":")
  |> list.sort(fn(a, b) { string.compare(b, a) })
  |> list.filter_map(ffi.kv_get)
  |> list.map(ffi.unsafe_coerce)
}

pub fn clear(id: String) -> Nil {
  ffi.kv_clear_prefix(prefix <> id <> ":")
}

/// The last time the project's files were compiled, for Studio's overview.
pub fn record_compile(id: String, duration_us: Int, files: Int) -> Nil {
  let now = ffi.now_ms()
  ffi.kv_put(
    compile_prefix <> id,
    JObj([
      #("durationMs", JFloat(ms(duration_us))),
      #("compiledFiles", JInt(files)),
      #("totalFiles", JInt(files)),
      #("time", JStr(ffi.clock())),
      #("timestamp", JFloat(int.to_float(now) /. 1000.0)),
    ]),
  )
}

pub fn last_compile(id: String) -> JVal {
  case ffi.kv_get(compile_prefix <> id) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> JNull
  }
}

/// Microseconds as milliseconds, with two decimals.
pub fn ms(us: Int) -> Float {
  int.to_float(us / 10) /. 100.0
}

// --- One request ---

fn entry(
  req: Request,
  res: Response,
  duration_us: Int,
  queries: List(QueryLog),
) -> JVal {
  let route = trace.route()
  let route_params = case route {
    Ok(r) -> JObj(r.params)
    Error(_) -> JObj([])
  }
  let query = JObj(list.map(req.query, fn(q) { #(q.0, JStr(q.1)) }))
  let sent = sent_by(req)
  let #(body, by_position) = case sent {
    Fields(v) -> redact_call(v)
    _ -> #(JNull, [])
  }
  let secrets =
    list.flatten([
      by_position,
      redact.secrets("", query),
      redact.secrets("", route_params),
      redact.secrets("", body),
    ])
    |> list.unique
  let shown_body = case sent {
    Nothing -> JNull
    Fields(_) -> redact.value(body, secrets)
    Words(bytes) -> JStr(shown_text(bytes, max_body, secrets))
  }
  let is_call = json.has_key(body, "fn") || json.has_key(body, "batch")
  let now = ffi.now_ms()
  JObj([
    #("id", JStr(ffi.random_hex(4))),
    #("time", JStr(ffi.clock())),
    #("timestamp", JFloat(int.to_float(now) /. 1000.0)),
    #("method", JStr(req.method)),
    #("uri", JStr(redact.text(req.raw_target, secrets))),
    #("path", JStr(redact.forget(req.path, secrets))),
    #("ip", JStr(req.remote_addr)),
    #("status", JInt(res.status)),
    #("durationMs", JFloat(ms(duration_us))),
    #("memoryMb", JFloat(ffi.memory_mb())),
    #("route", case route {
      Error(_) -> JNull
      Ok(r) ->
        JObj([
          #("kind", JStr(r.kind)),
          #("pattern", JStr(r.pattern)),
          #("handler", JStr(r.handler)),
          #("params", redact.value(route_params, secrets)),
        ])
    }),
    #(
      "params",
      JObj([
        #("query", redact.value(query, secrets)),
        #("route", redact.value(route_params, secrets)),
        #("body", shown_body),
        #("rpc", case is_call {
          True -> shown_body
          False -> JNull
        }),
      ]),
    ),
    #("headers", redact.headers(req.headers, secrets)),
    #(
      "context",
      JObj([
        #("user", who(secrets)),
        #("isImpersonating", JBool(auth.is_impersonating())),
        #("values", redact.value(JObj(runtime.context_all()), secrets)),
      ]),
    ),
    #(
      "response",
      JObj([
        #("status", JInt(res.status)),
        #("size", JInt(ffi.bin_size(res.body))),
        #("headers", redact.headers(res.headers, secrets)),
        #("preview", preview(res.body, secrets)),
      ]),
    ),
    #("queryCount", JInt(list.length(queries))),
    #(
      "totalSqlMs",
      JFloat(float.to_precision(
        list.fold(queries, 0.0, fn(sum, q) { sum +. q.duration_ms }),
        2,
      )),
    ),
    #(
      "queries",
      JArr(list.take(queries, max_queries) |> list.map(shown_query(_, secrets))),
    ),
    #("error", case trace.error(), res.status >= 500 {
      Ok(message), _ -> JStr(redact.text(message, secrets))
      _, True -> JStr(redact.text(error_of(res.body), secrets))
      _, False -> JNull
    }),
  ])
}

fn shown_query(q: QueryLog, secrets: List(String)) -> JVal {
  JObj([
    #("connection", JStr("default")),
    #("sql", JStr(redact.statement(q.sql, secrets))),
    #("bindings", redact.bindings(q.sql, q.bindings, secrets)),
    #("durationMs", JFloat(q.duration_ms)),
    #("rows", JInt(q.rows)),
    #("time", JInt(q.time)),
  ])
}

fn error_of(body: BitArray) -> String {
  case ffi.utf8_from_bin(body) |> result.try(json.parse) {
    Ok(v) -> json.get_str(v, "error", "Server error")
    Error(_) -> "Server error"
  }
}

fn who(secrets: List(String)) -> JVal {
  let known =
    json.get_pairs(ffi.attempt(auth.user) |> result.unwrap(JNull))
    |> list.filter(fn(p) {
      list.contains(["id", "name", "fullName", "email", "role", "status"], p.0)
    })
  case known {
    [] -> JNull
    _ -> redact.value(JObj(known), secrets)
  }
}

// --- Bodies ---

/// What a request sent: its fields, or its text when it has none that can be read.
type Sent {
  Nothing
  Fields(JVal)
  Words(BitArray)
}

fn sent_by(req: Request) -> Sent {
  case req.body, req.fields, req.files {
    <<>>, _, _ -> Nothing
    _, [], [] ->
      case read_json(req.body) {
        Ok(v) -> Fields(v)
        Error(_) -> Words(req.body)
      }
    _, fields, files ->
      Fields(
        JObj(list.append(
          list.map(fields, fn(f) { #(f.0, JStr(f.1)) }),
          list.map(files, fn(f) {
            #(
              f.field_name,
              JStr(f.filename <> " (" <> int.to_string(f.size) <> " bytes)"),
            )
          }),
        )),
      )
  }
}

/// A body that is a JSON object or list, unless it is very large.
fn read_json(body: BitArray) -> Result(JVal, Nil) {
  case ffi.bin_size(body) <= max_json {
    False -> Error(Nil)
    True ->
      case ffi.utf8_from_bin(body) |> result.try(json.parse) {
        Ok(JObj(_) as v) | Ok(JArr(_) as v) -> Ok(v)
        _ -> Error(Nil)
      }
  }
}

fn shown_text(body: BitArray, limit: Int, secrets: List(String)) -> String {
  let size = ffi.bin_size(body)
  // (the secrets go before the cut, which could leave half of one)
  case ffi.utf8_prefix(body, 16 * limit) {
    Error(_) -> "(" <> int.to_string(size) <> " bytes)"
    Ok(start) -> {
      let known = redact.forget(start, secrets)
      let part = ffi.cut(known, limit)
      redact.text(part, secrets)
      <> case part == known && ffi.bin_size(<<start:utf8>>) == size {
        True -> ""
        False -> "… (truncated)"
      }
    }
  }
}

fn preview(body: BitArray, secrets: List(String)) -> JVal {
  case body, read_json(body) {
    <<>>, _ -> JNull
    _, Ok(v) -> redact.value(v, secrets)
    _, Error(_) -> JStr(shown_text(body, max_preview, secrets))
  }
}

/// Server functions take their arguments by position: the names are the function's
/// parameters. A function that isn't known keeps none of its text arguments. Gives the
/// masked call, and what was masked.
fn redact_call(call: JVal) -> #(JVal, List(String)) {
  // (a list of calls without its "batch" is refused, but may have the same in it)
  use <- on_list(call)
  case json.get(call, "batch"), json.get(call, "fn"), json.get(call, "args") {
    JArr(calls), _, _ -> {
      let #(shown, secrets) = list.unzip(list.map(calls, redact_call))
      #(json.set(call, "batch", JArr(shown)), list.flatten(secrets))
    }
    _, name, JArr(args) if name != JNull -> {
      let params = case rpc.get(json.as_str(name)) {
        Ok(spec) -> list.map(spec.params, fn(p) { p.name })
        Error(_) -> []
      }
      let #(shown, secrets) =
        list.index_map(args, fn(arg, i) {
          let named = case list.drop(params, i), list.last(params), arg {
            [name, ..], _, _ -> name
            [], Ok(name), _ -> name
            [], Error(_), JStr(_) -> "secret"
            [], Error(_), _ -> ""
          }
          case redact.is_sensitive(named) {
            True -> #(JStr(mask.dots), redact.secrets(named, arg))
            False -> #(arg, [])
          }
        })
        |> list.unzip
      #(json.set(call, "args", JArr(shown)), list.flatten(secrets))
    }
    _, _, _ -> #(call, [])
  }
}

fn on_list(
  v: JVal,
  otherwise: fn() -> #(JVal, List(String)),
) -> #(JVal, List(String)) {
  case v {
    JArr(items) -> {
      let #(shown, secrets) = list.unzip(list.map(items, redact_call))
      #(JArr(shown), list.flatten(secrets))
    }
    _ -> otherwise()
  }
}
