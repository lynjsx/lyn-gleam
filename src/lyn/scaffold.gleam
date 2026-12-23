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

/// Writes a new project into a folder that is empty or isn't there. Gives its files.
pub fn new_project(
  folder: String,
  framework: String,
  extension: String,
) -> Result(List(String), String) {
  use <- bool.guard(
    ffi.file_exists(folder) && !ffi.is_dir(folder),
    Error(folder <> " is a file"),
  )
  use <- bool.guard(
    result.unwrap(ffi.list_dir(folder), []) != [],
    Error(folder <> " isn't empty"),
  )
  let name = app_name(folder)
  let files =
    list.append(
      [
        #("lyn.json", config.standard_file(name, extension)),
        #(".gitignore", gitignore),
        #("gleam.toml", gleam_toml(package_name(folder), framework)),
        #("src/boot.gleam", boot),
        #("ui/pages/layout." <> extension, layout),
        #("ui/pages/index." <> extension, index),
        #("ui/components/greeter." <> extension, greeter),
        #("public/app.css", css),
        #("test/" <> package_name(folder) <> "_test.gleam", app_test),
        #("database/migrations/.gitkeep", ""),
      ],
      case manifest(framework) {
        Ok(text) -> [#("manifest.toml", text)]
        Error(_) -> []
      },
    )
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

const boot =
  "//// Runs when the app starts, before the first request (lyn.json's \"bootstrap\").

import lyn/app
import lyn/http
import lyn/json.{JBool, JObj}
import lyn/rpc

/// The database of lyn.json opens by itself on the first query. What else an app needs
/// from the start belongs here: endpoints, sign-in, jobs, permissions.
pub fn boot(app_id: String, _project_dir: String) -> Nil {
  let open = rpc.empty_attrs()
  app.add_endpoint(app_id, \"GET\", \"/api/health\", \"health\", open, [], health)
}

fn health(_req, _params) -> http.Response {
  http.response_json(JObj([#(\"ok\", JBool(True))]), 200)
}
"

const app_test =
  "//// `lyngl test` runs this program. When a check in it fails, so do the tests.

import gleam/io
import gleam/string
import lyn/app
import lyn/json.{JStr}
import lyn/testing

pub fn main() -> Nil {
  let id = app.create(\".\")
  let assert Ok(_) = app.boot(id)
  let visitor = testing.client(id)

  let home = testing.get(visitor, \"/\")
  assert home.status == 200
  assert string.contains(testing.body_str(home), \"Hello from Lyn\")

  // A server function, as a page calls it
  let answer = testing.rpc_result(visitor, \"greet\", [JStr(\"Ann\")])
  assert answer == JStr(\"Hello, Ann!\")

  io.println(\"The tests passed\")
}
"

const css =
  "body { font-family: system-ui, sans-serif; max-width: 40rem; margin: 3rem auto; padding: 0 1rem }
"

const layout =
  "module app/pages

pub fn Layout(children: String = \"\") {
  Page.head(\"<link rel=\\\"stylesheet\\\" href=\\\"/app.css\\\">\")

  return <main>{children}</main>
}
"

const index =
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
"

const greeter =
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
"
