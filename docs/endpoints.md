# JSON Endpoints and Validation

Pages and their handlers need no endpoints: they use [server functions](components.md#server-functions). Endpoints are for other programs,
downloads and uploads. They are Gleam code, added in `boot`:

```gleam
// src/shop_app.gleam
import lyn/app
import lyn/db
import lyn/http
import lyn/json.{JInt, JObj, JStr}
import lyn/rpc
import lyn/validation

pub fn boot(app_id: String, _project_dir: String) -> Nil {
  let open = rpc.empty_attrs()
  let staff =
    rpc.RouteAttrs(..open, permissions: ["orders.add"], rate_limit: Ok(#(30, 60)))

  app.add_endpoint(
    app_id,
    "GET",
    "/api/orders/{id}",
    "show_order",
    open,
    [#("id", "int")],
    fn(_req, params) {
      let assert [#("id", id)] = params
      case db.first("SELECT id, name FROM orders WHERE id = ?", [id]) {
        Ok(row) -> http.response_json(row, 200)
        Error(_) -> problem(404, "There is no such order")
      }
    },
  )

  app.add_endpoint(app_id, "POST", "/api/orders", "add_order", staff, [], add)
}

fn add(req: http.Request, _params) -> http.Response {
  let body = case json.parse(http.body_text(req)) {
    Ok(v) -> v
    Error(_) -> JObj([])
  }
  let rules = [#("name", "required|min:2|max:80"), #("count", "required|int|min:1")]
  case validation.validate(body, rules) {
    Error([#(_field, message), ..]) -> problem(422, message)
    _ -> {
      let name = json.get(body, "name")
      case db.insert_get_id("INSERT INTO orders (name) VALUES (?)", [name]) {
        Ok(id) -> http.response_json(JObj([#("id", JInt(id))]), 201)
        Error(_) -> problem(500, "Please try again")
      }
    }
  }
}

fn problem(status: Int, message: String) -> http.Response {
  http.response_json(JObj([#("error", JStr(message))]), status)
}
```

```bash
curl localhost:8080/api/orders/7
curl -d '{"name": "Sencha", "count": 2}' localhost:8080/api/orders
```

The fourth argument is a name for lists and logs, the sixth gives types to the parameters in the path: `/api/orders/x` is a 404.

## The request

| | |
| --- | --- |
| `http.query_param(req, "page", "1")` | `?page=2` |
| `http.body_text(req)`, `json.parse(…)` | The body |
| `req.fields`, `req.files` | A posted form and its files: [Uploads](uploads-and-storage.md) |
| `http.header(req, "x-trace", "")` | A header, or the last argument |
| `http.cookie(req, "theme", "light")` | A cookie |
| `req.remote_addr` | The visitor's address, through trusted proxies |
| `auth.user()` | Who is signed in: [Auth](auth-and-middleware.md) |

## The response

```gleam
// src/answers.gleam
import lyn/batteries
import lyn/http
import lyn/json.{JBool, JObj}

pub fn examples() -> List(http.Response) {
  [
    http.response_json(JObj([#("ok", JBool(True))]), 200),
    http.response_text("Hello", 200),
    http.response_redirect("/login", 302),
    http.response_text("a,b\r\n", 200)
      |> http.set_header("Content-Type", "text/csv; charset=utf-8"),
    // a file from a visitor: a picture is shown, all else is a download
    batteries.download(<<"%PDF-1.7":utf8>>, "bill.pdf"),
  ]
}
```

`http.response_html` sends markup as it is. Escape what comes from visitors with `html.escape`, or better, make it a page.

## Validation rules

Rules are joined with `|`. A rule that doesn't exist stops the program.

| Rule | |
| --- | --- |
| `required` | Not missing and not blank. The other rules accept an empty field |
| `email`, `url` | |
| `int`, `numeric` | A number, also as text: `"12"` |
| `min:2`, `max:80` | Characters; for numbers and with `int` or `numeric`, the value |
| `in:small,large` | One of these |

`validation.validate` gives `Error([#("name", "name is required"), …])`.

## Posts from other sites

A browser tells where a request comes from, and the server refuses changes (POST, PUT, PATCH, DELETE) that another site started, with 403.
Programs such as curl send no origin and get through, so protect what matters with a sign-in or a token. To let pages of another address of
yours in, name it: `LYN_ALLOWED_ORIGINS=https://admin.example.com`.

## CORS

```gleam
// src/cors.gleam
import lyn/app
import lyn/middleware

pub fn allow(app_id: String) -> Nil {
  let assert Ok(cors) =
    middleware.cors_middleware(middleware.CorsConfig(
      allowed_origins: ["https://partner.example"],
      allowed_methods: ["GET"],
      allowed_headers: ["content-type"],
      allow_credentials: False,
      max_age: 600,
    ))
  app.use_middleware(app_id, cors)
}
```
