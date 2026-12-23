//// What Studio's and the Admin Console's pages show that differs between the ports of
//// Lyn: the framework's name, its language, the sections it has, and texts and samples in
//// Gleam. The pages themselves (priv/ui) are the same files in every port.
////
//// The texts are HTML written here, never anybody's data: the pages put them in as they
//// are.

import gleam/list
import gleam/result
import lyn/batteries
import lyn/dev_json
import lyn/env
import lyn/ffi
import lyn/json.{type JVal, JArr, JObj, JStr}

/// Where Studio's Online Explorer looks for components first.
pub const components_repo = "lynjsx/gleam-components"

/// Studio's sections. (This port has one database connection, no workflows and no traces.)
pub fn studio_features() -> List(String) {
  let all = [
    "overview.summary", "overview.env", "overview.cache", "routes.pages",
    "routes.endpoints", "routes.rpc", "routes.services", "routes.playground",
    "graph", "auth.impersonation", "auth.matrix", "auth.global", "auth.builtin",
    "db.tables", "db.sql", "db.migrations", "db.queue", "activity.live",
    "activity.schedules", "activity.mail", "ui.catalog", "ui.remote", "ui.crud",
    "ui.export", "ui.install", "profiler", "diagnostics", "diagnostics.files",
  ]
  // No mail is kept in production: a second copy of sign-in links is something to steal
  case env.is_production() {
    True -> list.filter(all, fn(f) { f != "activity.mail" })
    False -> all
  }
}

pub const admin_features = [
  "groups", "login", "devLogin", "rbac", "rbac.inspect", "docs", "csv.import",
  "csv.export",
]

pub fn framework(extension: String) -> JVal {
  JObj([
    #("name", JStr("Lyn Gleam")),
    #("id", JStr("lyn-gleam")),
    #("lang", JStr("gleam")),
    #("version", JStr(batteries.version)),
    #("fileExt", JStr("." <> extension)),
    #("runtime", JStr("Erlang/OTP")),
    #("runtimeVersion", JStr(ffi.otp_release())),
    #("componentsRepo", JStr(components_repo)),
    #(
      "keywords",
      dev_json.strings([
        "lyngl", "lgleam", "gleam", "pub", "fn", "let", "case", "use", "import",
        "module", "type", "const", "assert", "panic", "todo", "as", "Ok",
        "Error", "Nil", "True", "False",
      ]),
    ),
  ])
}

fn texts(pairs: List(#(String, String))) -> JVal {
  JObj(list.map(pairs, fn(p) { #(p.0, JStr(p.1)) }))
}

/// The code in these texts, without its markup, is compiled by test/samples_test.
pub fn studio_text() -> JVal {
  texts([
    #(
      "envEmpty",
      "No variables were loaded from the project's <code>.env</code> file",
    ),
    #(
      "cacheEmpty",
      "Nothing is cached. Keep a slow result with <code>batteries.cache_put(\"menu\", menu, 60, [])</code>.",
    ),
    #(
      "servicesEmpty",
      "No remote microservices registered. Call <code>service.register(\"billing\", \"https://billing.internal/_lyn/rpc\", [\"billing_\"])</code> in <code>src/boot.gleam</code>.",
    ),
    #("rpcPlaceholder", "Server function name (e.g. save_task)"),
    #(
      "middlewareEmpty",
      "No global middlewares. Add one with <code>app.use_middleware(app_id, middleware)</code> in <code>src/boot.gleam</code>.",
    ),
    #(
      "accountsEmpty",
      "No accounts discovered. Connect a database with a <code>users</code> table, or call <code>auth.use_accounts(fn(limit) { ... })</code> in <code>src/boot.gleam</code>.",
    ),
    #(
      "dbNotConnected",
      "No database connected. Set <code>\"database\": \"database/app.sqlite\"</code> in lyn.json, or call <code>db.connect(\"sqlite:database/app.sqlite\")</code> in <code>src/boot.gleam</code>.",
    ),
    #(
      "queueEmpty",
      "No active or delayed jobs in queue. Dispatch jobs with <code>batteries.queue_dispatch(\"job_name\", payload, \"default\", 0, \"\")</code>.",
    ),
    #(
      "queueProgressEmpty",
      "No tracked progress yet. Call <code>batteries.queue_report_progress(job_id, 50, \"Half way\", \"running\", JNull)</code> inside a job handler.",
    ),
    #(
      "liveEmpty",
      "No channels. Pages may follow one after <code>batteries.live_channel(\"orders\", fn(user, _) { user != JNull })</code> in <code>src/boot.gleam</code>.",
    ),
    #(
      "liveEventsEmpty",
      "No events yet. The app sends one with <code>batteries.live_publish(\"orders\", \"update\", JObj([#(\"id\", JInt(1))]))</code>.",
    ),
    #(
      "schedulesEmpty",
      "No scheduled tasks. Add one with <code>batteries.schedule_call(\"clean-up\", \"0 3 * * *\", \"Deletes old drafts\", fn() { Nil })</code> in <code>src/boot.gleam</code>.",
    ),
    #(
      "schedulesNote",
      "Due tasks run while <code>lyngl schedule:work</code> runs, or when cron calls <code>lyngl schedule:run</code> every minute: one after the other, by this computer's clock. The dev server doesn't start them. No lock keeps the scheduler from starting a task that is still running; Run now has one of its own, and starts the app in a process of its own.",
    ),
    #(
      "mailEmpty",
      "No mail yet. Mail sent with <code>batteries.mail_send(\"ann@example.com\", \"Hello\", \"Hi Ann\")</code> shows here; queued mail does once <code>lyngl queue:work</code> has sent it.",
    ),
    #("crudAuthLabel", "Protect with <code>@Auth</code>"),
    #(
      "bundlePlaceholder",
      "{\"schema\":\"lyn-ui/v1\",\"name\":\"MyCard\",\"source\":\"pub fn MyCard() { return <p>Hi</p> }\"}",
    ),
  ])
}

