# Security

## Check these first

1. `APP_ENV=production` (which `lyngl serve` sets) and an `APP_KEY` of your own: `openssl rand -hex 32`.
2. Every `@Server` function and endpoint that isn't for everybody has a guard. A guard on the page isn't enough:
   [Guards](auth-and-middleware.md#guards).
3. Arguments are checked: whose order is it, is the number allowed?
4. State, `prop`, `context` and what functions return can be read by the visitor. Give them fields, not whole rows with a password in them.
5. HTTPS in front, with `LYN_TRUSTED_PROXIES` set: [below](#behind-a-proxy).

## What Lyn does

| | |
| --- | --- |
| Text in markup | Escaped. There is no attribute for raw HTML, and addresses such as `javascript:` are refused |
| Server functions | Only those that a page calls answer. Types of arguments are checked |
| Other sites | Requests that change something are refused when a page of another site sent them |
| Sessions | Random id, `HttpOnly`, `SameSite=Lax`, `Secure` over HTTPS |
| Passwords | PBKDF2 with SHA-256, compared in constant time |
| SQL | Values go separately from the text |
| Files | Paths can't leave `public` or a disk's folder; uploads are shown as pictures or downloaded |
| Mail | No line breaks in addresses and subjects; certificates are checked |
| Errors | In production the visitor reads "Something went wrong"; the rest is on stderr. While developing, only a browser on the same computer reads more, without passwords and keys |
| Studio, source maps, reloading | For this computer, never in production. [Some tunnels and proxies](studio.md#tunnels-and-proxies) can't be told from it |

## Headers

Every answer has `Content-Security-Policy`, `X-Content-Type-Options`, `X-Frame-Options: DENY`, `Referrer-Policy` and `Permissions-Policy`;
over HTTPS `Strict-Transport-Security` too. An answer that sets one itself keeps it.

```gleam
// src/headers.gleam
import lyn/app
import lyn/http

pub fn stricter(app_id: String) -> Nil {
  // scripts need a nonce that changes with each page, instead of 'unsafe-inline'
  app.enable_csp_nonce(app_id, True)
  app.use_middleware(app_id, fn(req, next) {
    next(req) |> http.set_header("Cross-Origin-Opener-Policy", "same-origin")
  })
}
```

## Behind a proxy

```text
LYN_TRUSTED_PROXIES=127.0.0.1,10.0.0.0/8
```

Only requests from these addresses may say who the visitor is (`X-Forwarded-For`) and that HTTPS was used (`X-Forwarded-Proto`). Without it
every visitor has the proxy's address, so they share one rate limit, and cookies aren't `Secure`.

## Links out

```gleam
// src/preview.gleam
import lyn/html

/// Refuses addresses inside your own network. A name can point there too: check again what it resolves to.
pub fn allowed(url: String) -> Bool {
  case html.validate_outbound_url(url) {
    Ok(_) -> True
    Error(_) -> False
  }
}
```

## Reporting a problem

See [SECURITY.md](../SECURITY.md).
