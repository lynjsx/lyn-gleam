//// `lyn.json`: the project's settings, the same keys in every Lyn port
//// (docs/project-structure.md).
////
//// A key with a wrong value is named once and its default is used; the other keys still
//// count. Only what the app can't run without stops it: a file that isn't JSON, a wrong
//// `sources`, a wrong `bootstrap`. Older keys and folders are still read, with one line
//// that names the new one.

import gleam/bool
import gleam/list
import gleam/result
import gleam/string
import lyn/env
import lyn/exact
import lyn/ffi
import lyn/json.{type JVal, JArr, JBool, JInt, JNull, JObj, JStr}
import lyn/source_file

pub type ProjectConfig {
  ProjectConfig(
    root_dir: String,
    /// The app's name, "" without one.
    name: String,
    sources: List(String),
    /// "" for none.
    pages_dir: String,
    components_dir: String,
    /// What the generators write: "lyngl" or "lgleam". Both are read, side by side.
    extension: String,
    public_dir: String,
    cache_dir: String,
    /// "spa" or "mpa".
    navigation: String,
    /// The Gleam file that runs first ("src/boot.gleam"), "" for none.
    bootstrap: String,
    /// The SQLite file used when the bootstrap connects no database, "" for none.
    database: String,
    migrations_dir: String,
    port: Int,
    /// Keys with a wrong value, whose default is used.
    problems: List(String),
    /// Why the app can't start.
    stops: List(String),
  )
}

/// Reads `lyn.json` in a folder. Problems and older names are said once on standard error.
pub fn load(folder: String) -> ProjectConfig {
  let root = strip_trailing_slash(folder)
  let #(raw, broken) = case read_settings(root <> "/lyn.json") {
    Ok(v) -> #(v, [])
    Error(problem) -> #(JObj([]), [problem])
  }
  let is_dir = fn(name) { ffi.is_dir(root <> "/" <> name) }

  let name = case json.get(raw, "name"), json.get(raw, "title") {
    JNull, JNull -> Good("")
    JNull, title -> {
      env.notice("lyn.json: \"title\" is now \"name\"")
      app_name("title", title)
    }
    name, _ -> app_name("name", name)
  }
  let sources = case json.get(raw, "sources") {
    JNull -> Good(default_sources(root))
    // (as in ports with namespaces: folder → namespace)
    JObj([_, ..] as pairs) ->
      Good(list.map(pairs, fn(p) { strip_trailing_slash(p.0) }))
    JStr(s) if s != "" -> Good([strip_trailing_slash(s)])
    JArr([_, ..] as items) ->
      case list.try_map(items, folder_name) {
        Ok(folders) -> Good(folders)
        Error(_) -> Wrong("sources", "a list of folders, like [\"ui\"]", [])
      }
    _ -> Wrong("sources", "a list of folders, like [\"ui\"]", [])
  }
  let pages = case json.get(raw, "pages") {
    JBool(False) -> Good("")
    _ -> text_key(raw, "pages", "ui/pages")
  }
  let navigation = case json.get(raw, "navigation") {
    JNull | JStr("spa") -> Good("spa")
    JStr("mpa") | JStr("ssr") -> Good("mpa")
    _ -> Wrong("navigation", "\"spa\" or \"mpa\"", "spa")
  }
  let migrations = case json.get(raw, "migrations") {
    JNull -> {
      let old = is_dir("migrations") && !is_dir("database/migrations")
      use <- bool.guard(!old, Good("database/migrations"))
      env.notice(
        "The migrations folder is now database/migrations (migrations/ is still read)",
      )
      Good("migrations")
    }
    _ -> text_key(raw, "migrations", "database/migrations")
  }
  let port = case json.get(raw, "port") {
    JNull -> Good(8080)
    // (0: any free port)
    JInt(n) if n >= 0 && n <= 65_535 -> Good(n)
    _ -> Wrong("port", "a port number (1 to 65535)", 8080)
  }
  let bootstrap = bootstrap_key(root, raw)
  let components = text_key(raw, "components", "ui/components")
  let extension = case json.get(raw, "extension") {
    JNull -> Good(source_file.default)
    JStr(e) ->
      case list.contains(source_file.extensions, e) {
        True -> Good(e)
        False -> wrong_extension()
      }
    _ -> wrong_extension()
  }
  let public = text_key(raw, "public", "public")
  let cache = text_key(raw, "cache", ".lyn-cache")
  let database = text_key(raw, "database", "")

  let problems =
    list.filter_map(
      [
        problem(name),
        problem(pages),
        problem(components),
        problem(extension),
        problem(public),
        problem(cache),
        problem(navigation),
        problem(database),
        problem(migrations),
        problem(port),
      ],
      fn(p) { p },
    )
  let stops =
    list.append(
      broken,
      list.filter_map([problem(sources), problem(bootstrap)], fn(p) { p }),
    )
  list.each(problems, fn(p) { env.notice(p <> " (the default is used)") })
  ProjectConfig(
    root_dir: root,
    name: value(name),
    sources: value(sources),
    pages_dir: value(pages),
    components_dir: value(components),
    extension: value(extension),
    public_dir: value(public),
    cache_dir: value(cache),
    navigation: value(navigation),
    bootstrap: value(bootstrap),
    database: value(database),
    migrations_dir: value(migrations),
    port: value(port),
    problems: problems,
    stops: stops,
  )
}

