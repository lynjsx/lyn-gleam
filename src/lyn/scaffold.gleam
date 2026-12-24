//// What `lyngl new` writes: the folders and files of a project, the same in every Lyn port
//// (docs/project-structure.md).

import gleam/bool
import gleam/list
import gleam/result
import gleam/string
import lyn/batteries
import lyn/config
import lyn/crypto
import lyn/env
import lyn/exact
import lyn/ffi
import lyn/json.{JStr}
import lyn/source_file

/// The folders of priv/starters that make up a preset. Of two files with the same name the
/// later folder's counts.
const presets = [
  #("default", ["base", "account"]),
  #("minimal", ["base"]),
  #("api", ["base", "api"]),
  #("saas", ["base", "account", "saas"]),
]

/// Writes a new project into a folder that is empty, holds only `.git`, or isn't there.
/// Gives its files.
pub fn new_project(
  folder: String,
  framework: String,
  extension: String,
  preset: String,
) -> Result(List(String), String) {
  use <- bool.guard(
    ffi.file_exists(folder) && !ffi.is_dir(folder),
    Error(folder <> " is a file"),
  )
  let there =
    result.unwrap(ffi.list_dir(folder), [])
    |> list.filter(fn(name) { name != ".git" })
  use <- bool.guard(there != [], Error(folder <> " isn't empty"))
  use folders <- result.try(
    list.key_find(presets, preset)
    |> result.replace_error("There is no preset " <> preset),
  )
  let name = app_name(folder)
  use starter <- result.try(starter_files(folders, folder, name, extension))
  let files =
    [
      #("lyn.json", config.standard_file(name, extension)),
      #(".gitignore", gitignore),
      #("gleam.toml", gleam_toml(package_name(folder), framework)),
      #("database/migrations/.gitkeep", ""),
    ]
    |> list.append(starter)
    |> list.append(case manifest(framework) {
      Ok(text) -> [#("manifest.toml", text)]
      Error(_) -> []
    })
  use _ <- result.try(
    list.try_each(files, fn(f) {
      ffi.write_file_utf8(folder <> "/" <> f.0, f.1)
      |> result.map_error(fn(e) { folder <> "/" <> f.0 <> ": " <> e })
    }),
  )
  // (it holds the app's key: only its owner may read it)
  use _ <- result.map(
    env.write_private_file(folder <> "/.env", env_file(name))
    |> result.map_error(fn(e) { folder <> "/.env: " <> e }),
  )
  list.map(files, fn(f) { f.0 })
  |> list.append([".env"])
  |> list.sort(string.compare)
}

/// Whether apps of this preset start with /login and /register.
pub fn has_sign_in(preset: String) -> Bool {
  list.key_find(presets, preset)
  |> result.unwrap([])
  |> list.contains("account")
}

/// The files of a preset under their names in the app, filled in.
fn starter_files(
  folders: List(String),
  folder: String,
  name: String,
  extension: String,
) -> Result(List(#(String, String)), String) {
  let root = ffi.priv_dir() <> "/starters/"
  let found =
    list.fold(folders, [], fn(found, preset) {
      ffi.walk_files(root <> preset)
      |> list.fold(found, fn(found, file) {
        let place = exact.drop_start(file, exact.length(root <> preset) + 1)
        list.key_set(found, place, file)
      })
    })
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  use <- bool.guard(found == [], Error("The starters are missing: " <> root))
  let saas = list.contains(folders, "saas")
  use #(files, _) <- result.map(
    list.try_fold(found, #([], []), fn(done, entry) {
      let #(files, times) = done
      use text <- result.map(ffi.read_file_utf8(entry.1))
      let #(place, times) = target(entry.0, folder, extension, times)
      #([#(place, filled(text, name, saas)), ..files], times)
    }),
  )
  list.reverse(files)
}

/// `1_create_users.sql`, `2_create_projects.sql`: they get the time, in that order.
fn target(
  place: String,
  folder: String,
  extension: String,
  times: List(String),
) -> #(String, List(String)) {
  case exact.split_once(place, "database/migrations/") {
    Ok(#(_, numbered)) -> {
      let what = exact.drop_start(numbered, 2)
      let file = ffi.migration_time(times) <> "_" <> what
      #("database/migrations/" <> file, [file, ..times])
    }
    Error(_) if place == "test/app_test.gleam" -> #(
      "test/" <> package_name(folder) <> "_test.gleam",
      times,
    )
    Error(_) ->
      case source_file.is(place) {
        True -> #(
          source_file.without_extension(place) <> "." <> extension,
          times,
        )
        False -> #(place, times)
      }
  }
}

