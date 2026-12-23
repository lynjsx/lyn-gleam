# Auth, Permissions and Middleware

## Signing in

```gleam
// ui/pages/login.lyngl
module shop/pages

pub fn Login() {
  Page.title("Sign in")
  let email = state("")
  let password = state("")
  let error = state("")

  fn send(e) {
    e.preventDefault();
    try {
      sign_in(email, password);
      navigate("/account", { reload: true });
    } catch (err) {
      error = err.message;
    }
  }

  return (
    <form onSubmit={send}>
      <input type="email" autocomplete="username" value={email} onInput={fn(e) { email = e.target.value }} />
      <input type="password" autocomplete="current-password" value={password} onInput={fn(e) { password = e.target.value }} />
      <button>Sign in</button>
      <p class="error">{error}</p>
    </form>
  )
}
```

```gleam
// src/accounts.gleam
import gleam/result
import lyn/auth
import lyn/crypto
import lyn/db
import lyn/json.{type JVal, JBool, JNull, JStr}
import lyn/rpc

pub fn register() -> Nil {
  // who is signed in: asked in each request that wants to know, once
  auth.configure_resolver(fn() {
    case auth.session_get("user_id") {
      JNull -> JNull
      id ->
        db.first("SELECT id, name, role FROM users WHERE id = ?", [id])
        |> result.unwrap(JNull)
    }
  })
  auth.set_login_redirect("/login")

  rpc.register(rpc.RpcSpec(
    name: "sign_in",
    params: [
      rpc.ParamSpec("email", "String", False, JNull),
      rpc.ParamSpec("password", "String", False, JNull),
    ],
    attrs: rpc.empty_attrs(),
    source_file: "src/accounts.gleam",
    handler: fn(args, req) {
      let assert [JStr(email), JStr(password)] = args
      case auth.signin_allowed(email, req), account(email, password) {
        False, _ -> Error(#(429, "Too many tries. Please wait a minute"))
        True, Ok(user) -> {
          auth.session_regenerate(req)
          auth.session_put("user_id", json.get(user, "id"))
          Ok(JBool(True))
        }
        True, Error(_) -> {
          auth.signin_failed(email, req)
          Error(#(401, "This email and password don't match"))
        }
      }
    },
  ))

  rpc.register(rpc.RpcSpec(
    name: "sign_out",
    params: [],
    attrs: rpc.empty_attrs(),
    source_file: "src/accounts.gleam",
    handler: fn(_args, _req) {
      auth.session_destroy()
      Ok(JBool(True))
    },
  ))
}

fn account(email: String, password: String) -> Result(JVal, Nil) {
  let found = db.first("SELECT id, password FROM users WHERE email = ?", [JStr(email)])
  case found {
    Ok(user) ->
      case crypto.verify_password(password, json.get_str(user, "password", "")) {
        True -> Ok(user)
        False -> Error(Nil)
      }
    Error(_) -> {
      // as slow as for an account that exists
      crypto.hash_password(password)
      Error(Nil)
    }
  }
}
```

Store `crypto.hash_password(password)`, never the password. `signin_allowed` is `False` after five wrong passwords for an account, or twenty
from one address, within a minute.

## Guards

```gleam
// ui/pages/account.lyngl
module shop/pages

/// @Server
/// @Auth
/// @RateLimit(10, 60)
pub fn rename_me(name: String) {
  return call("rename_me", name)
}

/// @Auth
pub fn Account() {
  let user = prop(call("me"))
  let name = state(user.name)
  return (
    <main>
      <input value={name} onInput={fn(e) { name = e.target.value }} />
      <button onClick={() => rename_me(name)}>Save</button>
      <button onClick={() => { sign_out(); navigate("/login", { reload: true }); }}>Sign out</button>
    </main>
  )
}
```

```gleam
// src/me.gleam
import gleam/string
import lyn/auth
import lyn/db
import lyn/json.{JBool}
import lyn/ssr

pub fn register() -> Nil {
  ssr.register_fn("me", fn(_args) { auth.user() })
  ssr.register_fn("rename_me", fn(args) {
    let assert [name] = args
    case string.trim(json.as_str(name)) {
      "" -> JBool(False)
      _ -> {
        let id = json.get(auth.user(), "id")
        let _ = db.execute("UPDATE users SET name = ? WHERE id = ?", [name, id])
        JBool(True)
      }
    }
  })
}
```

| Annotation, in lines above a page or a `@Server` function | Lets in |
| --- | --- |
| `@Auth` | Anyone who is signed in |
| `@Can("board")` | Whom the gate allows |
| `@Permission("orders.refund")` | Who has the permission |
| `@Middleware("active")` | Whom the middleware lets through |
| `@RateLimit(30, 60)` | 30 requests in 60 seconds, for each address |

- Several guards must all agree. A visitor who isn't signed in is sent to the sign-in page, or gets 401 from a function; others get 403.
- **Guard the functions too.** A page's guard doesn't cover the functions its buttons call.
- A guard on a layout, on a component that isn't a page, or with a name that nobody defined is an error of `lyngl check`.
- For endpoints and functions in Gleam: `rpc.RouteAttrs(..rpc.empty_attrs(), require_auth: True, permissions: ["orders.refund"])`.

## Gates