/// What is wrong with lyn.json, or Nil. `check` and `build` fail until it is right.
pub fn check(cfg: ProjectConfig) -> Result(Nil, List(String)) {
  case list.append(cfg.stops, cfg.problems) {
    [] -> Ok(Nil)
    problems -> Error(problems)
  }
}

/// A key's value, or what it should have been and what is used instead.
type Key(a) {
  Good(a)
  Wrong(key: String, wanted: String, instead: a)
}

fn value(key: Key(a)) -> a {
  case key {
    Good(v) -> v
    Wrong(instead: v, ..) -> v
  }
}

fn problem(key: Key(a)) -> Result(String, Nil) {
  case key {
    Good(_) -> Error(Nil)
    Wrong(key: k, wanted: w, ..) ->
      Ok("lyn.json: \"" <> k <> "\" must be " <> w)
  }
}

/// A key that names a folder, a file or a word. Left out or null, it is the default.
fn text_key(raw: JVal, key: String, default: String) -> Key(String) {
  case json.get(raw, key) {
    JNull -> Good(default)
    JStr(s) ->
      case string.trim(s) == "" || exact.contains(s, "\u{0000}") {
        True -> Wrong(key, "a text that isn't empty", default)
        False -> Good(strip_trailing_slash(s))
      }
    _ -> Wrong(key, "a text", default)
  }
}

fn wrong_extension() -> Key(String) {
  Wrong("extension", "\"lyngl\" or \"lgleam\"", source_file.default)
}

fn app_name(key: String, v: JVal) -> Key(String) {
  case v {
    JStr(s) ->
      case string.trim(s) {
        "" -> Wrong(key, "the app's name", "")
        name -> Good(name)
      }
    _ -> Wrong(key, "the app's name, a text", "")
  }
}

fn folder_name(v: JVal) -> Result(String, Nil) {
  case v {
    JStr(s) if s != "" -> Ok(strip_trailing_slash(s))
    _ -> Error(Nil)
  }
}

fn default_sources(root: String) -> List(String) {
  // source files in src/ are read as they were before ui/ was the only default
  case has_sources(root <> "/src") {
    True -> ["ui", "src"]
    False -> ["ui"]
  }
}

fn has_sources(dir: String) -> Bool {
  result.unwrap(ffi.list_dir(dir), [])
  |> list.any(fn(name) {
    source_file.is(name) || has_sources(dir <> "/" <> name)
  })
}

