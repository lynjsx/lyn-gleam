//// `lyngl` Command-Line Interface:
//// `new`, `check`, `list`, `serve`, `dev`, `build`, `migrate`, `migrate:rollback`,
//// `queue:work`, `queue:status`, `schedule:run`, `schedule:list`, `make:*`,
//// `ui:init`, `ui:add`, `split:plan`, `service:keygen`, `lsp`, `test`, `help`.

import gleam/int
import gleam/io
import gleam/list
import gleam/result
import gleam/string
import lyn/admin
import lyn/app
import lyn/auth
import lyn/batteries
import lyn/compiler
import lyn/crypto
import lyn/db
import lyn/env
import lyn/ffi
import lyn/json.{JObj, JStr}
import lyn/project
import lyn/rpc
import lyn/server

pub fn run(args: List(String)) -> Int {
  case args {
    [] | ["help"] | ["--help"] | ["-h"] -> {
      print_help()
      0
    }
    ["--version"] | ["-v"] | ["version"] -> {
      io.println("lyn-gleam " <> batteries.version)
      0
    }
    ["new", dir, ..] -> cmd_new(dir)
    ["check", ..rest] -> cmd_check(opt_dir(rest))
    ["list", ..rest] -> cmd_list(opt_dir(rest))
    ["build", ..rest] -> cmd_build(opt_dir(rest))
    ["serve", ..rest] -> cmd_serve(rest, False)
    ["dev", ..rest] -> cmd_serve(rest, True)
    ["make:crud", name, ..rest] -> cmd_make_crud(name, opt_dir(rest))
    ["migrate", ..rest] -> cmd_migrate(opt_dir(rest), False)
    ["migrate:rollback", ..rest] -> cmd_migrate(opt_dir(rest), True)
    ["queue:status", ..rest] -> cmd_queue_status(opt_dir(rest))
    ["queue:work", ..rest] -> cmd_queue_work(rest)
    ["schedule:list", ..rest] -> cmd_schedule_list(opt_dir(rest))
    ["schedule:run", ..rest] -> cmd_schedule_run(rest)
    ["schedule:work", ..rest] -> cmd_schedule_work(opt_dir(rest))
    ["make:page", name, ..rest] -> cmd_make_page(name, opt_dir(rest))
    ["make:component", name, ..rest] -> cmd_make_component(name, opt_dir(rest))
    ["make:migration", name, ..rest] -> cmd_make_migration(name, opt_dir(rest))
    ["make:model", name, ..rest] -> cmd_make_model(name, opt_dir(rest))
    ["ui:list", ..] | ["ui:init", ..] -> cmd_ui_list()
    ["ui:add", comp, ..rest] -> cmd_ui_add(comp, opt_dir(rest))
    ["split:plan", ..rest] -> cmd_split_plan(opt_dir(rest))
    ["service:keygen", ..] -> cmd_service_keygen()
    ["lsp", ..] -> cmd_lsp()
    ["test", ..rest] -> cmd_test(opt_dir(rest))
    [other, ..] -> {
      io.println("Unknown command: " <> other)
      print_help()
      1
    }
  }
}

fn opt_dir(args: List(String)) -> String {
  case args {
    [d, ..] ->
      case string.starts_with(d, "-") {
        True -> ffi.cwd()
        False -> d
      }
    [] -> ffi.cwd()
  }
}

fn parse_flag(args: List(String), flag: String, default: String) -> String {
  case args {
    [] -> default
    [a, b, ..rest] if a == flag -> {
      let _ = rest
      b
    }
    [a, ..rest] ->
      case string.starts_with(a, flag <> "=") {
        True -> string.drop_start(a, string.length(flag) + 1)
        False -> parse_flag(rest, flag, default)
      }
  }
}

fn has_flag(args: List(String), flag: String) -> Bool {
  list.any(args, fn(a) { a == flag })
}

fn first_positional(args: List(String), default: String) -> String {
  case args {
    [] -> default
    ["--host", _, ..rest]
    | ["--queue", _, ..rest]
    | ["--port", _, ..rest]
    | ["-p", _, ..rest]
    | ["-h", _, ..rest] -> first_positional(rest, default)
    [a, ..rest] ->
      case string.starts_with(a, "-") {
        True -> first_positional(rest, default)
        False -> a
      }
  }
}

