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

/// What a command takes besides its options: a word, and maybe the app's folder after it.
type Takes {
  /// The app's folder.
  Folder
  /// A name, then the app's folder.
  Name
  /// The folder of the new app.
  NewFolder
  /// Any number of names, then the app's folder.
  Names
  Nothing
}

/// An option stands alone, or has a value.
type Option {
  Switch(String)
  Value(String)
}

fn commands() -> List(#(String, #(Takes, List(Option)))) {
  let serve = #(Folder, [Value("--host"), Value("--port")])
  [
    #(
      "new",
      #(NewFolder, [
        Value("--ext"),
        Value("--preset"),
        Switch("--minimal"),
        Switch("--api"),
        Switch("--saas"),
      ]),
    ),
    #("check", #(Folder, [])),
    #("list", #(Folder, [])),
    #("build", #(Folder, [])),
    #("serve", serve),
    #("dev", serve),
    #("migrate", #(Folder, [])),
    #("migrate:rollback", #(Folder, [])),
    #("migrate:status", #(Folder, [])),
    #("queue:status", #(Folder, [])),
    #("queue:failed", #(Folder, [])),
    #("queue:work", #(Folder, [Value("--queue"), Switch("--once")])),
    #("schedule:list", #(Folder, [])),
    #("schedule:run", #(Folder, [Switch("--all")])),
    #("schedule:work", #(Folder, [])),
    #("make:page", #(Name, [])),
    #("make:component", #(Name, [])),
    #("make:migration", #(Name, [])),
    #("make:model", #(Name, [])),
    #(
      "make:crud",
      #(Names, [
        Value("--fields"),
        Switch("--virtual"),
        Switch("--auth"),
        Switch("--public"),
        Switch("--force"),
      ]),
    ),
    #("ui:list", #(Folder, [])),
    #("ui:init", #(Folder, [])),
    #("ui:add", #(Names, [Switch("--all"), Switch("--force")])),
    #(
      "ui:export",
      #(Name, [
        Value("--name"),
        Value("--version"),
        Value("--author"),
        Value("--description"),
        Value("--tags"),
        Value("--out"),
      ]),
    ),
    #("ui:install", #(Name, [Switch("--force")])),
    #("split:plan", #(Folder, [])),
    #("service:keygen", #(Nothing, [])),
    #("test", #(Folder, [])),
    #("version", #(Nothing, [])),
  ]
}