fn bootstrap_key(root: String, raw: JVal) -> Key(String) {
  let wanted =
    "the path of a Gleam file in src/, like \"src/boot.gleam\" (Gleam compiles only what is there)"
  let old = json.get(raw, "boot_module")
  case old {
    JNull -> Nil
    _ ->
      env.notice(
        "lyn.json: \"boot_module\": \"my_app\" is now \"bootstrap\": \"src/my_app.gleam\"",
      )
  }
  case json.get(raw, "bootstrap"), old {
    JStr(path), _ ->
      case ffi.regex_match(path, "\\Asrc/[a-z0-9_/]+\\.gleam\\z") {
        True -> Good(path)
        False -> Wrong("bootstrap", wanted, "")
      }
    JNull, JStr("") -> Good("")
    JNull, JStr(module) ->
      case ffi.regex_match(module, "\\A[a-z][a-z0-9_]*(?:[/@][a-z0-9_]+)*\\z") {
        True -> Good("src/" <> exact.replace(module, "@", "/") <> ".gleam")
        False -> Wrong("boot_module", "the name of a Gleam module", "")
      }
    JNull, JNull ->
      // The standard place, also when lyn.json doesn't name it
      case ffi.is_file(root <> "/src/boot.gleam") {
        True -> Good("src/boot.gleam")
        False -> Good("")
      }
    JNull, _ -> Wrong("boot_module", "the name of a Gleam module", "")
    _, _ -> Wrong("bootstrap", wanted, "")
  }
}

/// The settings: none when there is no lyn.json; an error naming the file when it isn't
/// a JSON object.
fn read_settings(path: String) -> Result(JVal, String) {
  use <- bool.guard(!ffi.file_exists(path), Ok(JObj([])))
  use bytes <- result.try(
    ffi.read_file_bin(path)
    |> result.map_error(fn(e) { path <> " can't be read: " <> e }),
  )
  // (Windows editors may start the file with a byte order mark)
  let bytes = case bytes {
    <<0xEF, 0xBB, 0xBF, rest:bytes>> -> rest
    _ -> bytes
  }
  let parsed = case ffi.utf8_from_bin(bytes) {
    Ok(text) -> json.parse(text)
    Error(e) -> Error(e)
  }
  case parsed {
    Ok(JObj(_) as v) -> Ok(v)
    Ok(_) | Error(_) ->
      Error(
        path
        <> " isn't a JSON object. Fix it, or remove it to use the defaults (see docs/project-structure.md)"
        <> case parsed {
          Error(e) -> ": " <> e
          _ -> ""
        },
      )
  }
}

pub fn strip_trailing_slash(s: String) -> String {
  case exact.length(s) > 1 && string.ends_with(s, "/") {
    True -> strip_trailing_slash(exact.drop_end(s, 1))
    False -> s
  }
}

/// A path in lyn.json: from the project's folder, unless it is absolute.
pub fn resolve(root: String, path: String) -> String {
  case path, string.starts_with(path, "/") {
    "", _ -> ""
    _, True -> path
    _, False -> root <> "/" <> path
  }
}

/// The Erlang name of a Gleam file's module: "src/shop/boot.gleam" is `shop@boot`.
pub fn module_of(file: String) -> String {
  file
  |> exact.drop_start(4)
  |> exact.drop_end(6)
  |> exact.replace("/", "@")
}

/// The default title of the Admin Console.
pub fn admin_title(cfg: ProjectConfig) -> String {
  case cfg.name {
    "" -> "Lyn Admin"
    name -> name <> " Admin"
  }
}

/// lyn.json as `lyngl new` writes it.
pub fn standard_file(name: String, extension: String) -> String {
  "{
  \"name\": " <> json.encode(JStr(name)) <> ",
  \"sources\": [\"ui\"],
  \"pages\": \"ui/pages\",
  \"components\": \"ui/components\",
  \"extension\": \"" <> extension <> "\",
  \"public\": \"public\",
  \"cache\": \".lyn-cache\",
  \"navigation\": \"spa\",
  \"bootstrap\": \"src/boot.gleam\",
  \"database\": \"database/app.sqlite\",
  \"migrations\": \"database/migrations\",
  \"port\": 8080
}
"
}
