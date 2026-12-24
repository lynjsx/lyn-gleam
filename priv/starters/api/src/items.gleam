//// The endpoints of the table items. Everybody may call them: give them
//// `require_auth: True` or permissions before anything private is in the table.

import lyn/app
import lyn/db
import lyn/http.{type Request, type Response}
import lyn/json.{type JVal, JArr, JInt, JObj, JStr}
import lyn/rpc
import lyn/validation

pub fn register(app_id: String) -> Nil {
  let open = rpc.RouteAttrs(..rpc.empty_attrs(), rate_limit: Ok(#(60, 60)))
  app.add_endpoint(app_id, "GET", "/api/items", "list_items", open, [], all)
  app.add_endpoint(app_id, "POST", "/api/items", "add_item", open, [], add)
  let number = [#("id", "int")]
  app.add_endpoint(
    app_id,
    "GET",
    "/api/items/{id}",
    "one_item",
    open,
    number,
    one,
  )
}

fn all(_req: Request, _params) -> Response {
  case
    db.query(
      "SELECT id, name, created_at FROM items ORDER BY id DESC LIMIT 100",
      [],
    )
  {
    Ok(rows) -> http.response_json(JArr(rows), 200)
    Error(_) -> problem(500, "Please try again")
  }
}

fn one(_req: Request, params: List(#(String, JVal))) -> Response {
  let assert [#("id", id)] = params
  case db.first("SELECT id, name, created_at FROM items WHERE id = ?", [id]) {
    Ok(row) -> http.response_json(row, 200)
    Error(_) -> problem(404, "No such item")
  }
}

fn add(req: Request, _params) -> Response {
  let body = case json.parse(http.body_text(req)) {
    Ok(v) -> v
    Error(_) -> JObj([])
  }
  case
    validation.validate(body, [#("name", "required|max:200")]),
    json.get(body, "name")
  {
    Error([#(_field, message), ..]), _ -> problem(422, message)
    _, JStr(name) ->
      case
        db.insert_get_id("INSERT INTO items (name) VALUES (?)", [JStr(name)])
      {
        Ok(id) ->
          http.response_json(
            JObj([#("id", JInt(id)), #("name", JStr(name))]),
            201,
          )
        Error(_) -> problem(500, "Please try again")
      }
    _, _ -> problem(422, "name is a text")
  }
}

fn problem(status: Int, message: String) -> Response {
  http.response_json(JObj([#("error", JStr(message))]), status)
}