fn read_args(
  args: List(String),
  allowed: List(Option),
  read: Args,
) -> Result(Args, String) {
  let flag = fn(name, value, rest) {
    read_args(
      rest,
      allowed,
      Args(..read, flags: [#(name, value), ..read.flags]),
    )
  }
  case args {
    [] -> Ok(Args(..read, words: list.reverse(read.words)))
    [a, ..rest] ->
      case string.starts_with(a, "-") && a != "-" {
        False ->
          read_args(rest, allowed, Args(..read, words: [a, ..read.words]))
        True -> {
          let #(name, given) = case exact.split_once(a, "=") {
            Ok(#(name, value)) -> #(name, Ok(value))
            Error(_) -> #(a, Error(Nil))
          }
          let name = case name {
            "-p" -> "--port"
            _ -> name
          }
          case
            list.find(allowed, fn(o) { option_name(o) == name }),
            given,
            rest
          {
            Error(_), _, _ -> Error(name)
            Ok(_), Ok(value), _ -> flag(name, value, rest)
            Ok(Switch(_)), _, _ -> flag(name, "true", rest)
            Ok(Value(_)), _, [value, ..rest] -> flag(name, value, rest)
            Ok(Value(_)), _, [] -> flag(name, "", rest)
          }
        }
      }
  }
}

fn option_name(option: Option) -> String {
  case option {
    Switch(name) | Value(name) -> name
  }
}

fn flag(args: Args, name: String, default: String) -> String {
  list.key_find(args.flags, name) |> result.unwrap(default)
}

fn has(args: Args, name: String) -> Bool {
  flag(args, name, "false") != "false"
}

pub fn run(args: List(String)) -> Int {
  let #(command, rest) = case args {
    [] -> #("help", [])
    ["--version", ..] | ["-v", ..] -> #("version", [])
    ["-h", ..] | ["--help", ..] -> #("help", [])
    [first, ..rest] -> #(first, rest)
  }
  let helps = list.contains(rest, "--help") || list.contains(rest, "-h")
  case command, list.key_find(commands(), command) {
    "help", _ -> print_help()
    "lsp", _ -> cmd_lsp()
    _, Error(_) ->
      wrong("There is no command " <> command <> " (see " <> me() <> " help)")
    _, Ok(_) if helps -> print_help()
    _, Ok(#(takes, options)) ->
      case read_args(rest, options, Args([], [])) {
        Error(option) -> wrong(no_option(command, option, options))
        Ok(a) -> run_command(command, takes, a)
      }
  }
}

fn no_option(command: String, option: String, options: List(Option)) -> String {
  "There is no option "
  <> option
  <> " for "
  <> command
  <> case options {
    [] -> ", it has none"
    _ -> "; it has " <> string.join(list.map(options, option_name), ", ")
  }
  <> " (see "
  <> me()
  <> " help)"
}

/// The words of a command: names, and the app's folder.
fn run_command(command: String, takes: Takes, a: Args) -> Int {
  case takes, a.words {
    NewFolder, [folder] -> cmd_new(folder, a)
    NewFolder, [] ->
      wrong("Say how the folder is called: " <> me() <> " new my-app")
    Name, [] | Names, [] if command != "ui:add" ->
      wrong(command <> " needs a name (see " <> me() <> " help)")
    Folder, [] -> in_folder(command, ffi.cwd(), a)
    Folder, [dir] -> in_folder(command, dir, a)
    Nothing, [] -> alone(command)
    Name, [name] -> with_name(command, name, ffi.cwd(), a)
    Name, [name, dir] -> with_name(command, name, dir, a)
    Names, words -> {
      // (`make:crud Tea name:string shop`: the last one is the app's folder if there is one,
      // or if it is a path)
      let last = result.unwrap(list.last(words), "")
      let #(names, dir) = case
        list.length(words) > 1 || command == "ui:add",
        ffi.is_dir(last) || string.contains(last, "/")
      {
        True, True -> #(list.take(words, list.length(words) - 1), last)
        _, _ -> #(words, ffi.cwd())
      }
      case command, names {
        "make:crud", [name, ..fields] -> cmd_make_crud(name, fields, a, dir)
        _, _ -> cmd_ui_add(names, a, dir)
      }
    }
    _, words ->
      wrong(
        command
        <> " takes less than this: "
        <> string.join(words, " ")
        <> " (see "
        <> me()
        <> " help)",
      )
  }
}

fn alone(command: String) -> Int {
  case command {
    "service:keygen" -> cmd_service_keygen()
    _ -> {
      io.println("lyn-gleam " <> batteries.version)
      0
    }
  }
}

fn in_folder(command: String, dir: String, a: Args) -> Int {
  case command {
    "ui:list" | "ui:init" -> cmd_ui_list()
    _ -> {
      use dir <- app_folder(dir)
      case command {
        "check" -> cmd_check(dir)
        "list" -> cmd_list(dir)
        "build" -> cmd_build(dir)
        "serve" -> cmd_serve(a, dir, False)
        "dev" -> cmd_serve(a, dir, True)
        "migrate" -> cmd_migrate(dir, False)
        "migrate:rollback" -> cmd_migrate(dir, True)
        "migrate:status" -> cmd_migrate_status(dir)
        "queue:status" -> cmd_queue_status(dir)
        "queue:failed" -> cmd_queue_failed(dir)
        "queue:work" -> cmd_queue_work(a, dir)
        "schedule:list" -> cmd_schedule_list(dir)
        "schedule:run" -> cmd_schedule_run(a, dir)
        "schedule:work" -> cmd_schedule_work(dir)
        "split:plan" -> cmd_split_plan(dir)
        _ -> cmd_test(dir)
      }
    }
  }
}

fn with_name(command: String, name: String, dir: String, a: Args) -> Int {
  case command {
    "ui:export" -> cmd_ui_export(name, a)
    _ -> {
      use dir <- app_folder(dir)
      case command {
        "make:page" -> cmd_make_page(name, dir)
        "make:component" -> cmd_make_component(name, dir)
        "make:migration" -> cmd_make_migration(name, dir)
        "make:model" -> cmd_make_model(name, dir)
        _ -> cmd_ui_install(name, a, dir)
      }
    }
  }
}

/// The app's folder: the one that was named or the command was typed in, or the nearest
/// above it with a lyn.json. (An app may have no lyn.json: then its folder has ui/.)
fn app_folder(dir: String, run: fn(String) -> Int) -> Int {
  use <- bool.lazy_guard(!ffi.is_dir(dir), fn() {
    wrong("There is no folder " <> dir)
  })
  use <- bool.lazy_guard(is_app(dir), fn() { run(dir) })
  let full = ffi.realpath(dir)
  case above(full) {
    Ok(folder) -> run(folder)
    Error(_) ->
      wrong(
        "There is no lyn.json in "
        <> full
        <> " or above: "
        <> me()
        <> " new my-app makes an app",
      )
  }
}

fn is_app(dir: String) -> Bool {
  ffi.is_file(dir <> "/lyn.json") || ffi.is_dir(dir <> "/ui")
}

fn above(dir: String) -> Result(String, Nil) {
  let up = ffi.regex_replace_all(dir, "/[^/]*\\z", "")
  case up == dir || up == "", ffi.is_file(up <> "/lyn.json") {
    True, _ -> Error(Nil)
    _, True -> Ok(up)
    _, False -> above(up)
  }
}

/// This program as a person types it: its name when that is this program, else its path
/// (bin/lyngl says which).
fn me() -> String {
  case ffi.env_get("LYN_COMMAND") {
    Ok(set) if set != "" -> shell_word(set)
    _ -> "lyngl"
  }
}

/// One word for a shell.
fn shell_word(text: String) -> String {
  case ffi.regex_match(text, "\\A[A-Za-z0-9_./:@%+,=-]+\\z") {
    True -> text
    False -> "'" <> exact.replace(text, "'", "'\\''") <> "'"
  }
}

fn print_help() -> Int {
  io.println(
    "lyngl: the command line of lyn-gleam

  new <folder>                a new project with sign-in: pages, a component, a server function
      --minimal: one page; --api: a JSON API; --saas: projects and settings as well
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
  queue:failed [folder]       the jobs that failed, and why
  schedule:work [folder]      run the scheduled tasks at their times until stopped
  schedule:run [folder]       run those of this minute (for cron); --all: every task
  schedule:list [folder]      the scheduled tasks
  make:page Name [folder]     ui/pages/name.lyngl
  make:component Name         ui/components/name.lyngl
  make:crud Name              a page to list, search, add, change and delete the rows,
                              for accounts with its permission
      --fields title:string,price:float,done:bool   of a table that isn't there yet
      --public: for everybody; --auth: signed-in people only (they are anyway)
      --virtual: one long list; --force: write it again
  make:migration name         database/migrations/<time>_name.sql
  make:model Name             src/models/name.gleam
  ui:list                     components to copy into your project
  ui:add Name                 copies one, or several; --all: every one
      --force: also over those that are there
  ui:export <file>            a component as a file for other projects
      --name, --version, --author, --description, --tags a,b, --out file
  ui:install <file>           installs such a file; --force
  split:plan [folder]         which server functions belong to which service
  service:keygen              a key pair for calls between services
  lsp                         editor server (errors while you type)
  test [folder]               gleam test
  version, help",
  )
  0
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

fn cmd_new(dir: String, a: Args) -> Int {
  let extension = flag(a, "--ext", source_file.default)
  let presets =
    list.filter(["minimal", "api", "saas"], fn(p) { has(a, "--" <> p) })
    |> list.append(case flag(a, "--preset", "") {
      "" -> []
      preset -> [preset]
    })
    |> list.unique
  use <- bool.lazy_guard(
    !list.contains(source_file.extensions, extension),
    fn() { wrong("--ext must be lyngl or lgleam") },
  )
  let known = ["default", "minimal", "api", "saas"]
  case presets {
    [] -> make_app(dir, extension, "default")
    [preset] ->
      case list.contains(known, preset) {
        True -> make_app(dir, extension, preset)
        False ->
          wrong(
            "There is no preset "
            <> preset
            <> "; there are "
            <> string.join(known, ", "),
          )
      }
    _ -> wrong("Take one preset: " <> string.join(presets, " or "))
  }
}

fn make_app(dir: String, extension: String, preset: String) -> Int {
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
  case scaffold.new_project(root, framework, extension, preset) {
    Error(e) -> wrong(e)
    Ok(files) -> {
      io.println("Made " <> root)
      list.each(files, fn(f) { io.println("  " <> f) })
      let address = "http://127.0.0.1:8080"
      io.println(
        "\nNext:\n  cd "
        <> shell_word(dir)
        <> case preset {
          "minimal" -> ""
          _ -> "\n  " <> me() <> " migrate"
        }
        <> "\n  "
        <> me()
        <> " dev\n\nThe app: "
        <> address
        <> case scaffold.has_sign_in(preset) {
          True -> " (sign up at " <> address <> "/register)"
          False -> ""
        }
        <> "\nStudio:  "
        <> address
        <> "/_lyn/studio",
      )
      0
    }
  }
}

/// The project in a folder, when the folder is there and lyn.json is right.
fn with_project(dir: String, run: fn(ProjectConfig) -> Int) -> Int {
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
  let host = flag(args, "--host", "127.0.0.1")
  let app_id = app.create(dir)
  let cfg = app.config(app_id)
  let given = flag(args, "--port", "")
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
    Error(e) ->
      wrong(
        "The server didn't start: "
        <> e
        <> case string.contains(e, "address already in use") {
          True ->
            ". Something runs there already: stop it, or take another port with --port "
            <> int.to_string(port % 65_535 + 1)
          False -> ""
        },
      )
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

fn cmd_queue_failed(dir: String) -> Int {
  use _ <- with_db(dir)
  case batteries.queue_failed_jobs(50) {
    Error(e) -> wrong(e)
    Ok([]) -> {
      io.println("No failed jobs")
      0
    }
    Ok(jobs) -> {
      list.each(jobs, fn(job) {
        io.println(
          json.get_str(job, "id", "")
          <> "  "
          <> json.get_str(job, "queue", "")
          <> "  "
          <> json.get_str(job, "name", "")
          <> " (attempts: "
          <> json.get_str(job, "attempts", "")
          <> "): "
          <> json.get_str(job, "error_message", ""),
        )
      })
      0
    }
  }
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
  case batteries.schedule_list() {
    [] -> io.println("No scheduled tasks")
    _ -> Nil
  }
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
    True -> #(batteries.schedule_runs_all(), "No scheduled tasks")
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

fn cmd_make_crud(
  name: String,
  words: List(String),
  args: Args,
  dir: String,
) -> Int {
  use dir <- app_folder(dir)
  use cfg <- with_project(dir)
  // (the app itself may connect its database; one that doesn't build yet has none)
  let app_id = app.create(dir)
  let _ = app.boot(app_id)
  let given = flag(args, "--fields", "")
  let options =
    crud.Options(
      fields: string.join([given, ..words], ","),
      virtual: has(args, "--virtual"),
      auth: has(args, "--auth"),
      public: has(args, "--public"),
      overwrite: has(args, "--force"),
    )
  let done = case crud.generate(name, cfg, options), given, words {
    Error("There is no table" <> _), "", [] ->
      crud.generate(name, cfg, crud.Options(..options, fields: "name:string"))
    done, _, _ -> done
  }
  case done {
    Error(e) -> wrong(e)
    Ok(page) -> {
      made(page.path)
      let address = "http://127.0.0.1:" <> int.to_string(cfg.port)
      let step = fn(command) { "  " <> me() <> " " <> command <> "\n" }
      case page.migration {
        Some(file) -> {
          made(file)
          io.println(
            "\nNext:\n"
            <> step("migrate")
            <> step("dev")
            <> "Then open "
            <> address
            <> page.route,
          )
        }
        None ->
          io.println(
            "\nNext:\n" <> step("dev") <> "Then open " <> address <> page.route,
          )
      }
      io.println(who_may_open(page, address, cfg))
      0
    }
  }
}

/// Who may open a page of make:crud, and the way in.
fn who_may_open(
  page: crud.Written,
  address: String,
  cfg: ProjectConfig,
) -> String {
  use <- bool.guard(
    page.permission == "",
    "Everybody may open the page and change its rows, also signed out (--public).",
  )
  let pages = config.resolve(cfg.root_dir, cfg.pages_dir)
  let has_page = fn(name) { result.is_ok(source_file.existing(pages, name)) }
  "Only accounts with the permission "
  <> page.permission
  <> " may open the page and call its functions.\n"
  <> case has_page("register"), has_page("login") {
    False, False ->
      "This app has no page /login yet: make one (`"
      <> me()
      <> " new` without --minimal starts with one), or make the page again with --public --force, open to everybody."
    registers, _ ->
      "The way in: "
      <> case registers {
        True -> "sign up at " <> address <> "/register"
        False -> "sign in at " <> address <> "/login"
      }
      <> ", then give your account the role admin in Studio ("
      <> address
      <> "/_lyn/studio, Database, SQL Runner, with \"Allow write queries\" ticked):\n  UPDATE users SET role = 'admin' WHERE email = 'you@example.com'"
      // (accounts are for admins: no line that opens them to everybody who signs up)
      <> case string.lowercase(page.table) {
        "users" -> ""
        _ ->
          "\nOr let everybody who signs up in: in src/boot.gleam, the role member gets the permission:\n  permissions.define_role(\"member\", [\""
          <> page.permission
          <> "\"])"
      }
  }
}

fn cmd_make_migration(name: String, dir: String) -> Int {
  use slug <- named(name)
  use cfg <- with_project(dir)
  create(
    config.resolve(cfg.root_dir, cfg.migrations_dir)
      <> "/"
      <> crud.migration_name(
      config.resolve(cfg.root_dir, cfg.migrations_dir),
      slug,
    ),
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

fn cmd_ui_add(names: List(String), args: Args, dir: String) -> Int {
  use dir <- app_folder(dir)
  use cfg <- with_project(dir)
  let force = has(args, "--force")
  let names = case has(args, "--all") {
    False -> names
    True ->
      list.map(ui_kit.catalog(), fn(c) { c.name })
      |> list.filter(fn(name) { force || !ui_kit.is_installed(cfg, name) })
  }
  case names, has(args, "--all") {
    [], True -> {
      io.println("Every component is there already (--force writes them again)")
      0
    }
    [], False ->
      wrong("Say which component, or --all: " <> me() <> " ui:list shows them")
    _, _ ->
      list.fold(names, 0, fn(code, name) {
        case ui_kit.add(name, cfg, force) {
          Ok(path) -> int.max(code, made(path))
          Error(e) -> wrong(e)
        }
      })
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