fn print_help() -> Nil {
  io.println(
    "lyngl: the command line of lyn-gleam

  new <folder>                a new project: a page, a component, a server function
  check [folder]              compile every .lyngl file and report what is wrong
  list [folder]               pages, endpoints and server functions
  build [folder]              compile the app, its pages and the SQLite driver
  dev [folder]                development server: reloads, Studio at /_lyn/studio
  serve [folder]              production server
      --host 127.0.0.1 --port 8080; dev also --admin
  migrate [folder]            run the new files of migrations/
  migrate:rollback [folder]   undo the last batch (their `-- down` parts)
  queue:work [folder]         run queued jobs until stopped
      --queue default,mail    which queues; --once: only those that wait now
  queue:status [folder]       how many jobs wait, run, are done, failed
  schedule:work [folder]      run the scheduled tasks at their times until stopped
  schedule:run [folder]       run those of this minute (for cron); --all: every task
  schedule:list [folder]      the scheduled tasks
  make:page Name              ui/pages/name.lyngl
  make:component Name         ui/components/name.lyngl
  make:crud Name              a page with a list, a form and their server functions
  make:migration name         migrations/<time>_name.sql
  make:model Name             src/models/name.gleam
  ui:list, ui:add Name        components to copy into your project
  split:plan [folder]         which server functions belong to which service
  service:keygen              a key pair for calls between services
  lsp                         editor server (errors while you type)
  test [folder]               gleam test
  version, help",
  )
}

/// Writes a new file; one that is there already stays as it is.
fn create(path: String, content: String) -> Int {
  case ffi.file_exists(path) {
    True -> {
      ffi.write_stderr(path <> " is there already\n")
      1
    }
    False ->
      case ffi.write_file_utf8(path, content) {
        Ok(_) -> {
          io.println("Created " <> path)
          0
        }
        Error(e) -> {
          ffi.write_stderr(path <> ": " <> e <> "\n")
          1
        }
      }
  }
}

/// Names become code and file names, so they are plain.
fn named(name: String, run: fn(String) -> Int) -> Int {
  case ffi.regex_match(name, "^[A-Za-z][A-Za-z0-9_]*$") {
    True -> run(string.lowercase(name))
    False -> {
      ffi.write_stderr(
        "\"" <> name <> "\" isn't a name: letters, digits and _ only\n",
      )
      1
    }
  }
}

fn cmd_new(dir: String) -> Int {
  let root = case string.starts_with(dir, "/") {
    True -> dir
    False -> ffi.cwd() <> "/" <> dir
  }
  case result.unwrap(ffi.list_dir(root), []) {
    [_, ..] -> {
      ffi.write_stderr(root <> " isn't empty\n")
      1
    }
    [] -> {
      let failed =
        [
          #(
            "lyn.json",
            "{\n  \"sources\": [\"ui/pages\", \"ui/components\"],\n  \"pages\": \"ui/pages\",\n  \"public\": \"public\",\n  \"cache\": \".lyn-cache\",\n  \"navigation\": \"spa\"\n}\n",
          ),
          #(".gitignore", ".lyn-cache/\nbuild/\ndata/\n.env\n"),
          #(
            "public/app.css",
            "body { font-family: system-ui, sans-serif; max-width: 40rem; margin: 3rem auto; padding: 0 1rem }\n",
          ),
          #(
            "ui/pages/layout.lyngl",
            "module app/pages

pub fn Layout(children: String = \"\") {
  Page.head(\"<link rel=\\\"stylesheet\\\" href=\\\"/app.css\\\">\")

  return <main>{children}</main>
}
",
          ),
          #(
            "ui/pages/index.lyngl",
            "module app/pages

import app/components.{Greeter}

pub fn Home() {
  Page.title(\"Hello\")

  return (
    <section>
      <h1>Hello from Lyn</h1>
      <Greeter />
    </section>
  )
}
",
          ),
          #(
            "ui/components/greeter.lyngl",
            "module app/components

/// @Server
pub fn greet(name: String) -> String {
  case name {
    \"\" -> \"Who are you?\"
    _ -> \"Hello, \" <> name <> \"!\"
  }
}

pub fn Greeter() {
  let name = state(\"\")
  let answer = state(\"\")

  if answer != \"\" {
    return (
      <p>
        <strong>{answer}</strong>
        {\" \"}<button type=\"button\" onClick={fn() { answer = \"\" }}>Again</button>
      </p>
    )
  }

  return (
    <p>
      <input value={name} placeholder=\"Your name\" onInput={fn(e) { name = e.target.value }} />
      {\" \"}<button type=\"button\" onClick={fn() { answer = greet(name) }}>Greet</button>
    </p>
  )
}
",
          ),
        ]
        |> list.map(fn(f) { create(root <> "/" <> f.0, f.1) })
        |> list.any(fn(code) { code != 0 })
      case failed {
        True -> 1
        False -> {
          io.println("\nNext: lyngl dev " <> dir)
          0
        }
      }
    }
  }
}

