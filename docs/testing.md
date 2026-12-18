# Testing

`lyn/testing` asks the app without a server or a port. Cookies are kept, as in a browser.

```gleam
// test/shop_test.gleam
import gleam/string
import lyn/app
import lyn/json.{JInt, JStr}
import lyn/testing

fn client() -> testing.TestClient {
  let id = app.create(".")
  let assert Ok(_) = app.boot(id)
  testing.client(id)
}

pub fn the_page_is_there_test() {
  let res = testing.get(client(), "/")
  let assert 200 = res.status
  let assert True = string.contains(testing.body_str(res), "<h1>Shop</h1>")
}

pub fn a_server_function_answers_test() {
  let c = client()
  let assert JStr("Free delivery in 2 days") =
    testing.rpc_result(c, "quote_delivery", [JInt(5)])
  // text isn't a number
  let assert 400 = testing.rpc(c, "quote_delivery", [JStr("5")]).status
}

pub fn strangers_stay_out_test() {
  let c = client()
  let assert 302 = testing.get(c, "/account").status
  let assert 401 = testing.rpc(c, "rename_me", [JStr("x")]).status
}
```

| | |
| --- | --- |
| `get(c, path)`, `delete(c, path)`, `post_json(c, path, value)` | A response: `body_str`, `body_json`, `.status` |
| `request(c, method, path, headers, body)` | Anything else |
| `upload(c, path, field, name, type, bytes, fields)` | A file |
| `rpc(c, name, args)`, `rpc_result(c, name, args)` | A server function |
| `with_remote_addr(c, "203.0.113.9")`, `with_scheme(c, "https")` | Another visitor, HTTPS |

Use a database for tests: `LYN_DATA_DIR=build/test-data gleam test`.

## The browser code

`testing.browser_eval` runs the page's JavaScript in Node.js, with an imitation of the document:

```gleam
// test/quote_test.gleam
import lyn/json.{JStr}
import lyn/testing

pub fn the_answer_replaces_the_form(c: testing.TestClient) {
  let page = testing.get(c, "/")
  let assert Ok(found) =
    testing.browser_eval(
      [#("http://localhost/", page)],
      "http://localhost/",
      [#("quote_delivery", JStr("Free delivery"))],
      "const ask = [...document.querySelectorAll('button')].find(b => b.textContent === 'Ask');
       ask.click();
       await settle();
       return document.body.textContent;",
    )
  let assert [] = json.get_arr(found, "errors")
  json.get_str(found, "result", "")
}
```

The list in the middle holds the answers of server functions. For layout, scrolling and real events use a browser.
