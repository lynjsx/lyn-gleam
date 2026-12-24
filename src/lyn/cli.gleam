//// `lyngl` Command-Line Interface:
//// `new`, `check`, `list`, `serve`, `dev`, `build`, `migrate`, `queue:*`, `schedule:*`,
//// `make:*`, `ui:*`, `split:plan`, `service:keygen`, `lsp`, `test`, `help`.

import gleam/bool
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import lyn/activity
import lyn/admin
import lyn/app
import lyn/auth
import lyn/batteries
import lyn/compiler
import lyn/config.{type ProjectConfig}
import lyn/crud
import lyn/crypto
import lyn/db
import lyn/env
import lyn/exact
import lyn/ffi
import lyn/json.{JObj, JStr}
import lyn/project
import lyn/rpc
import lyn/scaffold
import lyn/server
import lyn/source_file
import lyn/ui_kit

/// What stands behind the command: words, and `--name value` or `--name=value`.
type Args {
  Args(words: List(String), flags: List(#(String, String)))
}

/// The flags with a value; every other one stands alone.
const valued = [
  "--host", "--port", "-p", "--queue", "--fields", "--name", "--author",
  "--version", "--description", "--tags", "--out", "--ext",
]

fn read_args(args: List(String), read: Args) -> Args {
  let flag = fn(name, value, rest) {
    read_args(rest, Args(..read, flags: [#(name, value), ..read.flags]))
  }
  case args {
    [] -> Args(..read, words: list.reverse(read.words))
    [a, ..rest] ->
      case
        string.starts_with(a, "-"),
        exact.split_once(a, "="),
        list.contains(valued, a),
        rest
      {
        False, _, _, _ ->
          read_args(rest, Args(..read, words: [a, ..read.words]))
        _, Ok(#(name, value)), _, _ -> flag(name, value, rest)
        _, _, True, [value, ..rest] -> flag(a, value, rest)
        _, _, _, _ -> flag(a, "true", rest)
      }
  }
}

fn flag(args: Args, name: String, default: String) -> String {
  list.key_find(args.flags, name) |> result.unwrap(default)
}

fn has(args: Args, name: String) -> Bool {
  flag(args, name, "false") != "false"
}

/// The project's folder: the first word, or where the command was typed.
fn folder(words: List(String)) -> String {
  case words {
    [dir, ..] -> dir
    [] -> ffi.cwd()
  }
}

pub fn run(args: List(String)) -> Int {
  let #(command, rest) = case args {
    [] -> #("help", [])
    [first, ..rest] -> #(first, rest)
  }
  let a = read_args(rest, Args([], []))
  let dir = folder(a.words)
  case command, a.words {
    "help", _ | "--help", _ | "-h", _ -> {
      print_help()
      0
    }
    "--version", _ | "-v", _ | "version", _ -> {
      io.println("lyn-gleam " <> batteries.version)
      0
    }
    "new", [dir, ..] -> cmd_new(dir, flag(a, "--ext", source_file.default))
    "check", _ -> cmd_check(dir)
    "list", _ -> cmd_list(dir)
    "build", _ -> cmd_build(dir)
    "serve", _ -> cmd_serve(a, dir, False)
    "dev", _ -> cmd_serve(a, dir, True)
    "migrate", _ -> cmd_migrate(dir, False)
    "migrate:rollback", _ -> cmd_migrate(dir, True)
    "migrate:status", _ -> cmd_migrate_status(dir)
    "queue:status", _ -> cmd_queue_status(dir)
    "queue:work", _ -> cmd_queue_work(a, dir)
    "schedule:list", _ -> cmd_schedule_list(dir)
    "schedule:run", _ -> cmd_schedule_run(a, dir)
    "schedule:work", _ -> cmd_schedule_work(dir)
    "make:page", [name, ..rest] -> cmd_make_page(name, folder(rest))
    "make:component", [name, ..rest] -> cmd_make_component(name, folder(rest))
    "make:crud", [name, ..rest] -> cmd_make_crud(name, a, folder(rest))
    "make:migration", [name, ..rest] -> cmd_make_migration(name, folder(rest))
    "make:model", [name, ..rest] -> cmd_make_model(name, folder(rest))
    "ui:list", _ | "ui:init", _ -> cmd_ui_list()
    "ui:add", [name, ..rest] -> cmd_ui_add(name, a, folder(rest))
    "ui:export", [file, ..] -> cmd_ui_export(file, a)
    "ui:install", [file, ..rest] -> cmd_ui_install(file, a, folder(rest))
    "split:plan", _ -> cmd_split_plan(dir)
    "service:keygen", _ -> cmd_service_keygen()
    "lsp", _ -> cmd_lsp()
    "test", _ -> cmd_test(dir)
    "new", []
    | "make:page", []
    | "make:component", []
    | "make:crud", []
    | "make:migration", []
    | "make:model", []
    | "ui:add", []
    | "ui:export", []
    | "ui:install", []
    -> {
      ffi.write_stderr(command <> " needs a name (see lyngl help)\n")
      1
    }
    other, _ -> {
      io.println("Unknown command: " <> other)
      print_help()
      1
    }
  }
}

fn print_help() -> Nil {
  io.println(
    "lyngl: the command line of lyn-gleam

  new <folder>                a new project: a page, a component, a server function
      --ext lgleam: its source files end in .lgleam, not in .lyngl
  check [folder]              compile every source file (.lyngl, .lgleam) and report what is wrong
  list [folder]               pages, endpoints and server functions
  build [folder]              compile the app, its pages and the SQLite driver
  dev [folder]                development server: reloads, Studio at /_lyn/studio,
                              the Admin Console at /_lyn/admin
  serve [folder]              production server
      --host 127.0.0.1 --port 8080 (lyn.json's \"port\" without it)
  migrate [folder]            run the new files of database/migrations/
  migrate:rollback [folder]   undo the last batch (their `-- down` parts)
  migrate:status [folder]     which ran, and when
  queue:work [folder]         run queued jobs until stopped
      --queue default,mail    which queues; --once: only those that wait now
  queue:status [folder]       how many jobs wait, run, are done, failed
  schedule:work [folder]      run the scheduled tasks at their times until stopped
  schedule:run [folder]       run those of this minute (for cron); --all: every task
  schedule:list [folder]      the scheduled tasks
  make:page Name [folder]     ui/pages/name.lyngl
  make:component Name         ui/components/name.lyngl
  make:crud Name              a page to list, search, add, change and delete the rows
      --fields title:string,price:float,done:bool   of a table that isn't there yet
      --virtual: one long list; --auth: signed-in people only; --force: write it again
  make:migration name         database/migrations/<time>_name.sql
  make:model Name             src/models/name.gleam
  ui:list                     components to copy into your project
  ui:add Name                 copies one; --force: also over the one that is there
  ui:export <file>            a component as a file for other projects
      --name, --version, --author, --description, --tags a,b, --out file
  ui:install <file>           installs such a file; --force
  split:plan [folder]         which server functions belong to which service
  service:keygen              a key pair for calls between services
  lsp                         editor server (errors while you type)
  test [folder]               gleam test
  version, help",
  )
}

/// What went wrong, for a person; the command fails.
fn wrong(message: String) -> Int {
  ffi.write_stderr(message <> "\n")
  1
}

fn made(path: String) -> Int {
  io.println("Created " <> path)
  0
}

/// Writes a new file; one that is there already stays as it is.
fn create(path: String, content: String) -> Int {
  case ffi.write_new_file(path, content) {
    Ok(_) -> made(path)
    Error("exists") -> wrong(path <> " is there already")
    Error(e) -> wrong(path <> ": " <> e)
  }
}

/// Names become code and file names, so they are plain.
fn named(name: String, run: fn(String) -> Int) -> Int {
  case ffi.regex_match(name, "\\A[A-Za-z][A-Za-z0-9_]*\\z") {
    True -> run(string.lowercase(name))
    False ->
      wrong("\"" <> name <> "\" isn't a name: letters, digits and _ only")
  }
}

fn cmd_new(dir: String, extension: String) -> Int {
  use <- bool.lazy_guard(
    !list.contains(source_file.extensions, extension),
    fn() { wrong("--ext must be lyngl or lgleam") },
  )
  let root = case string.starts_with(dir, "/") {
    True -> dir
    False -> ffi.cwd() <> "/" <> dir
  }
  let framework =
    result.unwrap(ffi.env_get("LYN_FRAMEWORK_ROOT"), "")
    |> fn(set) {
      case set {
        "" -> ffi.cwd()
        path -> path
      }
    }
  case scaffold.new_project(root, framework, extension) {
    Error(e) -> wrong(e)
    Ok(files) -> {
      list.each(files, fn(f) { made(root <> "/" <> f) })
      io.println("\nNext: lyngl dev " <> dir)
      0
    }
  }
}

/// The project in a folder, when the folder is there and lyn.json is right.
fn with_project(dir: String, run: fn(ProjectConfig) -> Int) -> Int {
  use <- bool.lazy_guard(!ffi.is_dir(dir), fn() {
    wrong("There is no folder " <> dir)
  })
  let cfg = project.load_config(dir)
  case config.check(cfg) {
    Ok(_) -> run(cfg)
    Error(problems) -> wrong(string.join(problems, "\n"))
  }
}

fn cmd_check(dir: String) -> Int {
  use cfg <- with_project(dir)
  case project.check(cfg) {
    Ok(#(files, comps)) -> {
      io.println(
        "OK: Checked "
        <> int.to_string(files)
        <> " source files ("
        <> int.to_string(comps)
        <> " components), 0 errors.",
      )
      0
    }
    Error(errs) -> {
      io.println("Compile errors:\n" <> project.format_compile_errors(errs))
      1
    }
  }
}

fn cmd_build(dir: String) -> Int {
  use _ <- with_project(dir)
  use app_id <- with_app(dir)
  case db.is_configured(), db.build_driver() {
    True, Error(e) -> wrong(e)
    _, _ -> {
      let cfg = app.config(app_id)
      io.println(
        "Built "
        <> int.to_string(list.length(app.routes(app_id).pages))
        <> " pages into "
        <> project.resolve_path(cfg.root_dir, cfg.cache_dir),
      )
      0
    }
  }
}

fn cmd_list(dir: String) -> Int {
  use app_id <- with_app(dir)
  let tbl = app.routes(app_id)
  io.println("=== Pages (" <> int.to_string(list.length(tbl.pages)) <> ") ===")
  list.each(tbl.pages, fn(p) {
    io.println("  PAGE  " <> p.pattern <> " -> " <> p.component_name)
  })
  io.println(
    "=== Endpoints (" <> int.to_string(list.length(tbl.endpoints)) <> ") ===",
  )
  list.each(tbl.endpoints, fn(e) {
    io.println("  " <> e.method <> "  " <> e.pattern <> " -> " <> e.name)
  })
  let rpcs = rpc.all_names()
  io.println("=== RPCs (" <> int.to_string(list.length(rpcs)) <> ") ===")
  list.each(rpcs, fn(r) { io.println("  RPC   " <> r) })
  0
}

fn cmd_serve(args: Args, dir: String, is_dev: Bool) -> Int {
  use <- bool.lazy_guard(!ffi.is_dir(dir), fn() {
    wrong("There is no folder " <> dir)
  })
  let host = flag(args, "--host", "127.0.0.1")
  let app_id = app.create(dir)
  let cfg = app.config(app_id)
  let given = flag(args, "--port", flag(args, "-p", ""))
  let port = case given, int.parse(given) {
    "", _ -> Ok(cfg.port)
    _, Ok(n) if n >= 0 && n <= 65_535 -> Ok(n)
    _, _ -> Error(Nil)
  }
  case port {
    Error(_) -> wrong("\"" <> given <> "\" isn't a port: 1 to 65535")
    Ok(port) -> serve(app_id, cfg, host, port, is_dev)
  }
}

fn serve(
  app_id: String,
  cfg: ProjectConfig,
  host: String,
  port: Int,
  is_dev: Bool,
) -> Int {
  // `serve` is for real use, whatever the .env of the developer's computer says: only the
  // environment itself can say otherwise. `dev` is for development unless one of them does.
  case is_dev, env.get("APP_ENV", ""), env.get_outside_file("APP_ENV", "") {
    True, "", _ -> env.set_var("APP_ENV", "development")
    False, _, "" -> env.set_var("APP_ENV", "production")
    _, _, _ -> Nil
  }
  let cache = project.resolve_path(cfg.root_dir, cfg.cache_dir)
  let _ = ffi.mkdir_p(cache)
  case auth.session_file(env.get("LYN_SESSION_FILE", cache <> "/sessions")) {
    Error(e) -> io.println("Sign-ins end with the server: " <> e)
    Ok(_) -> Nil
  }
  let develops = is_dev && !env.is_production()
  // An app that sets up the console itself replaces this one when it starts
  case develops || admin.has_env_account() {
    True -> app.enable_admin(app_id, "")
    False -> Nil
  }
  case develops {
    True -> {
      let _ = app.hot(app_id)
      let _ = app.enable_studio(app_id)
      Nil
    }
    False -> Nil
  }
  case app.serve(app_id, host, port) {
    Error(e) -> wrong("The server didn't start: " <> e)
    Ok(handle) -> {
      let address =
        "http://" <> handle.host <> ":" <> int.to_string(handle.port)
      let mode = case develops, env.is_production() {
        True, _ -> "dev"
        _, True -> "production"
        _, _ -> env.get("APP_ENV", "")
      }
      io.println("Lyn-Gleam listening on " <> address <> " (" <> mode <> ")")
      case develops {
        True ->
          io.println(
            "Studio: "
            <> address
            <> "/_lyn/studio  Admin: "
            <> address
            <> app.admin_prefix(app_id),
          )
        False -> Nil
      }
      server.wait_forever()
      0
    }
  }
}

fn cmd_migrate(dir: String, rollback: Bool) -> Int {
  use app_id <- with_db(dir)
  let files = migrations(app_id)
  let done = case rollback {
    True -> db.rollback(files)
    False -> db.migrate(files)
  }
  case done, rollback {
    Error(e), _ -> wrong(e)
    Ok([]), _ -> {
      io.println("Nothing to do")
      0
    }
    Ok(names), True -> {
      io.println("Undone: " <> string.join(names, ", "))
      0
    }
    Ok(names), False -> {
      io.println("Migrated: " <> string.join(names, ", "))
      0
    }
  }
}

fn migrations(app_id: String) -> List(#(String, String, String)) {
  let cfg = app.config(app_id)
  db.migration_files(project.resolve_path(cfg.root_dir, cfg.migrations_dir))
}

fn cmd_migrate_status(dir: String) -> Int {
  use app_id <- with_db(dir)
  case db.migration_status(migrations(app_id)) {
    Error(e) -> wrong(e)
    Ok([]) -> {
      io.println("There are no migrations")
      0
    }
    Ok(all) -> {
      list.each(all, fn(m) {
        io.println(case m.1 {
          Ok(#(batch, _)) ->
            "ran, batch " <> int.to_string(batch) <> "  " <> m.0
          Error(_) -> "waits        " <> m.0
        })
      })
      0
    }
  }
}

/// Starts the app without a server, for a command. A broken app stops the command.
fn with_app(dir: String, run: fn(String) -> Int) -> Int {
  use <- bool.lazy_guard(!ffi.is_dir(dir), fn() {
    wrong("There is no folder " <> dir)
  })
  let app_id = app.create(dir)
  case app.boot(app_id) {
    Error(e) -> wrong("The app didn't start: " <> e)
    Ok(_) -> run(app_id)
  }
}

fn with_db(dir: String, run: fn(String) -> Int) -> Int {
  use app_id <- with_app(dir)
  case db.is_configured() {
    True -> run(app_id)
    False ->
      wrong(
        "This app has no database: name it in lyn.json (\"database\": \"database/app.sqlite\"), or call db.connect(…) in its boot function",
      )
  }
}

fn cmd_queue_status(dir: String) -> Int {
  use _ <- with_db(dir)
  io.println(json.encode(batteries.queue_status()))
  0
}

fn cmd_queue_work(args: Args, dir: String) -> Int {
  use app_id <- with_db(dir)
  // (Studio shows the mails that are sent here)
  activity.keep_in(app.config(app_id))
  let queues =
    exact.split(flag(args, "--queue", "default,mail"), ",")
    |> list.map(string.trim)
  case has(args, "--once") {
    True -> {
      let n = list.fold(queues, 0, fn(n, q) { n + batteries.queue_work(q, 0) })
      io.println("Ran " <> int.to_string(n) <> " job(s)")
      0
    }
    False -> {
      io.println("Waiting for jobs in " <> string.join(queues, ", "))
      batteries.queue_watch(queues)
      0
    }
  }
}

fn cmd_schedule_list(dir: String) -> Int {
  use _ <- with_app(dir)
  list.each(batteries.schedule_list(), fn(t) {
    io.println(
      string.pad_end(t.expression, 20, " ") <> t.name <> "  " <> t.description,
    )
    case batteries.cron_problem(t.expression) {
      "" -> Nil
      why -> io.println("  Never runs: " <> why)
    }
  })
  0
}

fn cmd_schedule_run(args: Args, dir: String) -> Int {
  use app_id <- with_app(dir)
  activity.keep_in(app.config(app_id))
  let #(runs, none) = case has(args, "--all") {
    True -> #(batteries.schedule_runs_all(), "There are no scheduled tasks")
    False -> #(batteries.schedule_runs_due(), "No task is due this minute")
  }
  let #(well, failed) = list.partition(runs, fn(r) { { r.1 }.ran })
  let names = fn(runs: List(#(String, batteries.ScheduleRun))) {
    string.join(list.map(runs, fn(r) { r.0 }), ", ")
  }
  case runs, well {
    [], _ -> io.println(none)
    _, [] -> Nil
    _, _ ->
      case has(args, "--all") {
        True ->
          io.println("Ran " <> int.to_string(list.length(well)) <> " task(s)")
        False -> io.println("Ran " <> names(well))
      }
  }
  // (why is on standard error already)
  case failed {
    [] -> 0
    _ -> wrong("Failed: " <> names(failed))
  }
}

fn cmd_schedule_work(dir: String) -> Int {
  use app_id <- with_app(dir)
  activity.keep_in(app.config(app_id))
  io.println("Running the scheduled tasks at their times")
  batteries.schedule_watch()
  0
}

fn cmd_make_page(name: String, dir: String) -> Int {
  use slug <- named(name)
  use cfg <- with_project(dir)
  use <- bool.lazy_guard(cfg.pages_dir == "", fn() {
    wrong("lyn.json has \"pages\": false: there is no folder for pages")
  })
  create(
    source_file.target(
      config.resolve(cfg.root_dir, cfg.pages_dir),
      slug,
      cfg.extension,
    ),
    "module app/pages\n\npub fn "
      <> capital(name)
      <> "() {\n  Page.title(\""
      <> name
      <> "\")\n\n  return (\n    <section>\n      <h1>"
      <> name
      <> "</h1>\n    </section>\n  )\n}\n",
  )
}

fn capital(name: String) -> String {
  string.uppercase(exact.slice(name, 0, 1)) <> exact.drop_start(name, 1)
}

fn cmd_make_component(name: String, dir: String) -> Int {
  use slug <- named(name)
  use cfg <- with_project(dir)
  create(
    source_file.target(ui_kit.components_dir(cfg), slug, cfg.extension),
    "module app/components\n\n/// <"
      <> capital(name)
      <> " label=\"…\" />\npub fn "
      <> capital(name)
      <> "(label: String = \"Show\") {\n  let open = state(false)\n\n  return (\n    <div>\n      <button type=\"button\" onClick={fn() { open = !open }}>{label}</button>\n      {open ? <p>It is open</p> : null}\n    </div>\n  )\n}\n",
  )
}

fn cmd_make_crud(name: String, args: Args, dir: String) -> Int {
  use cfg <- with_project(dir)
  // (the app itself may connect its database; one that doesn't build yet has none)
  let app_id = app.create(dir)
  let _ = app.boot(app_id)
  let options =
    crud.Options(
      fields: flag(args, "--fields", ""),
      virtual: has(args, "--virtual"),
      auth: has(args, "--auth"),
      overwrite: has(args, "--force"),
    )
  let done = case crud.generate(name, cfg, options), options.fields {
    Error("There is no table" <> _), "" ->
      crud.generate(name, cfg, crud.Options(..options, fields: "name:string"))
    done, _ -> done
  }
  case done {
    Error(e) -> wrong(e)
    Ok(page) -> {
      made(page.path)
      case page.migration {
        Some(file) -> {
          made(file)
          io.println("\nNext: lyngl migrate, then open " <> page.route)
        }
        None -> io.println("\nNext: open " <> page.route)
      }
      io.println(
        "It asks for the permission "
        <> exact.drop_start(page.route, 1)
        <> ".manage: permissions.define_role(\"editor\", [\""
        <> exact.drop_start(page.route, 1)
        <> ".manage\"])",
      )
      0
    }
  }
}

fn cmd_make_migration(name: String, dir: String) -> Int {
  use slug <- named(name)
  use cfg <- with_project(dir)
  create(
    config.resolve(cfg.root_dir, cfg.migrations_dir)
      <> "/"
      <> crud.migration_name(slug),
    "CREATE TABLE "
      <> slug
      <> " (id INTEGER PRIMARY KEY AUTOINCREMENT);\n-- down\nDROP TABLE "
      <> slug
      <> ";\n",
  )
}

fn cmd_make_model(name: String, dir: String) -> Int {
  use slug <- named(name)
  use cfg <- with_project(dir)
  create(
    cfg.root_dir <> "/src/models/" <> slug <> ".gleam",
    "import lyn/db\n\n/// Only the fields in `fillable` can be set from a form.\npub fn model() -> db.ModelSpec {\n  db.ModelSpec(table: \""
      <> slug
      <> "s\", primary_key: \"id\", fillable: [\"name\"])\n}\n",
  )
}

fn cmd_ui_list() -> Int {
  list.each(ui_kit.catalog(), fn(c) {
    io.println(string.pad_end(c.name, 12, " ") <> c.description)
  })
  0
}

fn cmd_ui_add(name: String, args: Args, dir: String) -> Int {
  use cfg <- with_project(dir)
  case ui_kit.add(name, cfg, has(args, "--force")) {
    Ok(path) -> made(path)
    Error(e) -> wrong(e)
  }
}

fn cmd_ui_export(file: String, args: Args) -> Int {
  let given = fn(key) { #(key, flag(args, "--" <> key, "")) }
  let bundle =
    ui_kit.export(file, [
      given("name"),
      given("version"),
      given("author"),
      given("description"),
      given("tags"),
    ])
  case bundle {
    Error(e) -> wrong(e)
    Ok(bundle) -> {
      let usual = source_file.without_extension(file) <> ".lyn-ui.json"
      let out = flag(args, "--out", usual)
      case ffi.write_file_utf8(out, json.encode_pretty(bundle) <> "\n") {
        Ok(_) -> made(out)
        Error(e) -> wrong(out <> ": " <> e)
      }
    }
  }
}

fn cmd_ui_install(file: String, args: Args, dir: String) -> Int {
  use cfg <- with_project(dir)
  let done =
    ffi.read_file_utf8(file)
    |> result.map_error(fn(e) { file <> ": " <> e })
    |> result.try(ui_kit.install(_, cfg, has(args, "--force")))
  case done {
    Ok(path) -> made(path)
    Error(e) -> wrong(e)
  }
}

fn cmd_split_plan(dir: String) -> Int {
  use _ <- with_app(dir)
  let rpcs = rpc.all()
  let grouped =
    list.fold(rpcs, [], fn(acc, r) {
      let svc = case r.attrs.service == "" {
        True -> "monolith"
        False -> r.attrs.service
      }
      let cur = case list.key_find(acc, svc) {
        Ok(xs) -> xs
        Error(_) -> []
      }
      list.key_set(acc, svc, [r.name, ..cur])
    })
  io.println("=== ServiceMesh Split Plan ===")
  list.each(grouped, fn(pair) {
    io.println(
      "  [" <> pair.0 <> "] " <> string.join(list.reverse(pair.1), ", "),
    )
  })
  0
}

fn cmd_service_keygen() -> Int {
  let #(priv_b64, pub_b64) = crypto.ed25519_keygen()
  io.println(
    json.encode(
      JObj([
        #("algorithm", JStr("Ed25519")),
        #("public_key", JStr(pub_b64)),
        #("private_key", JStr(priv_b64)),
      ]),
    ),
  )
  0
}

/// Speaks the Language Server Protocol on stdin and stdout until the editor says exit
/// (or closes stdin). Files are checked in the background: at once when they are opened
/// or saved, and a moment after the last change while you type.
fn cmd_lsp() -> Int {
  ffi.lsp_stdio_bytes()
  ffi.lsp_checker_start(
    fn(uri, text) { frame(batteries.lsp_report(uri, text, lsp_problems)) },
    fn(uri) { frame(batteries.lsp_report(uri, "", fn(_, _) { [] })) },
    30_000,
  )
  lsp_loop()
}

/// How long after a change a file is checked
const lsp_delay_ms = 250

fn lsp_loop() -> Int {
  case read_message(0) {
    Error(_) -> {
      // (the editor went away: what it sent last is still answered)
      ffi.lsp_wait_idle(30_000)
      0
    }
    Ok(msg) -> {
      let params = json.get(msg, "params")
      let uri = json.get_str(json.get(params, "textDocument"), "uri", "")
      case json.get_str(msg, "method", "") {
        "exit" -> 0
        "textDocument/didOpen" -> {
          let text = json.get_str(json.get(params, "textDocument"), "text", "")
          ffi.lsp_check(uri, text, 0)
          lsp_loop()
        }
        "textDocument/didChange" -> {
          case list.last(json.as_list(json.get(params, "contentChanges"))) {
            Ok(c) ->
              ffi.lsp_check(uri, json.get_str(c, "text", ""), lsp_delay_ms)
            Error(_) -> Nil
          }
          lsp_loop()
        }
        "textDocument/didSave" -> {
          case json.get(params, "text") {
            json.JStr(text) -> ffi.lsp_check(uri, text, 0)
            _ -> Nil
          }
          lsp_loop()
        }
        "textDocument/didClose" -> {
          ffi.lsp_close(uri)
          lsp_loop()
        }
        _ -> {
          list.each(batteries.lsp_answers(msg, lsp_problems), fn(answer) {
            ffi.lsp_write(frame(answer))
          })
          lsp_loop()
        }
      }
    }
  }
}

fn frame(message: json.JVal) -> String {
  let text = json.encode(message)
  "Content-Length: "
  <> int.to_string(ffi.bin_size(ffi.bin_from_utf8(text)))
  <> "\r\n\r\n"
  <> text
}

/// The problems of the project that a file belongs to, with the text in the editor.
pub fn lsp_problems(text: String, file: String) -> List(#(Int, String)) {
  case project_of(file) {
    Error(_) ->
      case compiler.compile_source(text, file) {
        Ok(_) -> []
        Error(e) -> [#(e.line, e.message)]
      }
    Ok(root) ->
      case project.check_text(project.load_config(root), file, text) {
        Ok(_) -> []
        Error(errs) ->
          list.filter(errs, fn(e) { e.file == file })
          |> list.map(fn(e) { #(e.line, e.message) })
      }
  }
}

fn project_of(path: String) -> Result(String, Nil) {
  let up = ffi.regex_replace_all(path, "/[^/]*$", "")
  case up == path || up == "" {
    True -> Error(Nil)
    False ->
      case ffi.is_file(up <> "/lyn.json") {
        True -> Ok(up)
        False -> project_of(up)
      }
  }
}

fn read_message(length: Int) -> Result(json.JVal, Nil) {
  case ffi.read_stdin_line() {
    Error(_) -> Error(Nil)
    Ok(line) ->
      case string.trim(line), exact.split_once(string.lowercase(line), ":") {
        "", _ if length == 0 -> read_message(0)
        "", _ -> {
          use text <- result.try(ffi.lsp_read(length))
          case json.parse(text) {
            Ok(v) -> Ok(v)
            Error(_) -> read_message(0)
          }
        }
        _, Ok(#("content-length", n)) ->
          read_message(result.unwrap(int.parse(string.trim(n)), 0))
        _, _ -> read_message(length)
      }
  }
}

fn cmd_test(dir: String) -> Int {
  let #(code, out) = ffi.run_in(dir, "gleam", ["test"])
  io.println(out)
  code
}
