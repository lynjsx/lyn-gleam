//// What answered the present request, and how it failed: noted while it runs, for
//// Studio's profiler. Kept with the request's own process.

import lyn/ffi
import lyn/json.{type JVal}

pub type Answered {
  /// `kind`: "page", "endpoint" or "rpc".
  Answered(
    kind: String,
    pattern: String,
    handler: String,
    params: List(#(String, JVal)),
  )
}

const route_key = "trace:route"

const error_key = "trace:error"

pub fn start() -> Nil {
  ffi.pdict_del(route_key)
  ffi.pdict_del(error_key)
}

pub fn answered(
  kind: String,
  pattern: String,
  handler: String,
  params: List(#(String, JVal)),
) -> Nil {
  ffi.pdict_put(route_key, Answered(kind, pattern, handler, params))
}

pub fn failed(message: String) -> Nil {
  ffi.pdict_put(error_key, message)
}

pub fn route() -> Result(Answered, Nil) {
  case ffi.pdict_get(route_key) {
    Ok(v) -> Ok(ffi.unsafe_coerce(v))
    Error(_) -> Error(Nil)
  }
}

pub fn error() -> Result(String, Nil) {
  case ffi.pdict_get(error_key) {
    Ok(v) -> Ok(ffi.unsafe_coerce(v))
    Error(_) -> Error(Nil)
  }
}
