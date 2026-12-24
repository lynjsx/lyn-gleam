# Live Updates

```gleam
// ui/pages/board.lyngl
module board/pages

pub fn Board() {
  let notes = live("notes", call("notes_list"), "notes_list")
  return <ul>{notes.map(n => <li key={n.id}>{n.body}</li>)}</ul>
}
```

`live(channel, first value, server function, arguments)`: when something is published on the channel, the page calls the function again and
shows its answer.

```gleam
// src/notes.gleam
import gleam/result
import lyn/batteries
import lyn/db
import lyn/json.{JArr, JNull, JStr}
import lyn/rpc
import lyn/ssr

pub fn register() -> Nil {
  batteries.live_channel("notes", fn(user, _params) { user != JNull })

  ssr.register_fn("notes_list", fn(_args) { all() })
  rpc.register(rpc.RpcSpec(
    name: "notes_list",
    params: [],
    attrs: rpc.RouteAttrs(..rpc.empty_attrs(), require_auth: True),
    source_file: "src/notes.gleam",
    handler: fn(_args, _req) { Ok(all()) },
  ))
}

fn all() {
  db.query("SELECT id, body FROM notes ORDER BY id DESC LIMIT 50", [])
  |> result.unwrap([])
  |> JArr
}

pub fn add(body: String) -> Nil {
  let _ = db.execute("INSERT INTO notes (body) VALUES (?)", [JStr(body)])
  let _ = batteries.live_publish("notes", "added", JNull)
  Nil
}
```

## Who may listen

A channel is closed until `live_channel` opens it. The function gets the user (`JNull` for a visitor) and the parts of the name:

```gleam
// src/rooms.gleam
import gleam/list
import lyn/batteries
import lyn/db
import lyn/json.{JStr}

pub fn register() -> Nil {
  batteries.live_channel("room:{id}", fn(user, params) {
    let room = list.key_find(params, "id")
    case room {
      Ok(id) ->
        db.scalar_int(
          "SELECT COUNT(*) FROM members WHERE room_id = ? AND user_id = ?",
          [JStr(id), json.get(user, "id")],
          0,
        )
        == 1
      Error(_) -> False
    }
  })
}
```

```gleam
// ui/pages/room.lyngl
module board/pages

/// @Server
/// @Auth
pub fn room_messages(id: Int) {
  return call("room_messages", id)
}

/// @Auth
/// @Route("/rooms/{id}")
pub fn Room(id: Int) {
  let messages = live("room:" + id, call("room_messages", id), "room_messages", [id])
  return <ol>{messages.map(m => <li key={m.id}>{m.text}</li>)}</ol>
}
```

```gleam
// src/messages.gleam
import gleam/result
import lyn/db
import lyn/json.{JArr}
import lyn/ssr

pub fn register() -> Nil {
  ssr.register_fn("room_messages", fn(args) {
    db.query("SELECT id, text FROM messages WHERE room_id = ? ORDER BY id", args)
    |> result.unwrap([])
    |> JArr
  })
}
```

The function that fetches the data asks for itself who may read it: give it a guard too.

## Good to know

- `live(["tasks", "columns"], …)` listens to several channels.
- Pages ask the server for news: every 1.5 seconds while things change, and down to every 10 seconds when they don't. There is no open
  connection.
- A page never misses a change: also not one that comes while its first value is being read, or while the server starts again.
- With a database, events are stored there, so `lyngl queue:work` in another process can publish too. Events older than a day are removed.
- Publish after the change is written: `db.after_commit` inside a transaction.