fn cmd_check(dir: String) -> Int {
  let cfg = project.load_config(dir)
  case project.check(cfg) {
    Ok(#(files, comps)) -> {
      io.println(
        "OK: Checked "
        <> int.to_string(files)
        <> " .lyngl files ("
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
  use app_id <- with_app(dir)
  case db.is_connected(), db.build_driver() {
    True, Error(e) -> {
      ffi.write_stderr(e <> "\n")
      1
    }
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
  let app_id = app.create(dir)
  case app.boot(app_id) {
    Error(e) -> {
      io.println("Boot error: " <> e)
      1
    }
    Ok(_) -> {
      let tbl = app.routes(app_id)
      io.println(
        "=== Pages (" <> int.to_string(list.length(tbl.pages)) <> ") ===",
      )
      list.each(tbl.pages, fn(p) {
        io.println("  PAGE  " <> p.pattern <> " -> " <> p.component_name)
      })
      io.println(
        "=== Endpoints ("
        <> int.to_string(list.length(tbl.endpoints))
        <> ") ===",
      )
      list.each(tbl.endpoints, fn(e) {
        io.println("  " <> e.method <> "  " <> e.pattern <> " -> " <> e.name)
      })
      let rpcs = rpc.all_names()
      io.println("=== RPCs (" <> int.to_string(list.length(rpcs)) <> ") ===")
      list.each(rpcs, fn(r) { io.println("  RPC   " <> r) })
      0
    }
  }
}

fn cmd_serve(args: List(String), is_dev: Bool) -> Int {
  let dir = first_positional(args, ffi.cwd())
  let host = parse_flag(args, "--host", "127.0.0.1")
  let port_s = case parse_flag(args, "--port", "") {
    "" -> parse_flag(args, "-p", "8080")
    v -> v
  }
  let port = case int.parse(port_s) {
    Ok(p) -> p
    Error(_) -> 8080
  }
  let app_id = app.create(dir)
  // `serve` is for real use and `dev` for development; APP_ENV or .env can say otherwise
  case env.get("APP_ENV", "") {
    "" ->
      env.set_var("APP_ENV", case is_dev {
        True -> "development"
        False -> "production"
      })
    _ -> Nil
  }
  let cfg = app.config(app_id)
  let cache = project.resolve_path(cfg.root_dir, cfg.cache_dir)
  let _ = ffi.mkdir_p(cache)
  case auth.session_file(env.get("LYN_SESSION_FILE", cache <> "/sessions")) {
    Error(e) -> io.println("Sign-ins end with the server: " <> e)
    Ok(_) -> Nil
  }
  case is_dev && !env.is_production() {
    True -> {
      let _ = app.hot(app_id)
      case has_flag(args, "--studio") || !env.is_production() {
        True -> {
          let _ = app.enable_studio(app_id)
          Nil
        }
        False -> Nil
      }
      case has_flag(args, "--admin") {
        True -> app.enable_admin(app_id, "Admin Console")
        False -> Nil
      }
    }
    False -> Nil
  }
  // An app that sets up the console itself replaces this one when it starts
  case admin.has_env_account() {
    True -> app.enable_admin(app_id, "Admin Console")
    False -> Nil
  }
  case app.serve(app_id, host, port) {
    Error(e) -> {
      io.println("Failed to start Lyn-Gleam server: " <> e)
      1
    }
    Ok(handle) -> {
      io.println(
        "Lyn-Gleam listening on http://"
        <> handle.host
        <> ":"
        <> int.to_string(handle.port)
        <> case is_dev, env.is_production() {
          _, True -> " (production)"
          True, _ -> " (dev + HMR + Studio)"
          False, _ -> " (" <> env.get("APP_ENV", "") <> ")"
        },
      )
      server.wait_forever()
      0
    }
  }
}

fn cmd_migrate(dir: String, rollback: Bool) -> Int {
  use app_id <- with_db(dir)
  let files = db.migration_files(app.config(app_id).root_dir <> "/migrations")
  let done = case rollback {
    True -> db.rollback(files)
    False -> db.migrate(files)
  }
  case done, rollback {
    Error(e), _ -> {
      ffi.write_stderr(e <> "\n")
      1
    }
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

/// Starts the app without a server, for a command. A broken app stops the command.
fn with_app(dir: String, run: fn(String) -> Int) -> Int {
  let app_id = app.create(dir)
  case app.boot(app_id) {
    Error(e) -> {
      ffi.write_stderr("The app didn't start: " <> e <> "\n")
      1
    }
    Ok(_) -> run(app_id)
  }
}

fn with_db(dir: String, run: fn(String) -> Int) -> Int {
  use app_id <- with_app(dir)
  case db.is_connected() {
    True -> run(app_id)
    False -> {
      ffi.write_stderr(
        "This app has no database: call db.connect(…) in its boot function\n",
      )
      1
    }
  }
}

fn cmd_queue_status(dir: String) -> Int {
  use _ <- with_db(dir)
  io.println(json.encode(batteries.queue_status()))
  0
}

fn cmd_queue_work(args: List(String)) -> Int {
  use _ <- with_db(first_positional(args, ffi.cwd()))
  let queues =
    string.split(parse_flag(args, "--queue", "default,mail"), ",")
    |> list.map(string.trim)
  case has_flag(args, "--once") {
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
  })
  0
}

fn cmd_schedule_run(args: List(String)) -> Int {
  use _ <- with_app(first_positional(args, ffi.cwd()))
  case has_flag(args, "--all") {
    True ->
      io.println(
        "Ran " <> int.to_string(batteries.schedule_run_all()) <> " task(s)",
      )
    False ->
      case batteries.schedule_run_due() {
        [] -> io.println("No task is due this minute")
        names -> io.println("Ran " <> string.join(names, ", "))
      }
  }
  0
}

fn cmd_schedule_work(dir: String) -> Int {
  use _ <- with_app(dir)
  io.println("Running the scheduled tasks at their times")
  batteries.schedule_watch()
  0
}

fn cmd_make_page(name: String, dir: String) -> Int {
  use slug <- named(name)
  create(
    dir <> "/ui/pages/" <> slug <> ".lyngl",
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
  string.uppercase(string.slice(name, 0, 1)) <> string.drop_start(name, 1)
}

fn cmd_make_component(name: String, dir: String) -> Int {
  use slug <- named(name)
  create(
    dir <> "/ui/components/" <> slug <> ".lyngl",
    "module app/components\n\n/// <"
      <> capital(name)
      <> " label=\"…\" />\npub fn "
      <> capital(name)
      <> "(label: String = \"Show\") {\n  let open = state(false)\n\n  return (\n    <div>\n      <button type=\"button\" onClick={fn() { open = !open }}>{label}</button>\n      {open ? <p>It is open</p> : null}\n    </div>\n  )\n}\n",
  )
}

fn cmd_make_crud(name: String, dir: String) -> Int {
  use slug <- named(name)
  let table = slug <> "s"
  let code =
    create(
      dir
        <> "/migrations/"
        <> int.to_string(ffi.now_sec())
        <> "_create_"
        <> table
        <> ".sql",
      "CREATE TABLE "
        <> table
        <> " (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL);\n-- down\nDROP TABLE "
        <> table
        <> ";\n",
    )
    + create(
      dir <> "/src/" <> table <> ".gleam",
      string.replace(crud_gleam, "TABLE", table),
    )
    + create(
      dir <> "/ui/pages/" <> table <> ".lyngl",
      crud_page
        |> string.replace("TABLE", table)
        |> string.replace("NAME", capital(name)),
    )
  case code {
    0 -> {
      io.println(
        "\nNext: call "
        <> table
        <> ".register() in your boot function, then lyngl migrate",
      )
      0
    }
    _ -> 1
  }
}

const crud_gleam =
  "import gleam/result
import gleam/string
import lyn/db
import lyn/json.{JArr, JInt, JStr}
import lyn/rpc
import lyn/ssr

/// Only signed-in people may change anything: add abilities or permissions as you need.
fn guarded() {
  rpc.RouteAttrs(..rpc.empty_attrs(), require_auth: True)
}

fn all() {
  db.query(\"SELECT id, name FROM TABLE ORDER BY name\", [])
  |> result.map(JArr)
}

fn answer(r) {
  case r {
    Ok(v) -> Ok(v)
    Error(_) -> Error(#(500, \"That didn't work\"))
  }
}

pub fn register() -> Nil {
  ssr.register_fn(\"TABLE_list\", fn(_) { result.unwrap(all(), JArr([])) })

  rpc.register(rpc.RpcSpec(
    name: \"TABLE_add\",
    params: [rpc.ParamSpec(\"name\", \"String\", False, json.JNull)],
    attrs: guarded(),
    source_file: \"src/TABLE.gleam\",
    handler: fn(args, _) {
      let assert [name] = args
      case string.trim(json.as_str(name)) {
        \"\" -> Error(#(422, \"A name, please\"))
        name ->
          db.execute(\"INSERT INTO TABLE (name) VALUES (?)\", [JStr(name)])
          |> result.try(fn(_) { all() })
          |> answer
      }
    },
  ))

  rpc.register(rpc.RpcSpec(
    name: \"TABLE_remove\",
    params: [rpc.ParamSpec(\"id\", \"Int\", False, json.JNull)],
    attrs: guarded(),
    source_file: \"src/TABLE.gleam\",
    handler: fn(args, _) {
      let assert [id] = args
      db.execute(\"DELETE FROM TABLE WHERE id = ?\", [JInt(json.as_int(id, 0))])
      |> result.try(fn(_) { all() })
      |> answer
    },
  ))
}
"

const crud_page =
  "module app/pages

/// @Auth
pub fn NAMEPage() {
  Page.title(\"NAME\")
  let rows = state(call(\"TABLE_list\"))
  let name = state(\"\")

  fn add(e) {
    e.preventDefault();
    rows = TABLE_add(name);
    name = \"\";
  }

  return (
    <section>
      <h1>NAME</h1>
      <form onSubmit={add}>
        <input value={name} placeholder=\"Name\" required onInput={e => name = e.target.value} />
        <button>Add</button>
      </form>
      <ul>
        {rows.map(r => (
          <li key={r.id}>
            {r.name} <button type=\"button\" onClick={() => rows = TABLE_remove(r.id)}>Remove</button>
          </li>
        ))}
      </ul>
    </section>
  )
}
"

fn cmd_make_migration(name: String, dir: String) -> Int {
  use slug <- named(name)
  create(
    dir
      <> "/migrations/"
      <> int.to_string(ffi.now_sec())
      <> "_"
      <> slug
      <> ".sql",
    "CREATE TABLE "
      <> slug
      <> " (id INTEGER PRIMARY KEY AUTOINCREMENT);\n-- down\nDROP TABLE "
      <> slug
      <> ";\n",
  )
}

fn cmd_make_model(name: String, dir: String) -> Int {
  use slug <- named(name)
  create(
    dir <> "/src/models/" <> slug <> ".gleam",
    "import lyn/db\n\n/// Only the fields in `fillable` can be set from a form.\npub fn model() -> db.ModelSpec {\n  db.ModelSpec(table: \""
      <> slug
      <> "s\", primary_key: \"id\", fillable: [\"name\"])\n}\n",
  )
}

fn cmd_ui_list() -> Int {
  list.each(batteries.uikit_list(), fn(c) {
    io.println(string.pad_end(c.0, 12, " ") <> c.1)
  })
  0
}

fn cmd_ui_add(comp: String, dir: String) -> Int {
  let slug = string.lowercase(comp)
  case batteries.uikit_source(slug) {
    Error(_) -> {
      ffi.write_stderr("No such component. There are:\n")
      let _ = cmd_ui_list()
      1
    }
    Ok(src) -> {
      let css = dir <> "/public/ui.css"
      let _ = case ffi.file_exists(css), batteries.uikit_css() {
        False, Ok(text) -> create(css, text)
        _, _ -> 0
      }
      create(dir <> "/ui/components/" <> slug <> ".lyngl", src)
    }
  }
}

fn cmd_split_plan(dir: String) -> Int {
  let app_id = app.create(dir)
  let _ = app.boot(app_id)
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
            ffi.write_stdout(frame(answer))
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
      case string.trim(line), string.split_once(string.lowercase(line), ":") {
        "", _ if length == 0 -> read_message(0)
        "", _ -> {
          use text <- result.try(ffi.read_stdin_bytes(length))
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
