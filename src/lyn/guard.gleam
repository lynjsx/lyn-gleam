//// The guards of pages, endpoints and server functions: one place, one rule.
//// Whatever isn't known (a middleware, an ability, a permission) refuses.

import gleam/int
import gleam/list
import gleam/string
import lyn/auth
import lyn/ffi
import lyn/http.{type Request, type Response}
import lyn/json.{JNull}
import lyn/middleware
import lyn/permissions

/// Why a request may not go on. `retry_after` is 0 unless the status is 429.
pub type Refusal {
  Refusal(status: Int, message: String, retry_after: Int)
}

pub fn check(
  scope: String,
  rate_limit: Result(#(Int, Int), Nil),
  require_auth: Bool,
  abilities: List(String),
  needed: List(String),
  req: Request,
) -> Result(Nil, Refusal) {
  case rate(scope, rate_limit, req) {
    Error(r) -> Error(r)
    Ok(_) ->
      case require_auth || abilities != [] || needed != [] {
        False -> Ok(Nil)
        True -> user_may(abilities, needed)
      }
  }
}

fn rate(
  scope: String,
  limit: Result(#(Int, Int), Nil),
  req: Request,
) -> Result(Nil, Refusal) {
  case limit {
    Error(_) -> Ok(Nil)
    Ok(#(max_hits, window)) -> {
      let hit =
        middleware.rate_limit_hit(
          "attr:" <> scope <> ":" <> http.network(req.remote_addr),
          max_hits,
          window,
        )
      case hit.allowed {
        True -> Ok(Nil)
        False -> Error(Refusal(429, "Too many requests", hit.retry_after))
      }
    }
  }
}

fn user_may(
  abilities: List(String),
  needed: List(String),
) -> Result(Nil, Refusal) {
  let u = auth.user()
  let may =
    list.all(abilities, fn(a) { auth.can_for(a, [], u) })
    && list.all(needed, fn(p) { permissions.allowed_for(p, u) })
  case u == JNull, may {
    True, _ -> Error(Refusal(401, "Unauthenticated", 0))
    False, False -> Error(Refusal(403, "Forbidden", 0))
    False, True -> Ok(Nil)
  }
}

/// Runs the named middlewares around `core`. One unknown name stops the request: a
/// misspelled guard must not mean "no guard".
pub fn with_middlewares(
  names: List(String),
  req: Request,
  core: fn(Request) -> Response,
) -> Response {
  case list.try_map(names, middleware.get_named) {
    Ok(mws) -> middleware.run(req, mws, core)
    Error(_) -> {
      let unknown =
        list.filter(names, fn(n) { middleware.get_named(n) == Error(Nil) })
      ffi.write_stderr(
        "[lyn] refused "
        <> req.path
        <> ": unknown middleware "
        <> string.join(unknown, ", ")
        <> "\n",
      )
      http.response_text("Internal Server Error", 500)
    }
  }
}

pub fn retry_header(res: Response, refusal: Refusal) -> Response {
  case refusal.retry_after > 0 {
    True ->
      http.set_header(res, "Retry-After", int.to_string(refusal.retry_after))
    False -> res
  }
}
