# Database

SQLite, through a small driver in C that is compiled the first time (`lyngl build` does it ahead).

```gleam
// src/store.gleam
import gleam/result
import lyn/db
import lyn/env
import lyn/ffi
import lyn/json.{type JVal, JInt, JStr}

pub fn open(project_dir: String) -> Nil {
  let dir = env.data_dir(project_dir)
  let _ = ffi.mkdir_p(dir)
  let assert Ok(_) = db.connect("sqlite:" <> dir <> "/shop.sqlite")
  Nil
}

pub fn cheap(limit: Int) -> Result(List(JVal), String) {
  db.query("SELECT id, name FROM teas WHERE price < ? ORDER BY name", [JInt(limit)])
}

pub fn add(name: String, price: Int) -> Result(Int, String) {
  db.insert_get_id("INSERT INTO teas (name, price) VALUES (?, ?)", [
    JStr(name),
    JInt(price),
  ])
}

pub fn rename(id: Int, name: String) -> Result(Int, String) {
  db.execute("UPDATE teas SET name = ? WHERE id = ?", [JStr(name), JInt(id)])
  |> result.map(fn(done) { done.0 })
}

pub fn count() -> Int {
  db.scalar_int("SELECT COUNT(*) FROM teas", [], 0)
}
```

Values always go through `?`. A text with a second statement is an error.

| Function | Gives |
| --- | --- |
| `db.query(sql, values)` | All rows, as objects |
| `db.first(sql, values)` | The first row; an error when there is none |
| `db.query_one(sql, values)` | The first row, or `JNull` |
| `db.execute(sql, values)` | `#(changed rows, last new id)` |
| `db.insert_get_id(sql, values)` | The new id |
| `db.scalar_int`, `scalar_float`, `scalar_str` | One value, or the last argument |

## Reading rows

```gleam
// src/tea.gleam
import gleam/list
import gleam/result
import lyn/db
import lyn/json

pub type Tea {
  Tea(id: Int, name: String)
}

pub fn all() -> List(Tea) {
  db.query("SELECT id, name FROM teas", [])
  |> result.unwrap([])
  |> list.map(fn(row) {
    Tea(json.get_int(row, "id", 0), json.get_str(row, "name", ""))
  })
}
```

## Without writing SQL

Table and column names are checked: only letters, digits and `_`.

```gleam
// src/lists.gleam
import lyn/db
import lyn/json.{JInt, JStr}

pub fn examples() {
  let _ = db.insert_row("teas", [#("name", JStr("Assam")), #("price", JInt(4))])
  let _ = db.update_rows("teas", [#("price", JInt(5))], [#("id", JInt(1))])
  let _ = db.delete_rows("teas", [#("id", JInt(2))])
  db.select_where("teas", ["id", "name"], [#("price", JInt(5))], "name DESC", 20)
}
```

## Transactions

```gleam
// src/transfer.gleam
import gleam/result
import lyn/batteries
import lyn/db
import lyn/json.{JInt, JNull}

pub fn move(from: Int, to: Int, cents: Int) -> Result(Nil, String) {
  use <- db.transaction
  use #(changed, _) <- result.try(
    db.execute(
      "UPDATE accounts SET cents = cents - ? WHERE id = ? AND cents >= ?",
      [JInt(cents), JInt(from), JInt(cents)],
    ),
  )
  case changed {
    0 -> Error("There isn't enough in the account")
    _ -> {
      db.after_commit(fn() {
        let _ = batteries.live_publish("accounts", "moved", JNull)
        Nil
      })
      db.execute("UPDATE accounts SET cents = cents + ? WHERE id = ?", [
        JInt(cents),
        JInt(to),
      ])
      |> result.replace(Nil)
    }
  }
}
```

An `Error` or a crash undoes everything. A transaction inside another is a savepoint. `after_commit` runs when the outermost one is written.

## Migrations

```sql
-- database/migrations/2026_12_19_104500_create_teas.sql
CREATE TABLE teas (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, price INTEGER NOT NULL);
CREATE INDEX teas_price ON teas (price);
-- down
DROP TABLE teas;
```

```bash
lyngl make:migration create_teas
lyngl migrate
lyngl migrate:rollback
lyngl migrate:status
```

Files run in the order of their names, each once and in a transaction. When one fails, it is undone, those before it stay, and the ones after it
wait for the next `lyngl migrate`.

## Models

```gleam
// src/models/member.gleam
import lyn/db
import lyn/json.{type JVal}

pub fn model() -> db.ModelSpec {
  db.ModelSpec(table: "members", primary_key: "id", fillable: ["name", "email"])
}

/// What a form sends, whatever is in it: only name and email are written.
pub fn sign_up(form: JVal) -> Result(JVal, String) {
  db.model_create(model(), json.get_pairs(form))
}
```

`model_find(model(), 7)`, `model_update(model(), 7, values)` and `model_delete(model(), 7)` work on one row.

## Good to know

- A transaction has a connection of its own. Others can read meanwhile (WAL mode), and a second writer waits up to 5 seconds.
- Another file in the database's place while the server runs (a backup that was put back with `mv`) is read from the next statement on,
  without a restart. A transaction that is open then ends on the old file first. The same after a damaged file is good again.
- `PRAGMA foreign_keys` is on, if you declare `REFERENCES`.
