//// ServerRegistry (`POST /_lyn/rpc`, H-07 Transport Checks, H-24 Strict JSON Typing, Batch RPC up to 100).

import gleam/int
import gleam/list
import gleam/string
import lyn/exact
import lyn/ffi
import lyn/guard
import lyn/http.{type Request, type Response}
import lyn/json.{type JVal, JArr, JBool, JFloat, JInt, JNull, JObj, JStr}

pub const max_body_bytes = 1_048_576

pub const max_batch_size = 100

pub type ParamSpec {
  ParamSpec(name: String, param_type: String, optional: Bool, default: JVal)
}

pub type RouteAttrs {
  RouteAttrs(
    require_auth: Bool,
    abilities: List(String),
    permissions: List(String),
    middlewares: List(String),
    rate_limit: Result(#(Int, Int), Nil),
    service: String,
    csrf: Bool,
  )
}

pub type RpcSpec {
  RpcSpec(
    name: String,
    params: List(ParamSpec),
    attrs: RouteAttrs,
    source_file: String,
    handler: fn(List(JVal), Request) -> Result(JVal, #(Int, String)),
  )
}

const rpc_prefix = "rpc:"

pub fn empty_attrs() -> RouteAttrs {
  RouteAttrs(
    require_auth: False,
    abilities: [],
    permissions: [],
    middlewares: [],
    rate_limit: Error(Nil),
    service: "",
    csrf: True,
  )
}

pub fn reset() -> Nil {
  ffi.kv_clear_prefix(rpc_prefix)
}

pub fn register(spec: RpcSpec) -> Nil {
  ffi.kv_put(rpc_prefix <> spec.name, spec)
}

pub fn get(name: String) -> Result(RpcSpec, Nil) {
  case ffi.kv_get(rpc_prefix <> name) {
    Ok(v) -> Ok(ffi.unsafe_coerce(v))
    Error(_) -> Error(Nil)
  }
}

const exposed_prefix = "rpc_exposed:"

/// Which functions a project's browser code calls. Only these answer at `/_lyn/rpc`;
/// the compiler sets the list, and replaces it when a file changes.
pub fn set_exposed(project: String, names: List(String)) -> Nil {
  ffi.kv_put(exposed_prefix <> "project:" <> project, names)
}

/// Opens one function to JavaScript of your own that Lyn didn't compile.
pub fn expose(name: String) -> Nil {
  ffi.kv_put(exposed_prefix <> "name:" <> name, [name])
}

pub fn is_exposed(name: String) -> Bool {
  ffi.kv_keys_prefix(exposed_prefix)
  |> list.any(fn(k) {
    case ffi.kv_get(k) {
      Ok(v) -> {
        let names: List(String) = ffi.unsafe_coerce(v)
        list.contains(names, name)
      }
      Error(_) -> False
    }
  })
}

pub fn all_names() -> List(String) {
  ffi.kv_keys_prefix(rpc_prefix)
  |> list.map(fn(k) { exact.drop_start(k, exact.length(rpc_prefix)) })
  |> list.sort(string.compare)
}

pub fn all() -> List(RpcSpec) {
  all_names()
  |> list.filter_map(get)
}

/// H-07 + H-24: Full RPC HTTP handler (single and batch calls).
pub fn handle(req: Request) -> Response {
  case req.method == "POST" {
    False ->
      http.response_json(
        JObj([#("ok", JBool(False)), #("error", JStr("Method not allowed"))]),
        405,
      )
      |> http.set_header("Allow", "POST")
    True ->
      case ffi.bin_size(req.body) > max_body_bytes {
        True ->
          http.response_json(
            JObj([
              #("ok", JBool(False)),
              #("error", JStr("RPC payload exceeds 1 MB limit (H-06)")),
            ]),
            413,
          )
        False -> {
          let ct = string.lowercase(http.header(req, "content-type", ""))
          let has_hdr = http.header(req, "x-lyn-rpc", "") == "1"
          case !exact.contains(ct, "application/json") || !has_hdr {
            True ->
              http.response_json(
                JObj([
                  #("ok", JBool(False)),
                  #(
                    "error",
                    JStr(
                      "RPC requires Content-Type: application/json and X-Lyn-Rpc: 1 (H-07)",
                    ),
                  ),
                ]),
                400,
              )
            False ->
              case http.is_cross_site(req) {
                True ->
                  http.response_json(
                    JObj([
                      #("ok", JBool(False)),
                      #("error", JStr("Cross-site RPC blocked (H-07)")),
                    ]),
                    403,
                  )
                False ->
                  case json.parse(http.body_text(req)) {
                    Error(e) ->
                      http.response_json(
                        JObj([
                          #("ok", JBool(False)),
                          #("error", JStr("Invalid JSON: " <> e)),
                        ]),
                        400,
                      )
                    Ok(body) ->
                      case json.has_key(body, "batch") {
                        True -> handle_batch(json.get_arr(body, "batch"), req)
                        False -> {
                          let fn_name = json.get_str(body, "fn", "")
                          let args = json.get_arr(body, "args")
                          case invoke_single(fn_name, args, req) {
                            Ok(res) ->
                              http.response_json(
                                JObj([#("ok", JBool(True)), #("result", res)]),
                                200,
                              )
                            Error(#(status, err_msg)) ->
                              http.response_json(
                                JObj([
                                  #("ok", JBool(False)),
                                  #("error", JStr(err_msg)),
                                ]),
                                status,
                              )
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

fn handle_batch(calls: List(JVal), req: Request) -> Response {
  case list.length(calls) > max_batch_size {
    True ->
      http.response_json(
        JObj([
          #("ok", JBool(False)),
          #("error", JStr("Batch RPC limit (100) exceeded")),
        ]),
        400,
      )
    False -> {
      let results =
        list.map(calls, fn(c) {
          let fn_name = json.get_str(c, "fn", "")
          let args = json.get_arr(c, "args")
          case invoke_single(fn_name, args, req) {
            Ok(res) -> JObj([#("ok", JBool(True)), #("result", res)])
            Error(#(st, msg)) ->
              JObj([
                #("ok", JBool(False)),
                #("status", JInt(st)),
                #("error", JStr(msg)),
              ])
          }
        })
      http.response_json(
        JObj([#("ok", JBool(True)), #("results", JArr(results))]),
        200,
      )
    }
  }
}

const result_key = "rpc_result"

fn invoke_single(
  fn_name: String,
  raw_args: List(JVal),
  req: Request,
) -> Result(JVal, #(Int, String)) {
  // A function that exists but isn't called by a page is answered like one that
  // doesn't exist, so that nobody can find out which there are.
  case get(fn_name), is_exposed(fn_name) {
    Ok(spec), True -> guarded(spec, raw_args, req)
    _, _ -> Error(#(404, "Unknown server function"))
  }
}

fn guarded(
  spec: RpcSpec,
  raw_args: List(JVal),
  req: Request,
) -> Result(JVal, #(Int, String)) {
  let attrs = spec.attrs
  case
    guard.check(
      "rpc:" <> spec.name,
      attrs.rate_limit,
      attrs.require_auth,
      attrs.abilities,
      attrs.permissions,
      req,
    )
  {
    Error(refusal) -> Error(#(refusal.status, refusal.message))
    Ok(_) ->
      case validate_typed_args(spec.params, raw_args) {
        Error(msg) -> Error(#(400, msg))
        Ok(args) -> {
          ffi.pdict_del(result_key)
          let res =
            guard.with_middlewares(attrs.middlewares, req, fn(r) {
              ffi.pdict_put(result_key, spec.handler(args, r))
              http.response_text("", 200)
            })
          case ffi.pdict_get(result_key) {
            Ok(v) -> ffi.unsafe_coerce(v)
            // A middleware answered itself: the function didn't run.
            Error(_) ->
              Error(#(
                case res.status >= 400 {
                  True -> res.status
                  False -> 403
                },
                "Refused",
              ))
          }
        }
      }
  }
}

/// H-24: Strict JSON typing (rejects `"5"` for `int`, `1` for `bool`, etc.).
pub fn validate_typed_args(
  params: List(ParamSpec),
  raw_args: List(JVal),
) -> Result(List(JVal), String) {
  case list.length(raw_args) > list.length(params) {
    True ->
      Error(
        "Too many arguments: expected at most "
        <> int.to_string(list.length(params)),
      )
    False -> match_params(params, raw_args, [])
  }
}

fn match_params(
  params: List(ParamSpec),
  args: List(JVal),
  acc: List(JVal),
) -> Result(List(JVal), String) {
  case params, args {
    [], [] -> Ok(list.reverse(acc))
    [p, ..pt], [] ->
      case p.optional {
        True -> match_params(pt, [], [p.default, ..acc])
        False -> Error("Missing required argument '" <> p.name <> "'")
      }
    [p, ..pt], [a, ..at] ->
      case a == JNull && p.optional {
        True -> match_params(pt, at, [p.default, ..acc])
        False ->
          case check_arg_type(p, a) {
            Error(e) -> Error(e)
            Ok(v) -> match_params(pt, at, [v, ..acc])
          }
      }
    [], _ -> Error("Too many arguments")
  }
}

fn check_arg_type(p: ParamSpec, a: JVal) -> Result(JVal, String) {
  case string.lowercase(p.param_type) {
    "int" | "integer" ->
      case a {
        JInt(_) -> Ok(a)
        _ -> Error("Argument '" <> p.name <> "' must be an integer (H-24)")
      }
    "float" | "double" | "number" ->
      case a {
        JInt(_) | JFloat(_) -> Ok(a)
        _ -> Error("Argument '" <> p.name <> "' must be a number (H-24)")
      }
    "bool" | "boolean" ->
      case a {
        JBool(_) -> Ok(a)
        _ -> Error("Argument '" <> p.name <> "' must be a boolean (H-24)")
      }
    "string" ->
      case a {
        JStr(_) -> Ok(a)
        _ -> Error("Argument '" <> p.name <> "' must be a string (H-24)")
      }
    "array" | "list" ->
      case a {
        JArr(_) -> Ok(a)
        _ -> Error("Argument '" <> p.name <> "' must be an array (H-24)")
      }
    "object" | "map" ->
      case a {
        JObj(_) -> Ok(a)
        _ -> Error("Argument '" <> p.name <> "' must be an object (H-24)")
      }
    _ -> Ok(a)
  }
}
