# Admin Console

A page at `/_lyn/admin` with tables, numbers, charts, forms and buttons that you describe in Gleam.

```gleam
// src/console.gleam
import gleam/result
import lyn/admin
import lyn/app
import lyn/auth
import lyn/db
import lyn/json.{JArr, JObj, JStr}
import lyn/permissions

pub fn register(app_id: String) -> Nil {
  app.enable_admin(app_id, "Shop console")
  permissions.define_role("admin", ["*"])

  admin.group("Orders", "📦", 1, "What was bought")

  admin.register(admin.AdminPanel(
    id: "orders",
    group: "Orders",
    panel_type: "table",
    title: "All orders",
    description: "The last hundred",
    order: 1,
    columns: ["id", "name", "total"],
    permission: "orders.view",
    danger: False,
    confirm: "",
    handler: fn(_args, _req) {
      db.query("SELECT id, name, total FROM orders ORDER BY id DESC LIMIT 100", [])
      |> result.map(fn(rows) { JObj([#("rows", JArr(rows))]) })
    },
  ))

  admin.register(admin.AdminPanel(
    id: "refund",
    group: "Orders",
    panel_type: "form",
    title: "Refund",
    description: "",
    order: 2,
    columns: ["id"],
    permission: "orders.refund",
    danger: True,
    confirm: "Give the money back?",
    handler: fn(args, _req) {
      case db.execute("UPDATE orders SET refunded = 1 WHERE id = ?", [json.get(args, "id")]) {
        Ok(#(1, _)) -> Ok(JObj([#("message", JStr("Refunded"))]))
        _ -> Error("There is no such order")
      }
    },
  ))

  admin.use_accounts(admin.Accounts(
    // email and password, checked as on your sign-in page
    attempt: fn(_email, _password) { Error(Nil) },
    // offered as buttons while developing, on this computer only
    admins: fn() {
      db.query("SELECT id, name, role FROM users WHERE role = 'admin'", [])
      |> result.unwrap([])
    },
    sign_in: fn(user) { auth.session_put("user_id", json.get(user, "id")) },
  ))
}
```

| `panel_type` | The handler gives |
| --- | --- |
| `table` | `{"rows": [{…}]}`, shown with `columns` |
| `metrics`, `stats` | `{"Orders": 12, "Open": 3}` |
| `chart` | `{"series": [{"label": "May", "value": 120}]}` |
| `form` | Gets the fields named in `columns` |
| `action` | A button; asks `confirm` first |
| `import` | Gets `{"csv": "…"}`: `validation.csv_parse` |

## Who gets in

- The console has a sign-in of its own, in development too. It takes accounts with the role `admin` or the permission `admin.access`.
- Each panel asks for its `permission` again, for showing and for running.
- An account for the console alone, also for an app without users:

```bash
LYN_ADMIN_USER=boss LYN_ADMIN_PASSWORD='at least ten characters' lyngl serve shop
```

  This turns the console on. The account may use every panel and is nobody on the app's own pages. Another name or password ends its sessions.
- Without `use_accounts` and without `LYN_ADMIN_PASSWORD`, nobody can sign in in production.
- Requests from other sites are refused.

While developing, the sign-in page offers the accounts of `admins` as buttons that ask for no password. They are only for you, at this
computer:

- The address bar says `localhost`, a name that ends in `.localhost`, `127.0.0.1` or `[::1]`. A name in `LYN_ALLOWED_HOSTS` isn't enough.
- Visitors of a tunnel or proxy that says whom it connects for don't get them. Some say nothing, and nobody can tell their visitors from
  you: [Tunnels and proxies](studio.md#tunnels-and-proxies).
- With `LYN_ADMIN_PASSWORD` set they are gone.
- Such a sign-in works from this computer only, and ends when you set a password.

To show somebody the console through a tunnel, set `LYN_ADMIN_PASSWORD`.

`lyngl dev --admin` turns it on without `app.enable_admin`.