fn filled(text: String, name: String, saas: Bool) -> String {
  let #(links, modules, register) = case saas {
    True -> #(
      "      <p><a href=\"/projects\">Projects</a> · <a href=\"/settings\">Settings</a></p>\n",
      "import projects\n",
      "  projects.register()\n",
    )
    False -> #("", "", "")
  }
  exact.replace(text, "{{name}}", in_markup(name))
  |> exact.replace("{{links}}", links)
  |> exact.replace("{{modules}}", modules)
  |> exact.replace("{{register}}", register)
}

/// A folder's name can have anything in it: in the page's source it is a text, not code.
fn in_markup(name: String) -> String {
  case ffi.regex_match(name, "\\A[\\p{L}\\p{N} ]*\\z") {
    True -> name
    False -> "your new app"
  }
}

/// "my-shop" is "My Shop".
pub fn app_name(folder: String) -> String {
  let words =
    ffi.regex_replace_all(last_part(folder), "[-_.\\s\\x00-\\x1f\\x7f]+", " ")
    |> exact.split(" ")
    |> list.filter(fn(w) { w != "" })
    |> list.map(fn(w) {
      string.uppercase(exact.slice(w, 0, 1)) <> exact.drop_start(w, 1)
    })
  case words {
    [] -> "My App"
    _ -> string.join(words, " ")
  }
}

/// The name of the Gleam package: small letters, digits and `_`, a letter first.
pub fn package_name(folder: String) -> String {
  let plain =
    string.lowercase(last_part(folder))
    |> ffi.regex_replace_all("[^a-z0-9]+", "_")
    |> ffi.regex_replace_all("\\A[_0-9]+|_+\\z", "")
  case plain {
    "" -> "my_app"
    _ -> plain <> "_app"
  }
}

fn last_part(folder: String) -> String {
  config.strip_trailing_slash(folder)
  |> exact.split("/")
  |> list.last
  |> result.unwrap("")
}

const gitignore =
  ".env
.lyn-cache/
/build/
/dist/
/database/*.sqlite*
/storage/
erl_crash.dump
"

fn env_file(name: String) -> String {
  "# Settings of this computer: this file stays out of git. The environment comes before it.
APP_ENV=development
APP_NAME=\""
  <> exact.replace(name, "\"", "'")
  <> "\"
# Signs tokens and links. Another one for each server
APP_KEY="
  <> crypto.random_hex(32)
  <> "
# Another database than lyn.json's:
# DB_DSN=sqlite:/srv/data/app.sqlite
"
}

fn quoted(path: String) -> String {
  json.encode(JStr(path))
}

fn gleam_toml(package: String, framework: String) -> String {
  "name = \"" <> package <> "\"
version = \"1.0.0\"
target = \"erlang\"

[dependencies]
gleam_stdlib = \">= 1.0.0 and < 2.0.0\"
# On another computer: { git = \"https://github.com/lynjsx/lyn-gleam\", ref = \"v" <> batteries.version <> "\" }
lyn_gleam = { path = " <> quoted(framework) <> " }
"
}

/// The versions that this lyn-gleam was built with, so that the first build asks nobody.
fn manifest(framework: String) -> Result(String, Nil) {
  use text <- result.try(
    ffi.read_file_utf8(framework <> "/manifest.toml")
    |> result.replace_error(Nil),
  )
  use stdlib <- result.map(
    exact.split(text, "\n")
    |> list.find(string.starts_with(_, "  { name = \"gleam_stdlib\"")),
  )
  "# Do not manually edit this file, it is managed by Gleam.

packages = [
" <> stdlib <> "
  { name = \"lyn_gleam\", version = \"" <> batteries.version <> "\", build_tools = [\"gleam\"], requirements = [\"gleam_stdlib\"], source = \"local\", path = " <> quoted(
    framework,
  ) <> " },
]

[requirements]
gleam_stdlib = { version = \">= 1.0.0 and < 2.0.0\" }
lyn_gleam = { path = " <> quoted(framework) <> " }
"
}
