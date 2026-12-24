# Admin Console

A page at `/_lyn/admin` that lists the app's admin functions and endpoints, each with a form, a table, numbers, a chart, a log or a CSV
import made from its parameters, in tabs. It has an Access Control tab for roles, groups and permissions, and a Docs tab with more of
what is here. It is the same page, with the same API, in every Lyn port.

A function in a `.lyngl` file is in the console with `/// @Admin`:

```gleam
// ui/admin/orders.lyngl
module shop/admin

/// The last hundred, newest first
/// @Admin(title: "All orders", group: "Orders", type: "table", order: 1,
///   columns: ["id", "name", "total"])
/// @Permission("orders.view")
pub fn admin_orders(search: String = "") {
  return { items: call("orders_find", search) }
}

/// Gives the money back
/// @Admin(title: "Refund", group: "Orders", type: "form", danger: true, confirm: "Give the money back?")
/// @Permission("orders.refund")
pub fn refund_order(id: Int, reason: String = "") {
  return { ok: call("orders_refund", id, reason), id: id }
}
```

Without `@Server`, a function runs from the console only: `/_lyn/rpc` answers 404 for it. The first `///` line is its description. Its
parameters are the form's fields, with their types and defaults.

What it asks for with `call` is Gleam, and so are handlers of their own and endpoints:

```gleam
// src/console.gleam
import gleam/option.{Some}
import gleam/result
import lyn/admin
import lyn/admin_item.{Field, Options}
import lyn/app
import lyn/db
import lyn/json.{JArr, JBool, JInt, JObj}
import lyn/permissions
import lyn/ssr

pub fn register(app_id: String) -> Nil {
  app.enable_admin(app_id, "Shop console")
  permissions.define_role("admin", ["*"])
  admin.group("Orders", "table", 1, "What was bought")

  ssr.register_fn("orders_find", fn(args) {
    "SELECT id, name, total FROM orders WHERE name LIKE '%' || ? || '%' ORDER BY id DESC LIMIT 100"
    |> db.query(args)
    |> result.map(JArr)
    |> result.unwrap(JArr([]))
  })
  ssr.register_fn("orders_refund", fn(args) {
    let changed = db.execute("UPDATE orders SET refunded = 1, reason = ?2 WHERE id = ?1", args)
    JBool(result.is_ok(changed))
  })

  // A handler without a .lyngl file: it gets the fields as an object, checked against their types
  admin.add(
    "remove-old-orders",
    Options(
      ..admin_item.options,
      title: "Remove old orders",
      group: "Orders",
      panel_type: "action",
      danger: True,
      confirm: "Remove them now?",
      ability: "orders.remove",
      fields: [
        #("days", Field(..admin_item.field, value_type: "int", required: Some(True), min: JInt(30))),
      ],
    ),
    fn(args, _req) {
      let days = json.get(args, "days")
      use #(removed, _) <- result.map(
        db.execute("DELETE FROM orders WHERE created_at < unixepoch() - ? * 86400", [days]),
      )
      JObj([#("removed", JInt(removed))])
    },
  )

  // An endpoint of the app, with its form
  admin.endpoint(
    "GET",
    "/api/reports/{month}",
    Options(..admin_item.options, title: "Report", group: "Orders", panel_type: "detail"),
  )
}
```

`admin.function` does the same as `admin.endpoint` for a server function that is registered in Gleam. `admin.register` with an
`AdminPanel` from before still works.

## What the console lists

- Functions with `/// @Admin`, `@Admin("Title")` or `@Admin(…)`. Keys: `title`, `group`, `description`, `type` (`table stats chart log
  detail form import action custom`), `icon`, `order`, `group_order`, `ability`, `fields`, `columns`, `confirm`, `danger`, `auto_load`,
  `submit_label`, `hidden`. The values are constants.
- What `admin.add`, `admin.endpoint`, `admin.function` and `admin.register` name.
- By convention: endpoints under `/api/admin/` or `/admin/`, and functions named `admin_*`. `auto_discover: False` turns that off;
  `include_all: True` lists every endpoint and server function.

An item's `ability` (or the function's `@Permission`) hides it from those without that permission, and is asked for again when it runs. So
are the function's own `@Auth`, `@Can`, `@Permission`, `@RateLimit` and `@Middleware`.

## Who gets in

`lyngl dev` turns the console on. **In production it is off** until the app calls `app.enable_admin` or `app.configure_admin`, or
`LYN_ADMIN_PASSWORD` is set, and then it is never open to everyone.