pub fn admin_text() -> JVal {
  texts([
    #(
      "emptyTitle",
      "Quickstart — Mark Endpoints &amp; Functions with @Admin(...)",
    ),
    #(
      "emptyIntro",
      "No admin endpoints or functions were discovered yet. Write <code>/// @Admin(...)</code> above a function in a <code>.lyngl</code> file, give an endpoint to <code>admin.endpoint(...)</code>, or put it under <code>/api/admin/*</code>:",
    ),
    #("emptyCode", empty_code),
    #("discoveryAttribute", "@Admin(...)"),
    #("discoveryRegistered", "admin.add(...)"),
    #("groupSnippet", group_snippet),
    #("permissionAttr", "@Permission(...)"),
    #(
      "rbacDbWarn",
      "<strong>Database not connected:</strong> Permission Objects found in <code>.lyngl</code> files are shown read-only. Set <code>\"database\"</code> in lyn.json, or call <code>db.connect(...)</code>, to create Roles and User Groups.",
    ),
    #(
      "rbacNoPermissions",
      "No permission objects match. Add <code>&lt;div permission=\"key\"&gt;</code> or <code>allowed(\"key\")</code> to a <code>.lyngl</code> component, <code>/// @Permission(\"key\")</code> above a page or server function, or define a custom permission object in the Permission Objects tab.",
    ),
  ])
}

pub const empty_code =
  "// ui/admin/users.lyngl
module app/admin

/// Every account, newest first
/// @Admin(group: \"Users\", type: \"table\", title: \"All Users\")
pub fn list_admin_users() -> List {
  return call(\"all_users\")
}

/// @Admin(group: \"Users\", type: \"import\", title: \"Import Users CSV\", columns: [\"name\", \"email\", \"role\"])
pub fn import_admin_users(rows: List) {
  return call(\"add_users\", rows)
}

// src/boot.gleam: what call(\"...\") runs
ssr.register_fn(\"all_users\", fn(_) {
  JArr(result.unwrap(db.query(\"SELECT id, name, email, role FROM users\", []), []))
})
ssr.register_fn(\"add_users\", fn(args) {
  let rows = list.flat_map(args, json.as_list)
  JObj([#(\"received\", JInt(list.length(rows)))])
})
"

const group_snippet =
  "// src/boot.gleam — Tab configuration for \"{name}\"
admin.group({nameJson}, {iconJson}, {order}, {descriptionJson})

// Add another admin-only function to this tab (in a .lyngl file):
/// @Admin(group: {nameJson}, type: \"table\", title: \"New Panel\", order: {nextOrder})
pub fn example_{slugIdent}() -> List {
  return []
}
"

/// The Docs tab of the Admin Console: priv/admin-docs.json.
pub fn admin_docs() -> JVal {
  ffi.read_file_utf8(ffi.priv_dir() <> "/admin-docs.json")
  |> result.try(json.parse)
  |> result.unwrap(JObj([#("sections", JArr([]))]))
}

/// One of the shared files, as it is.
pub fn ui_file(name: String) -> String {
  case ffi.read_file_utf8(ffi.priv_dir() <> "/ui/" <> name) {
    Ok(text) -> text
    Error(e) -> panic as { "The file priv/ui/" <> name <> " is missing: " <> e }
  }
}

/// A shared page with its placeholders filled in one pass: a value that holds another
/// placeholder's name stays as it is.
pub fn page(name: String, values: List(#(String, String))) -> String {
  fill(ui_file(name), values)
}

@external(erlang, "lyn_beam_ffi", "fill")
pub fn fill(text: String, values: List(#(String, String))) -> String

/// JSON that can stand inside a script: `<`, `>`, `&`, `'` and `"` in it as \u003C …;
/// a slash stays as it is.
pub fn script_json(v: JVal) -> String {
  ffi.regex_replace_with(json.encode(v), "\\\\.|[<>&']", fn(m) {
    case m {
      ["\\\"", ..] -> "\\u0022"
      ["<", ..] -> "\\u003C"
      [">", ..] -> "\\u003E"
      ["&", ..] -> "\\u0026"
      ["'", ..] -> "\\u0027"
      [other, ..] -> other
      [] -> ""
    }
  })
  |> result.unwrap("null")
}