```gleam
// src/gates.gleam
import lyn/auth
import lyn/json

pub fn define() -> Nil {
  auth.define_gate("board", fn(user, _args) {
    json.get_str(user, "role", "") == "board"
  })
  // with a value: auth.can("owns", [order])
  auth.define_gate("owns", fn(user, args) {
    case args {
      [order] -> json.get(order, "user_id") == json.get(user, "id")
      _ -> False
    }
  })
}
```

Use `auth.can("owns", [order])` in Gleam and `can("board")` while rendering.

## Roles and permissions

```gleam
// src/roles.gleam
import lyn/json
import lyn/permissions

pub fn define() -> Nil {
  permissions.define_role("owner", ["*"])
  permissions.define_role("clerk", ["orders.*", "stock.view"])
  permissions.configure_role_resolver(fn(user) {
    [json.get_str(user, "role", "guest")]
  })
}
```

```gleam
// ui/pages/orders.lyngl
module shop/pages

/// @Server
/// @Permission("orders.refund")
pub fn refund(id: Int) {
  return call("refund", id)
}

/// @Permission("orders.view")
pub fn Orders() {
  let done = state(False)
  return (
    <main>
      <button permission="orders.refund" onClick={() => done = refund(7)}>Refund</button>
      {allowed("stock.view") ? <a href="/stock">Stock</a> : null}
      <p>{done ? "Refunded" : ""}</p>
    </main>
  )
}
```

```gleam
// src/refunds.gleam
import lyn/json.{JBool}
import lyn/ssr

pub fn register() -> Nil {
  ssr.register_fn("refund", fn(_args) { JBool(True) })
}
```

An element with `permission` that the visitor lacks isn't in the page. That is for tidiness: `@Permission` on the function is what protects.

## Middleware

```gleam
// src/middlewares.gleam
import gleam/int
import gleam/io
import lyn/app
import lyn/auth
import lyn/ffi
import lyn/http
import lyn/json
import lyn/middleware

pub fn register(app_id: String) -> Nil {
  // for pages and functions that name it: @Middleware("active")
  middleware.register_named("active", fn(req, next) {
    case json.get_str(auth.user(), "status", "") {
      "active" -> next(req)
      _ -> http.response_redirect("/pending", 302)
    }
  })

  // for every request
  app.use_middleware(app_id, fn(req, next) {
    let start = ffi.now_ms()
    let res = next(req)
    io.println(
      int.to_string(res.status)
      <> " "
      <> req.method
      <> " "
      <> req.path
      <> " "
      <> int.to_string(ffi.now_ms() - start)
      <> "ms",
    )
    res
  })
}
```

## Sessions

```gleam
// src/basket.gleam
import lyn/auth
import lyn/json.{JArr}

pub fn add(sku: json.JVal) -> Int {
  let items = [sku, ..json.as_list(auth.session_get("basket"))]
  auth.session_put("basket", JArr(items))
  case items {
    [_] -> 1
    _ -> 2
  }
}
```

The cookie holds a random id only; the data stays on the server. A session ends 12 hours after the last request (`LYN_SESSION_LIFETIME`, in
seconds). `session_regenerate` gives it a new id: call it when somebody signs in.

## Tokens

```gleam
// src/tokens.gleam
import gleam/result
import lyn/auth
import lyn/env
import lyn/json.{type JVal, JStr}

pub fn issue(user_id: String) -> Result(String, String) {
  use key <- result.try(env.key_for("api tokens"))
  auth.jwt_issue([#("sub", JStr(user_id))], key, 3600)
}

pub fn read(token: String) -> Result(JVal, String) {
  use key <- result.try(env.key_for("api tokens"))
  auth.jwt_verify(token, key)
}
```

`env.key_for` makes a key for one purpose from `APP_KEY`. `auth.jwt_issue_for("reset", …)` and `jwt_verify_for("reset", …)` make tokens that
are good for that purpose only. `auth.jwt_revoke(jti)` ends one early, by the `jti` of its claims.

Revoked tokens are kept with the sign-ins, in `LYN_SESSION_FILE`. When that file is damaged or can't be read, nobody knows which tokens were
revoked: the server says so when it starts, renames the file to `sessions.damaged-…`, and refuses every token that was made before. People sign
in again. A file of version 0.3.4 or older counts as damaged, once, when its server was killed instead of stopped (SIGTERM): nothing in it says
whether all revoked tokens are still there.

## OAuth

```gleam
// src/oauth.gleam
import lyn/app
import lyn/auth
import lyn/env
import lyn/http
import lyn/rpc

pub fn register(app_id: String) -> Nil {
  let open = rpc.empty_attrs()
  app.add_endpoint(app_id, "GET", "/auth/start", "oauth_start", open, [], fn(_req, _params) {
    let #(url, _state, _verifier) =
      auth.oauth_begin(
        env.get("OAUTH_CLIENT_ID", ""),
        "https://id.example.com/authorize",
        "https://shop.example.com/auth/back",
        "openid email",
      )
    http.Response(302, [#("Location", url)], <<>>)
  })
  app.add_endpoint(app_id, "GET", "/auth/back", "oauth_back", open, [], fn(req, _params) {
    case auth.oauth_verify_state(http.query_param(req, "state", "")) {
      Error(_) -> http.response_redirect("/login", 302)
      // exchange the code at the provider, with this verifier, then sign the user in
      Ok(_verifier) -> http.response_redirect("/account", 302)
    }
  })
}
```

Lyn makes and checks `state` and PKCE. Asking the provider for the token is up to your code.