| Set up | Who gets in |
| --- | --- |
| Nothing (development) | This computer only, at `localhost`, `*.localhost`, an IP address or a name in `LYN_ADMIN_HOSTS`; with a `users` table after signing in |
| Nothing (production) | Signed-in users with the role `admin` or the permission `admin.access` |
| `ability: "…"` | Signed-in users with that permission |
| `guard: Some(fn(req) { … })` | Requests for which it gives `True`. It decides alone |
| `LYN_ADMIN_PASSWORD` (10 characters or more) or `LYN_ADMIN_PASSWORD_HASH` (from `crypto.hash_password`) | Who signs in with it as `LYN_ADMIN_EMAIL` or `LYN_ADMIN_USER` (`admin` without them) |
| `authenticate: Some(fn(login, password, req) { … })` | Whom it accepts |
| A `users` table with `password_hash` | Accounts whose `role` is `admin`, `super`, `superadmin`, `super_admin` or `owner`, or with `admin.access` |

```gleam
// src/console_rules.gleam
import lyn/admin.{AdminConfig}
import lyn/app
import lyn/auth
import lyn/json.{JStr}

pub fn configure(app_id: String) -> Nil {
  app.configure_admin(
    app_id,
    AdminConfig(..admin.default_config(), title: "Shop", ability: "console.open"),
  )

  // Accounts that aren't in a `users` table
  admin.use_accounts(admin.Accounts(
    // checked as on your sign-in page
    attempt: fn(_login, _password) { Error(Nil) },
    // offered as buttons while developing, on this computer only
    admins: fn() { [] },
    sign_in: fn(user) { auth.session_put("user_id", JStr(json.get_str(user, "id", ""))) },
  ))
}
```

Other fields of `AdminConfig`: `prefix`, `studio_url`, `built_in_login` (`False` sends people to the app's own sign-in page),
`require_login`, `allowed_hosts`.

The account of `LYN_ADMIN_PASSWORD` may use every item and is nobody on the app's own pages:

```bash
LYN_ADMIN_USER=boss LYN_ADMIN_PASSWORD='at least ten characters' lyngl serve shop
```

There is no default password. Too many tries get `429` with `Retry-After`. Another password, another role or a deleted account ends its
sessions.

### Quick sign-in, and tunnels

While developing, the sign-in page offers the administrators of the `users` table (or of `admins`) as buttons that ask for no password.
They are only for you, at this computer:

- The address bar says `localhost`, a name that ends in `.localhost`, `127.0.0.1` or `[::1]`. A name in `LYN_ADMIN_HOSTS` isn't enough: it
  may be a tunnel's.
- Visitors of a tunnel or proxy that says whom it connects for don't get them. Some say nothing, and nobody can tell their visitors from
  you: [Tunnels and proxies](studio.md#tunnels-and-proxies). In an app without a password or another rule, the same goes for the whole
  console.
- With `LYN_ADMIN_PASSWORD`, `ability`, `guard` or `authenticate` set they are gone.
- Such a session works from this computer only. It ends when one of those is set, and when the account is deleted, isn't an administrator
  any more or gets another password.

**To show somebody the console through a tunnel, set `LYN_ADMIN_PASSWORD` and put the tunnel's name into `LYN_ADMIN_HOSTS`.** In
development a password doesn't switch the check of the host name off: a page on another site could reach the console through DNS
rebinding.

### When the database can't be read

Whether somebody has to sign in, and who is an administrator, can be written in the database. So while it can't be read, nobody comes in:
the console answers 403 with a page that says so, and 503 from its API; the log has the reason. With `LYN_ADMIN_PASSWORD`,
`authenticate`, a `guard`, or (in development, without an `ability`) `require_login: Some(False)`, which don't need the accounts, the
console opens. The overview counts no roles then, and Access Control answers 500 with the error, without passwords, to a browser on this
computer.

Roles made in the console give no permission while the database can't be read; the log says so once a minute. So a `guard` that asks for
such a permission, or reads the database itself, lets nobody in either, and items whose `ability` only they give are left out. A `guard`
that stops with an error counts as a no, and the log has the error. Who was signed in still is when the database is back.

Every call to the console's API needs the header `X-Lyn-Admin: 1`, and is refused when the browser says another site sent it. Every answer
is `no-store` and can't be framed.

## Access Control

Administrators, and holders of `admin.rbac`, manage permissions, roles and groups there; who isn't an administrator may only give what they
hold. The tables (`lyn_roles`, `lyn_user_groups` and others) are made in the app's database on first use. The permissions listed are those
that the app asks for (`@Permission`, an item's `ability`, `permission="…"` in markup), those of its roles, and your own.

A role given to a user, or to a group the user is in, counts in every permission check of the app (`permissions.allowed`, `@Permission`),
next to the roles defined in code with `permissions.define_role`. "Inspect" shows what a user holds, and from where. A
role or group that is deleted gives nobody anything, also when another one gets its number later.
