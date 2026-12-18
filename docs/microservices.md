# Microservices

Requests between two of your services can be signed, so that each knows who asks and nobody changes or repeats them.

```bash
lyngl service:keygen
# {"algorithm":"Ed25519","public_key":"…","private_key":"…"}
```

The service that asks:

```gleam
// src/billing_client.gleam
import gleam/result
import lyn/batteries
import lyn/env

pub fn configure() -> Nil {
  batteries.mesh_configure_ed25519("shop", env.get("SERVICE_PRIVATE_KEY", ""), "")
}

/// Headers for POST /internal/charge with this body. Send them with your HTTP client.
pub fn signed(body: String) -> Result(List(#(String, String)), String) {
  batteries.mesh_sign_request("shop", "POST", "/internal/charge", body, "ed25519", 0)
  |> result.map_error(fn(e) { "Not signed: " <> e })
}
```

The service that answers:

```gleam
// src/billing_server.gleam
import lyn/app
import lyn/batteries
import lyn/env
import lyn/http
import lyn/json.{JBool, JObj}
import lyn/rpc

pub fn register(app_id: String) -> Nil {
  batteries.mesh_configure_ed25519("shop", "", env.get("SHOP_PUBLIC_KEY", ""))
  app.add_endpoint(
    app_id,
    "POST",
    "/internal/charge",
    "charge",
    rpc.empty_attrs(),
    [],
    fn(req, _params) {
      let who =
        batteries.mesh_verify_request(req.headers, req.method, req.path, http.body_text(req))
      case who {
        Ok("shop") -> http.response_json(JObj([#("ok", JBool(True))]), 200)
        _ -> http.response_text("Forbidden", 403)
      }
    },
  )
}
```

- A signature covers the service's name, the method, the path, the time and the body. It holds for a minute, and once.
- With one secret for both sides: `batteries.mesh_configure_hmac(secret)` and `"hmac"` instead of `"ed25519"`. Each side can then sign as
  the other.

## Planning a split

`/// @Service("billing")` on server functions says where they belong. It changes nothing while running; `lyngl split:plan` lists them:

```text
=== ServiceMesh Split Plan ===
  [monolith] quote_delivery
  [billing] charge, refund
```
