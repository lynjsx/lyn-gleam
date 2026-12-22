//// Other services that this app calls: their address, and the server functions they
//// have. `call` runs one of those, signed when the app has a key for it
//// (batteries.mesh_configure_hmac or mesh_configure_ed25519).

import gleam/int
import gleam/list
import gleam/result
import gleam/string
import lyn/batteries
import lyn/env
import lyn/ffi
import lyn/json.{type JVal, JArr, JBool, JObj, JStr}

pub type Service {
  Service(
    name: String,
    /// Where its server functions answer: "https://billing.internal/_lyn/rpc"
    url: String,
    /// What the names of its functions start with: ["billing_"]
    prefixes: List(String),
    timeout_seconds: Int,
    /// How often a call that didn't reach it is sent again
    retries: Int,
    signed: Bool,
  )
}

const prefix = "service:"

/// A service with the usual limits: 15 seconds, no second try, signed when there is a key.
pub fn register(name: String, url: String, prefixes: List(String)) -> Nil {
  register_with(Service(name, url, prefixes, 15, 0, True))
}

pub fn register_with(service: Service) -> Nil {
  ffi.kv_put(prefix <> service.name, service)
}

pub fn reset() -> Nil {
  ffi.kv_clear_prefix(prefix)
}

pub fn all() -> List(Service) {
  ffi.kv_keys_prefix(prefix)
  |> list.sort(string.compare)
  |> list.filter_map(ffi.kv_get)
  |> list.map(ffi.unsafe_coerce)
}

/// This app's own name between services: LYN_SERVICE_NAME, or the name in lyn.json.
pub fn own_name(project_name: String) -> String {
  case env.get("LYN_SERVICE_NAME", ""), project_name {
    "", "" -> "app"
    "", name -> name
    name, _ -> name
  }
}

/// Whether calls to this service carry a signature.
pub fn is_signed(service: Service) -> Bool {
  service.signed && batteries.mesh_signs() != Error(Nil)
}

/// Runs a server function of the service that has it, by the start of its name.
pub fn call(function: String, args: List(JVal)) -> Result(JVal, String) {
  let has = fn(s: Service) {
    list.any(s.prefixes, string.starts_with(function, _))
  }
  use service <- result.try(
    list.find(all(), has)
    |> result.replace_error("No service has the function " <> function),
  )
  let body = json.encode(JObj([#("fn", JStr(function)), #("args", JArr(args))]))
  use #(status, answer) <- result.try(send(service, body, service.retries))
  case json.parse(answer) {
    Ok(v) ->
      case json.get(v, "ok") {
        JBool(True) -> Ok(json.get(v, "result"))
        _ ->
          Error(service.name <> ": " <> json.get_str(v, "error", "it refused"))
      }
    Error(_) ->
      Error(service.name <> " answered with status " <> int.to_string(status))
  }
}

fn send(
  service: Service,
  body: String,
  tries: Int,
) -> Result(#(Int, String), String) {
  // (each try is signed anew: a signature counts once)
  use signature <- result.try(case is_signed(service), batteries.mesh_signs() {
    True, Ok(alg) ->
      batteries.mesh_sign_request(
        own_name(""),
        "POST",
        path_of(service.url),
        body,
        alg,
        0,
      )
    _, _ -> Ok([])
  })
  let headers = [
    #("content-type", "application/json"),
    #("x-lyn-rpc", "1"),
    ..signature
  ]
  case post(service.url, headers, body, service.timeout_seconds * 1000) {
    Error(_) if tries > 0 -> send(service, body, tries - 1)
    Error(e) -> Error(service.name <> " can't be reached: " <> e)
    Ok(#(status, answer)) -> Ok(#(status, answer))
  }
}

fn path_of(url: String) -> String {
  case ffi.regex_find_all(url, "^[a-z]+://[^/?#]*([^?#]*)") {
    [[path, ..], ..] if path != "" -> path
    _ -> "/"
  }
}

@external(erlang, "lyn_service_ffi", "post")
fn post(
  url: String,
  headers: List(#(String, String)),
  body: String,
  timeout_ms: Int,
) -> Result(#(Int, String), String)
