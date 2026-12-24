//// Middleware Pipeline, SecurityHeaders (H-05 CSP + HTTPS-only HSTS),
//// Fail-Closed CORS (H-05), and Fixed-Window RateLimiter (H-12).

import gleam/int
import gleam/list
import gleam/string
import lyn/exact
import lyn/ffi
import lyn/http.{type Request, type Response}
import lyn/json

pub type Next =
  fn(Request) -> Response

pub type Middleware =
  fn(Request, Next) -> Response

pub type CorsConfig {
  CorsConfig(
    allowed_origins: List(String),
    allowed_methods: List(String),
    allowed_headers: List(String),
    allow_credentials: Bool,
    max_age: Int,
  )
}

pub type RateLimitResult {
  RateLimitResult(allowed: Bool, remaining: Int, retry_after: Int)
}

const mw_prefix = "mw_named:"

const rl_prefix = "ratelimit:"

pub fn run(
  req: Request,
  middlewares: List(Middleware),
  core: Next,
) -> Response {
  case middlewares {
    [] -> core(req)
    [mw, ..rest] -> mw(req, fn(r) { run(r, rest, core) })
  }
}

pub fn register_named(name: String, mw: Middleware) -> Nil {
  ffi.kv_put(mw_prefix <> name, mw)
}

pub fn names() -> List(String) {
  ffi.kv_keys_prefix(mw_prefix)
  |> list.map(fn(k) { exact.drop_start(k, exact.length(mw_prefix)) })
}

pub fn get_named(name: String) -> Result(Middleware, Nil) {
  case ffi.kv_get(mw_prefix <> name) {
    Ok(v) -> Ok(ffi.unsafe_coerce(v))
    Error(_) -> Error(Nil)
  }
}

/// H-05: Apply default security headers (CSP, X-Frame-Options, X-Content-Type-Options, Referrer-Policy, Permissions-Policy, HTTPS-only HSTS).
pub fn apply_security_headers(
  res: Response,
  req: Request,
  csp_nonce: String,
) -> Response {
  let script_src = case csp_nonce == "" {
    True -> "script-src 'self' 'unsafe-inline'"
    False -> "script-src 'self' 'nonce-" <> csp_nonce <> "'"
  }
  let csp =
    "default-src 'self'; "
    <> script_src
    <> "; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'self'; form-action 'self'"
  let res =
    res
    |> set_if_missing("Content-Security-Policy", csp)
    |> set_if_missing("X-Content-Type-Options", "nosniff")
    |> set_if_missing("X-Frame-Options", "DENY")
    |> set_if_missing("Referrer-Policy", "strict-origin-when-cross-origin")
    |> set_if_missing(
      "Permissions-Policy",
      "geolocation=(), microphone=(), camera=()",
    )
  case req.scheme == "https" {
    True ->
      set_if_missing(
        res,
        "Strict-Transport-Security",
        "max-age=31536000; includeSubDomains",
      )
    False -> res
  }
}

fn set_if_missing(res: Response, name: String, val: String) -> Response {
  case http.response_header(res, name) == "" {
    True -> http.set_header(res, name, val)
    False -> res
  }
}

pub fn security_headers_middleware(csp_nonce: String) -> Middleware {
  fn(req: Request, next: Next) {
    apply_security_headers(next(req), req, csp_nonce)
  }
}

/// H-05: Fail-closed CORS validator — refuses `*` wildcard combined with `allow_credentials = True`.
pub fn cors_middleware(cfg: CorsConfig) -> Result(Middleware, String) {
  let has_wildcard = list.any(cfg.allowed_origins, fn(o) { o == "*" })
  case has_wildcard && cfg.allow_credentials {
    True ->
      Error(
        "CORS configuration rejected: wildcard '*' cannot be combined with allow_credentials=True (H-05)",
      )
    False ->
      Ok(fn(req, next) {
        let origin = http.header(req, "origin", "")
        let allowed_origin = case origin == "" {
          True -> ""
          False ->
            case has_wildcard {
              True -> "*"
              False ->
                case list.any(cfg.allowed_origins, fn(o) { o == origin }) {
                  True -> origin
                  False -> ""
                }
            }
        }
        case req.method == "OPTIONS" && origin != "" {
          True ->
            case allowed_origin == "" {
              True -> http.response_text("CORS Forbidden", 403)
              False -> {
                let r =
                  http.Response(status: 204, headers: [], body: <<>>)
                  |> http.set_header(
                    "Access-Control-Allow-Origin",
                    allowed_origin,
                  )
                  |> http.set_header(
                    "Access-Control-Allow-Methods",
                    string.join(cfg.allowed_methods, ", "),
                  )
                  |> http.set_header(
                    "Access-Control-Allow-Headers",
                    string.join(cfg.allowed_headers, ", "),
                  )
                  |> http.set_header(
                    "Access-Control-Max-Age",
                    int.to_string(cfg.max_age),
                  )
                  |> http.set_header("Vary", "Origin")
                case cfg.allow_credentials {
                  True ->
                    http.set_header(
                      r,
                      "Access-Control-Allow-Credentials",
                      "true",
                    )
                  False -> r
                }
              }
            }
          False -> {
            let res = next(req)
            case allowed_origin == "" {
              True -> res
              False -> {
                let r =
                  res
                  |> http.set_header(
                    "Access-Control-Allow-Origin",
                    allowed_origin,
                  )
                  |> http.set_header("Vary", "Origin")
                case cfg.allow_credentials {
                  True ->
                    http.set_header(
                      r,
                      "Access-Control-Allow-Credentials",
                      "true",
                    )
                  False -> r
                }
              }
            }
          }
        }
      })
  }
}

// --- H-12: Fixed-Window Rate Limiter ---

pub fn rate_limit_reset() -> Nil {
  ffi.hits_reset()
}

pub fn rate_limit_hit(
  key: String,
  max_hits: Int,
  window_sec: Int,
) -> RateLimitResult {
  let #(count, left) = ffi.hit(rl_prefix <> key, int.max(1, window_sec), 1)
  RateLimitResult(
    allowed: count <= max_hits,
    remaining: int.max(0, max_hits - count),
    retry_after: int.max(1, left),
  )
}

pub fn rate_limit_middleware(
  scope: String,
  max_hits: Int,
  window_sec: Int,
) -> Middleware {
  fn(req: Request, next: Next) {
    let check =
      rate_limit_hit(
        scope <> ":" <> http.network(req.remote_addr),
        max_hits,
        window_sec,
      )
    case check.allowed {
      False ->
        http.response_json(
          json.obj([#("error", json.JStr("Too many requests"))]),
          429,
        )
        |> http.set_header("Retry-After", int.to_string(check.retry_after))
      True ->
        next(req)
        |> http.set_header(
          "X-RateLimit-Remaining",
          int.to_string(check.remaining),
        )
    }
  }
}
