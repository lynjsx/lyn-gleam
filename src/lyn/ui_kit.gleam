//// Components for Studio's "UI & Generator" tab and `lyngl ui:add`:
////
//// - `catalog`, `add`: the kit's own (priv/kit), copied into the project's components folder
//// - `export`, `install`: `lyn-ui/v1` bundles, a component file as JSON that another
////   project installs
//// - `remote_list`, `remote_preview`, `remote_install`: components of a GitHub repository
////   (`registry.json` at its root, or folders `components/<Name>/component/…`), installed
////   from the commit that was looked at and recorded with their SHA-256 in lyn-ui.lock.json
////
//// A component takes the module of the components folder (`ui/components`) when it is
//// installed, and has to compile as a part of the project before its file is written.

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/order
import gleam/result
import gleam/string
import lyn/config.{type ProjectConfig}
import lyn/dev_json
import lyn/exact
import lyn/ffi
import lyn/graph
import lyn/html
import lyn/json.{type JVal, JArr, JBool, JInt, JNull, JObj, JStr}
import lyn/lang
import lyn/port_info
import lyn/project
import lyn/source_file

pub type KitPart {
  KitPart(
    name: String,
    file: String,
    category: String,
    description: String,
    tags: List(String),
  )
}

const schema = "lyn-ui/v1"

const bundle_ext = ".lyn-ui.json"

const lock_file = "lyn-ui.lock.json"

const max_download = 5_242_880

/// The largest component that is installed.
const max_source = 200_000

const list_seconds = 300

pub fn catalog() -> List(KitPart) {
  [
    KitPart("Badge", "badge", "Display", "A small label in one of four tones", [
      "label", "status",
    ]),
    KitPart("Card", "card", "Layout", "A box with a title", ["box", "panel"]),
    KitPart(
      "CrudPanel",
      "crudpanel",
      "CRUD",
      "Rows with a form to add and change them, kept in the page",
      ["crud", "table", "form", "admin"],
    ),
    KitPart(
      "DataTable",
      "datatable",
      "Data",
      "Rows that can be searched, sorted, selected and paged",
      ["table", "list", "sort", "search", "pagination"],
    ),
    KitPart("Modal", "modal", "Overlay", "A dialog over the page", [
      "dialog", "overlay",
    ]),
    KitPart(
      "Pagination",
      "pagination",
      "Navigation",
      "Links to the pages of a list",
      ["pagination", "navigation", "ssr", "spa"],
    ),
    KitPart("Progress", "progress", "Display", "A bar for a job or an upload", [
      "bar", "job", "upload",
    ]),
    KitPart("Toast", "toast", "Feedback", "A note that any component can show", [
      "note",
      "message",
      "context",
    ]),
    KitPart(
      "VirtualList",
      "virtuallist",
      "Data",
      "Ten thousand rows and more: only those in view are in the page",
      ["virtual", "list", "performance", "scroll"],
    ),
  ]
}

pub fn components_dir(cfg: ProjectConfig) -> String {
  config.resolve(cfg.root_dir, cfg.components_dir)
}

/// The module of what is installed: the folder's own name, `ui/components`.
pub fn components_module(cfg: ProjectConfig) -> String {
  let clean =
    exact.split(cfg.components_dir, "/")
    |> list.map(fn(part) {
      ffi.regex_replace_all(string.lowercase(part), "[^a-z0-9_]+", "_")
    })
    |> list.filter(fn(part) { ffi.regex_match(part, "^[a-z_]") })
    |> string.join("/")
  case clean {
    "" -> "components"
    _ -> clean
  }
}

pub fn kit_part(name: String) -> Result(KitPart, Nil) {
  let wanted = string.lowercase(string.trim(name))
  list.find(catalog(), fn(c) { string.lowercase(c.name) == wanted })
}

/// Whether the project has a file for this component.
pub fn is_installed(cfg: ProjectConfig, name: String) -> Bool {
  let there = fn(file) {
    result.is_ok(source_file.existing(components_dir(cfg), file))
  }
  case kit_part(name), file_name(name) {
    Ok(part), _ -> there(part.file)
    _, Ok(file) -> there(file)
    _, _ -> False
  }
}

/// Copies a component of the kit into the project, with the kit's stylesheet if the public
/// folder has none yet. Gives the component's file.
pub fn add(
  name: String,
  cfg: ProjectConfig,
  overwrite: Bool,
) -> Result(String, String) {
  case kit_part(name) {
    Error(_) ->
      Error(
        "Unknown UI component '"
        <> name
        <> "'. Available: "
        <> string.join(list.map(catalog(), fn(c) { c.name }), ", "),
      )
    Ok(part) -> {
      use source <- result.try(ffi.read_file_utf8(
        ffi.priv_dir() <> "/kit/" <> part.file <> ".lyngl",
      ))
      use path <- result.map(write_component(part.file, source, cfg, overwrite))
      let _ = {
        use css <- result.try(ffi.read_file_utf8(
          ffi.priv_dir() <> "/kit/ui.css",
        ))
        ffi.write_new_file(stylesheet(cfg), css)
      }
      path
    }
  }
}

/// Where the kit's stylesheet goes: `/ui.css` in the browser.
pub fn stylesheet(cfg: ProjectConfig) -> String {
  config.resolve(cfg.root_dir, cfg.public_dir) <> "/ui.css"
}

/// A file of the project as a bundle. `given` holds what the user typed: name, version,
/// author, description, tags (separated by commas).
pub fn export(
  file: String,
  given: List(#(String, String)),
) -> Result(JVal, String) {
  use source <- result.try(ffi.read_file_utf8(file))
  let base = last_part(file)
  use parsed <- result.try(
    lang.parse_file(source, base) |> result.map_error(said),
  )
  let #(names, _) = graph.parts_of(parsed)
  case names {
    [] -> Error("No Lyn components found in " <> base)
    [first, ..] -> {
      let or = fn(key, default) {
        case list.key_find(given, key) {
          Ok(text) if text != "" -> text
          _ -> default
        }
      }
      let name = or("name", first)
      use _ <- result.map(file_name(name))
      let needed = needs(parsed)
      JObj(
        list.append(
          [
            #("schema", JStr(schema)),
            #("name", JStr(name)),
            #("version", JStr(or("version", "1.0.0"))),
            #(
              "description",
              JStr(or(
                "description",
                "Shareable Lyn UI component (" <> name <> ")",
              )),
            ),
            #("author", JStr(or("author", ""))),
            #("license", JStr("MIT")),
            #(
              "tags",
              exact.split(or("tags", "lyn-ui"), ",")
                |> list.map(string.trim)
                |> list.filter(fn(tag) { tag != "" })
                |> dev_json.strings,
            ),
            #("components", dev_json.strings(names)),
            #("source", JStr(source)),
          ],
          case needed {
            [] -> []
            _ -> [#("requires", dev_json.strings(needed))]
          },
        ),
      )
    }
  }
}

fn said(e: lang.CompileError) -> String {
  e.file <> ":" <> int.to_string(e.line) <> ": " <> e.message
}

/// The components that a file uses and doesn't have itself, by their short names.
fn needs(f: lang.File) -> List(String) {
  let #(own, used) = graph.parts_of(f)
  list.map(used, fn(name) {
    result.unwrap(list.last(exact.split(name, ".")), name)
  })
  |> list.filter(fn(name) { !list.contains(own, name) })
  |> list.unique
  |> list.sort(string.compare)
}

/// Installs a bundle from its JSON text. Gives the component's file.
pub fn install(
  bundle: String,
  cfg: ProjectConfig,
  overwrite: Bool,
) -> Result(String, String) {
  use fields <- result.try(case json.parse(bundle) {
    Ok(JObj(_) as fields) -> Ok(fields)
    _ -> Error("Invalid .lyn-ui.json bundle: not a JSON object")
  })
  let text = fn(key) {
    case json.get(fields, key) {
      JStr(s) -> Ok(s)
      JNull -> Ok("")
      _ -> Error("The UI bundle's \"" <> key <> "\" must be text")
    }
  }
  use _ <- result.try(case json.get(fields, "schema") {
    JStr(s) if s == schema -> Ok(Nil)
    _ -> Error("Unsupported UI bundle schema (expected " <> schema <> ")")
  })
  use name <- result.try(text("name"))
  use source <- result.try(text("source"))
  case source {
    "" -> Error("UI bundle is missing component source")
    _ -> {
      use file <- result.try(file_name(name))
      write_component(file, source, cfg, overwrite)
    }
  }
}

fn write_component(
  file: String,
  source: String,
  cfg: ProjectConfig,
  overwrite: Bool,
) -> Result(String, String) {
  let path = source_file.target(components_dir(cfg), file, cfg.extension)
  let shown = project.rel_path(path, cfg.root_dir)
  use _ <- result.try(case ffi.bin_size(<<source:utf8>>) > max_source {
    True ->
      Error(
        file
        <> " is larger than 200,000 bytes, the most a component to install may have",
      )
    False -> Ok(Nil)
  })
  let source = with_module(source, components_module(cfg))
  use parsed <- result.try(
    lang.parse_file(source, shown)
    |> result.map_error(fn(e) { "The component doesn't compile: " <> said(e) }),
  )
  use _ <- result.try(case graph.parts_of(parsed).0 {
    [] -> Error("No Lyn components found in " <> file)
    _ -> Ok(Nil)
  })
  use _ <- result.try(
    case list.filter(needs(parsed), fn(n) { !has_component(cfg, n) }) {
      [] -> Ok(Nil)
      missing ->
        Error(
          file
          <> " needs "
          <> string.join(missing, ", ")
          <> ", which this project doesn't have: install that first",
        )
    },
  )
  // it has to compile before it goes into the project
  use _ <- result.try(
    project.check_new(cfg, path, source)
    |> result.map_error(fn(errs) {
      "The component doesn't compile: "
      <> string.join(
        list.map(errs, fn(e) { said(lang.CompileError(..e, file: shown)) }),
        "; ",
      )
    }),
  )
  use _ <- result.try(case ffi.is_symlink(path) {
    True -> Error(shown <> " is a symbolic link; not writing through it")
    False -> Ok(Nil)
  })
  let written = case overwrite {
    True -> ffi.replace_file(path, source)
    False -> ffi.write_new_file(path, source)
  }
  case written {
    Ok(_) -> Ok(path)
    Error("exists") ->
      Error(
        "Component already exists: "
        <> shown
        <> " (tick Overwrite to replace it, or pass --force)",
      )
    Error(e) -> Error("Could not write " <> shown <> ": " <> e)
  }
}

/// Whether a file of the project has a component with this name.
fn has_component(cfg: ProjectConfig, name: String) -> Bool {
  project.discover_lyngl_files(cfg)
  |> list.any(fn(path) {
    case
      ffi.read_file_utf8(path)
      |> result.try(fn(text) {
        lang.parse_file(text, path) |> result.replace_error("")
      })
    {
      Ok(f) -> list.contains(graph.parts_of(f).0, name)
      Error(_) -> False
    }
  })
}

/// The source with this module: its own `module` line is another project's.
fn with_module(source: String, module: String) -> String {
  let source = exact.replace(source, "\r\n", "\n")
  let line = "module " <> module
  case ffi.regex_match(source, "(?m)^module[ \\t]+[A-Za-z0-9_/]+[ \\t]*$") {
    True ->
      ffi.regex_replace_with(
        source,
        "(?m)^module[ \\t]+[A-Za-z0-9_/]+[ \\t]*$",
        fn(_) { line },
      )
      |> result.unwrap(source)
    False -> line <> "\n\n" <> source
  }
}

/// `DataTable`, `data_table` and `data-table` are all `data_table`; the kit's own names
/// are the kit's files.
pub fn file_name(name: String) -> Result(String, String) {
  let wrong = Error("Invalid component name: '" <> name <> "'")
  let clean =
    ffi.regex_replace_all(string.trim(name), "([a-z0-9])([A-Z])", "\\1_\\2")
    |> string.lowercase
    |> ffi.regex_replace_all("[^a-z0-9_]+", "_")
    |> ffi.regex_replace_all("^_+|_+\\z", "")
  let outside = list.any(["/", "\\", ".."], exact.contains(name, _))
  case
    kit_part(name),
    !outside && ffi.regex_match(clean, "^[a-z][a-z0-9_]{0,99}\\z")
  {
    Ok(part), _ -> Ok(part.file)
    _, True -> Ok(clean)
    _, False -> wrong
  }
}

fn last_part(path: String) -> String {
  result.unwrap(list.last(exact.split(path, "/")), path)
}

// ============================================================================
// Components from GitHub
// ============================================================================

/// What GitHub answers: status and body.
pub type Fetch =
  fn(String) -> Result(#(Int, BitArray), String)

const fetch_key = "ui_kit:fetch"

/// For tests: answers instead of GitHub.
pub fn set_fetch(fetch: Fetch) -> Nil {
  ffi.kv_put(fetch_key, fetch)
  forget_commits()
}

pub fn use_github() -> Nil {
  ffi.kv_del(fetch_key)
  forget_commits()
}

const commit_key = "ui_kit:commit:"

fn forget_commits() -> Nil {
  ffi.kv_clear_prefix(commit_key)
}

@external(erlang, "lyn_service_ffi", "get")
fn http_get(
  url: String,
  headers: List(#(String, String)),
) -> Result(#(Int, BitArray), String)

fn fetch(url: String) -> Result(#(Int, BitArray), String) {
  let ask: Fetch = case ffi.kv_get(fetch_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> fn(url) {
      http_get(url, [
        #("user-agent", "lyn-gleam-studio"),
        #("accept", "application/vnd.github+json, */*"),
      ])
    }
  }
  case ask(url) {
    Error(e) -> Error("Could not reach GitHub: " <> e)
    Ok(#(_, body) as answer) ->
      case bit_array.byte_size(body) > max_download {
        True -> Error("The file is larger than 5 MB")
        False -> Ok(answer)
      }
  }
}

/// A refusal of GitHub's, with what it means where that isn't plain.
fn refused(what: String, status: Int) -> String {
  what
  <> " (HTTP "
  <> int.to_string(status)
  <> ")"
  <> case status {
    403 | 429 ->
      ": GitHub answers only some requests an hour from one address. Try again later"
    _ -> ""
  }
}

fn parsed(body: BitArray) -> JVal {
  bit_array.to_string(body)
  |> result.replace_error("")
  |> result.try(json.parse)
  |> result.unwrap(JNull)
}

/// What a repository has. The answer is kept for five minutes in the cache folder.
pub fn remote_list(
  repo: String,
  branch: String,
  cfg: ProjectConfig,
  refresh: Bool,
) -> Result(JVal, String) {
  use repo <- result.try(valid_repo(repo))
  use branch <- result.try(valid_branch(branch))
  let cache =
    config.resolve(cfg.root_dir, cfg.cache_dir)
    <> "/remote-ui-"
    <> ffi.sha256_hex(repo <> "@" <> branch)
    <> ".json"
  let kept = case
    !refresh && ffi.now_sec() - ffi.file_mtime(cache) < list_seconds
  {
    False -> Error("")
    True -> {
      use v <- result.try(ffi.read_file_utf8(cache) |> result.try(json.parse))
      case v, json.get(v, "items") {
        JObj(_), JArr(_) -> Ok(json.set(v, "cached", JBool(True)))
        _, _ -> Error("")
      }
    }
  }
  use list <- result.map(case kept {
    Ok(v) -> Ok(v)
    Error(_) -> {
      use fresh <- result.map(fresh_list(repo, branch))
      let _ = ffi.replace_file(cache, json.encode(fresh))
      fresh
    }
  })
  let items =
    list.map(json.get_arr(list, "items"), fn(i) {
      json.set(
        i,
        "installed",
        JBool(is_installed(cfg, base_name(json.get_str(i, "file", "")))),
      )
    })
  json.set(list, "items", JArr(items))
}

fn fresh_list(repo: String, branch: String) -> Result(JVal, String) {
  use found <- result.try(resolve_commit(repo, branch))
  case found {
    Error(_) -> Ok(as_list(repo, branch, "github", [], JNull))
    Ok(commit) -> {
      use #(status, body) <- result.try(
        fetch(raw_url(repo, commit, "registry.json")),
      )
      let entries = case status, parsed(body) {
        200, JObj(_) as v -> Ok(json.get_arr(v, "components"))
        200, JArr(items) -> Ok(items)
        _, _ -> Error(Nil)
      }
      case entries {
        Ok(entries) ->
          Ok(as_list(
            repo,
            branch,
            "registry.json",
            list.filter_map(entries, registry_item(_, repo, commit)),
            JStr(commit),
          ))
        Error(_) -> tree_list(repo, branch, commit)
      }
    }
  }
}

fn as_list(
  repo: String,
  branch: String,
  source: String,
  items: List(JVal),
  commit: JVal,
) -> JVal {
  let sorted = fn(texts) {
    texts
    |> list.filter(fn(t) { t != "" })
    |> list.unique
    |> list.sort(string.compare)
    |> dev_json.strings
  }
  JObj([
    #("repo", JStr(repo)),
    #("branch", JStr(branch)),
    #("commit", commit),
    #("source", JStr(source)),
    #("empty", JBool(items == [])),
    #("cached", JBool(False)),
    #("categories", sorted(list.map(items, json.get_str(_, "category", "")))),
    #(
      "tags",
      sorted(
        list.flat_map(items, json.get_arr(_, "tags"))
        |> list.map(fn(t) { string.lowercase(string.trim(json.as_str(t))) }),
      ),
    ),
    #("items", JArr(items)),
  ])
}

fn item(
  repo: String,
  commit: String,
  file: String,
  fields: List(#(String, JVal)),
) -> JVal {
  let get = fn(key) { result.unwrap(list.key_find(fields, key), JNull) }
  JObj([
    #("name", get("name")),
    #("version", get("version")),
    #("description", get("description")),
    #("category", get("category")),
    #("author", get("author")),
    #("website", get("website")),
    #("contributedAt", get("contributedAt")),
    #("tags", get("tags")),
    #("file", JStr(file)),
    #("demo", get("demo")),
    #("docs", get("docs")),
    #("faq", get("faq")),
    #("image", get("image")),
    #("imageUrl", case get("image") {
      JStr(image) -> JStr(raw_url(repo, commit, image))
      _ -> JNull
    }),
    #("kind", JStr(kind(file))),
  ])
}

/// An entry of registry.json. What isn't text or a number in it counts as missing: the
/// file is anybody's.
fn registry_item(e: JVal, repo: String, commit: String) -> Result(JVal, Nil) {
  let file = case json.get(e, "file") {
    JStr(f) -> without_slash(f)
    _ -> ""
  }
  case is_component_file(file) {
    False -> Error(Nil)
    True -> {
      let text = fn(values, default) {
        list.find_map(values, plain) |> result.unwrap(default) |> JStr
      }
      let path = fn(key, fits: fn(String) -> Bool) {
        case json.get(e, key) {
          JStr(f) ->
            case fits(without_slash(f)) {
              True -> JStr(without_slash(f))
              False -> JNull
            }
          _ -> JNull
        }
      }
      let by = json.get(e, "contributor")
      let owner = owner_of(repo)
      Ok(
        item(repo, commit, file, [
          #("name", text([json.get(e, "name")], base_name(file))),
          #("version", text([json.get(e, "version")], "1.0.0")),
          #("description", text([json.get(e, "description")], "")),
          #("category", text([json.get(e, "category")], "General")),
          #(
            "author",
            text([json.get(by, "name"), json.get(e, "author")], owner),
          ),
          #(
            "website",
            web_url(text([json.get(by, "website"), json.get(e, "website")], "")),
          ),
          #(
            "contributedAt",
            text(
              [
                json.get(by, "date"),
                json.get(e, "contributedAt"),
                json.get(e, "date"),
              ],
              "",
            ),
          ),
          #(
            "tags",
            json.get_arr(e, "tags")
              |> list.filter_map(plain)
              |> list.filter(fn(t) { t != "" })
              |> dev_json.strings,
          ),
          #("demo", path("demo", is_asset_file)),
          #("docs", path("docs", is_asset_file)),
          #("faq", path("faq", is_asset_file)),
          #("image", path("image", is_image_file)),
        ]),
      )
    }
  }
}

fn plain(v: JVal) -> Result(String, Nil) {
  case v {
    JStr(s) -> Ok(s)
    json.JInt(_) | json.JFloat(_) -> Ok(json.as_str(v))
    _ -> Error(Nil)
  }
}

/// `http:` and `https:` only: the page makes a link of it.
fn web_url(v: JVal) -> JVal {
  case v {
    JStr(url) ->
      case
        ffi.regex_match(url, "^https?://[^\\s/?#\"'<>\\\\]+[^\\s\"'<>\\\\]*\\z")
      {
        True -> v
        False -> JNull
      }
    _ -> JNull
  }
}

type Group {
  Group(
    name: String,
    category: String,
    /// section ("component", "demo", …) and file
    files: List(#(String, String)),
  )
}

/// A repository without a registry: its folders and loose component files.
fn tree_list(
  repo: String,
  branch: String,
  commit: String,
) -> Result(JVal, String) {
  use #(status, body) <- result.try(fetch(
    "https://api.github.com/repos/"
    <> repo
    <> "/git/trees/"
    <> commit
    <> "?recursive=1",
  ))
  case status {
    404 | 409 -> Ok(as_list(repo, branch, "github", [], JStr(commit)))
    200 -> {
      let files =
        json.get_arr(parsed(body), "tree")
        |> list.filter_map(fn(e) {
          case json.get(e, "type"), json.get(e, "path") {
            JStr("blob"), JStr(path) -> Ok(path)
            _, _ -> Error(Nil)
          }
        })
      let #(groups, alone) =
        list.fold(files, #([], []), fn(acc, path) {
          case section_of(path) {
            Error(_) ->
              case is_component_file(path) {
                True -> #(acc.0, [path, ..acc.1])
                False -> acc
              }
            Ok(#(name, category, section)) -> #(
              put_file(acc.0, name, category, section, path),
              acc.1,
            )
          }
        })
      let owner = owner_of(repo)
      let common = fn(name, category, description, tags) {
        [
          #("name", JStr(name)),
          #("version", JStr("1.0.0")),
          #("description", JStr(description)),
          #("category", JStr(category)),
          #("author", JStr(owner)),
          #("website", JStr("https://github.com/" <> owner)),
          #("contributedAt", JStr("")),
          #("tags", dev_json.strings(list.unique(tags))),
        ]
      }
      let of_groups =
        list.sort(groups, fn(a: Group, b: Group) {
          string.compare(a.category, b.category)
          |> order.lazy_break_tie(fn() { string.compare(a.name, b.name) })
        })
        |> list.filter_map(fn(g: Group) {
          use file <- result.map(list.key_find(g.files, "component"))
          let part = fn(section) {
            case list.key_find(g.files, section) {
              Ok(f) -> JStr(f)
              Error(_) -> JNull
            }
          }
          let extra =
            list.filter(["demo", "docs", "faq"], fn(s) { part(s) != JNull })
          item(
            repo,
            commit,
            file,
            list.append(
              common(g.name, g.category, "Component package from " <> repo, [
                string.lowercase(g.category),
                kind(file),
                ..extra
              ]),
              [
                #("demo", part("demo")),
                #("docs", part("docs")),
                #("faq", part("faq")),
                #("image", part("preview")),
              ],
            ),
          )
        })
      let of_files =
        list.map(list.reverse(alone), fn(file) {
          let category = case list.reverse(exact.split(file, "/")) {
            [_, folder, ..] -> string.capitalise(folder)
            _ -> "General"
          }
          item(
            repo,
            commit,
            file,
            common(
              base_name(file),
              category,
              "Component from " <> repo <> " (" <> file <> ")",
              [string.lowercase(category), kind(file)],
            ),
          )
        })
      Ok(as_list(
        repo,
        branch,
        "github-tree",
        list.append(of_groups, of_files),
        JStr(commit),
      ))
    }
    _ -> Error(refused("Could not query GitHub repository " <> repo, status))
  }
}

/// `components/<Category>/<Name>/component/…` or `[components/]<Name>/component/…`: the
/// component's name, its category and the part of it that the file is.
fn section_of(path: String) -> Result(#(String, String, String), Nil) {
  let word = "([A-Za-z0-9_-]+)"
  let section = "(component|demo|docs|faq|preview)/.+\\z"
  case
    ffi.regex_find_all(
      path,
      "^components/" <> word <> "/" <> word <> "/" <> section,
    ),
    ffi.regex_find_all(path, "^(?:components/)?" <> word <> "/" <> section)
  {
    [[category, name, section, ..], ..], _ ->
      Ok(#(
        name,
        string.capitalise(ffi.regex_replace_all(category, "[-_]", " ")),
        section,
      ))
    _, [[name, section, ..], ..] -> Ok(#(name, "Components", section))
    _, _ -> Error(Nil)
  }
}

fn put_file(
  groups: List(Group),
  name: String,
  category: String,
  section: String,
  path: String,
) -> List(Group) {
  let fits = case section {
    "component" -> is_component_file(path)
    "preview" -> is_image_file(path)
    _ -> is_asset_file(path)
  }
  let #(mine, others) =
    list.partition(groups, fn(g) { g.name == name && g.category == category })
  let group = case mine {
    [g, ..] -> g
    [] -> Group(name, category, [])
  }
  case fits && list.key_find(group.files, section) == Error(Nil) {
    True -> [Group(..group, files: [#(section, path), ..group.files]), ..others]
    False -> groups
  }
}

pub type Preview {
  Preview(
    repo: String,
    branch: String,
    commit: String,
    file: String,
    url: String,
    sha256: String,
    kind: String,
    source: String,
    /// The bundle's fields, or null
    bundle: JVal,
    raw: String,
  )
}

/// A file of a repository, read at the commit that the branch points at (a commit is
/// used as it is).
pub fn remote_preview(
  file: String,
  repo: String,
  branch: String,
) -> Result(Preview, String) {
  use repo <- result.try(valid_repo(repo))
  use branch <- result.try(valid_branch(branch))
  let file = without_slash(file)
  use _ <- result.try(case is_asset_file(file) {
    True -> Ok(Nil)
    False -> Error("Invalid remote component file path: '" <> file <> "'")
  })
  use found <- result.try(resolve_commit(repo, branch))
  use commit <- result.try(
    found
    |> result.replace_error(
      repo <> " has no branch or commit '" <> branch <> "'",
    ),
  )
  let url = raw_url(repo, commit, file)
  use #(status, body) <- result.try(file_at(url, repo, commit, file))
  case status {
    200 -> {
      let raw = ffi.bytes_as_text(body)
      let kind = kind(file)
      let bundle = case kind {
        "bundle" ->
          case json.parse(raw) {
            Ok(JObj(_) as v) -> v
            _ -> JNull
          }
        _ -> JNull
      }
      let source = case json.get(bundle, "source") {
        JStr(s) -> s
        _ -> raw
      }
      Ok(Preview(
        repo: repo,
        branch: branch,
        commit: commit,
        file: file,
        url: url,
        sha256: ffi.hex_encode(ffi.sha256_bin(body)),
        kind: kind,
        source: source,
        bundle: bundle,
        raw: raw,
      ))
    }
    _ -> Error(refused("Could not fetch " <> file <> " from " <> repo, status))
  }
}

pub fn preview_json(p: Preview) -> JVal {
  JObj([
    #("file", JStr(p.file)),
    #("kind", JStr(p.kind)),
    #("source", JStr(p.source)),
    #("bundle", p.bundle),
    #("repo", JStr(p.repo)),
    #("branch", JStr(p.branch)),
    #("commit", JStr(p.commit)),
    #("url", JStr(p.url)),
    #("sha256", JStr(p.sha256)),
  ])
}

/// When raw.githubusercontent.com has trouble, GitHub's own API has the file too.
fn file_at(
  url: String,
  repo: String,
  commit: String,
  file: String,
) -> Result(#(Int, BitArray), String) {
  use #(status, body) <- result.try(fetch(url))
  case status >= 500 {
    False -> Ok(#(status, body))
    True -> {
      let other =
        fetch(
          "https://api.github.com/repos/"
          <> repo
          <> "/contents/"
          <> url_path(file)
          <> "?ref="
          <> commit,
        )
      case other {
        Ok(#(200, answer)) ->
          case
            json.get_str(parsed(answer), "content", "")
            |> ffi.regex_replace_all("\\s", "")
            |> ffi.b64_decode
          {
            Ok(content) if content != <<>> -> Ok(#(200, content))
            _ -> Ok(#(status, body))
          }
        _ -> Ok(#(status, body))
      }
    }
  }
}

pub type Installed {
  Installed(path: String, commit: String, sha256: String)
}

/// Installs a file as it is at `commit`, or, without one (""), where the branch points
/// now. The same file of the same commit must be the one that lyn-ui.lock.json knows.
pub fn remote_install(
  file: String,
  repo: String,
  branch: String,
  commit: String,
  cfg: ProjectConfig,
  overwrite: Bool,
) -> Result(Installed, String) {
  let file = without_slash(file)
  use _ <- result.try(case is_component_file(file) {
    True -> Ok(Nil)
    False ->
      Error(
        "Only .lyngl, .lgleam or .lyn-ui.json component files can be installed: '"
        <> file
        <> "'",
      )
  })
  use branch <- result.try(valid_branch(branch))
  use p <- result.try(
    remote_preview(file, repo, case commit {
      "" -> branch
      _ -> commit
    }),
  )
  use lock <- result.try(read_lock(cfg))
  let changed =
    list.any(json.get_pairs(json.get(lock, "components")), fn(e) {
      let is = fn(key, value) { json.get(e.1, key) == JStr(value) }
      is("repo", p.repo)
      && is("file", p.file)
      && is("commit", p.commit)
      && !is("sourceSha256", p.sha256)
    })
  use _ <- result.try(case changed {
    False -> Ok(Nil)
    True ->
      Error(
        p.file
        <> " from "
        <> p.repo
        <> "@"
        <> p.commit
        <> " doesn't match the sha256 in lyn-ui.lock.json: the download was changed on the way, nothing was installed",
      )
  })
  use path <- result.try(case p.kind {
    "bundle" -> install(p.raw, cfg, overwrite)
    _ -> {
      use name <- result.try(file_name(base_name(p.file)))
      write_component(name, p.source, cfg, overwrite)
    }
  })
  let shown = project.rel_path(path, cfg.root_dir)
  let entry =
    JObj([
      #("repo", JStr(p.repo)),
      #("branch", JStr(branch)),
      #("commit", JStr(p.commit)),
      #("file", JStr(p.file)),
      #("url", JStr(p.url)),
      #("sourceSha256", JStr(p.sha256)),
      #(
        "sha256",
        JStr(ffi.sha256_hex(result.unwrap(ffi.read_file_utf8(path), ""))),
      ),
      #("installedAt", JStr(ffi.datetime_iso())),
    ])
  use _ <- result.map(
    record(cfg, shown, entry)
    |> result.map_error(fn(e) {
      "Installed "
      <> shown
      <> ", but could not write "
      <> lock_file
      <> ": "
      <> e
    }),
  )
  Installed(path, p.commit, p.sha256)
}

/// Adds an entry to the lock file as it is now: another install may have added its own
/// since this one read it.
fn record(
  cfg: ProjectConfig,
  file: String,
  entry: JVal,
) -> Result(Nil, String) {
  let path = cfg.root_dir <> "/" <> lock_file
  use <- ffi.locked(path)
  use lock <- result.try(read_lock(cfg))
  let all = json.set(json.get(lock, "components"), file, entry)
  ffi.replace_file(
    path,
    json.encode_pretty(json.set(lock, "components", all)) <> "\n",
  )
}

/// Never replaced when it can't be read: it is the record of what was installed.
fn read_lock(cfg: ProjectConfig) -> Result(JVal, String) {
  let path = cfg.root_dir <> "/" <> lock_file
  let empty = JObj([#("lockfileVersion", JInt(1)), #("components", JObj([]))])
  case ffi.file_exists(path) {
    False -> Ok(empty)
    True -> {
      use text <- result.try(
        ffi.read_file_utf8(path)
        |> result.map_error(fn(e) { "Cannot read " <> lock_file <> ": " <> e }),
      )
      case string.trim(text), json.parse(text) {
        "", _ -> Ok(empty)
        _, Ok(v) ->
          case json.get(v, "components") {
            JObj(_) -> Ok(v)
            _ -> Error(lock_file <> " is not a Lyn UI lock file")
          }
        _, Error(_) -> Error(lock_file <> " is not a Lyn UI lock file")
      }
    }
  }
}

/// The commit that a branch points at now; an inner error when there is no such branch
/// or repository. Kept for a minute.
fn resolve_commit(
  repo: String,
  branch: String,
) -> Result(Result(String, Nil), String) {
  let key = commit_key <> repo <> "@" <> branch
  let kept: Result(#(String, Int), Nil) =
    ffi.kv_get(key) |> result.map(ffi.unsafe_coerce)
  let unclear =
    Error("Could not resolve " <> repo <> "@" <> branch <> " to a commit")
  case is_commit(branch), kept {
    True, _ -> Ok(Ok(string.lowercase(branch)))
    False, Ok(#(sha, until)) ->
      case ffi.now_sec() < until {
        True -> Ok(Ok(sha))
        False -> {
          ffi.kv_del(key)
          resolve_commit(repo, branch)
        }
      }
    False, Error(_) -> {
      use #(status, body) <- result.try(fetch(
        "https://api.github.com/repos/" <> repo <> "/commits/" <> branch,
      ))
      case status {
        404 -> Error(no_repository(repo))
        409 | 422 -> Ok(Error(Nil))
        301 | 302 | 307 | 308 ->
          Error(repo <> " has moved on GitHub: use its current owner/name")
        200 ->
          case json.get(parsed(body), "sha") {
            JStr(sha) ->
              case is_commit(sha) {
                True -> {
                  let sha = string.lowercase(sha)
                  ffi.kv_put(key, #(sha, ffi.now_sec() + 60))
                  Ok(Ok(sha))
                }
                False -> unclear
              }
            _ -> unclear
          }
        _ ->
          Error(refused(
            "Could not resolve " <> repo <> "@" <> branch <> " to a commit",
            status,
          ))
      }
    }
  }
}

/// (GitHub says the same of one that others may not see)
fn no_repository(repo: String) -> String {
  case repo == port_info.components_repo {
    True ->
      "There is no online library of components for Gleam yet: github.com/"
      <> repo
      <> " doesn't exist. Name another repository to see its components, or take those of the built-in UI kit"
    False ->
      "GitHub has no public repository " <> repo <> ". Check its owner and name"
  }
}

fn raw_url(repo: String, ref: String, file: String) -> String {
  "https://raw.githubusercontent.com/"
  <> repo
  <> "/"
  <> ref
  <> "/"
  <> url_path(file)
}

fn url_path(file: String) -> String {
  exact.split(file, "/") |> list.map(html.url_encode) |> string.join("/")
}

pub fn valid_repo(repo: String) -> Result(String, String) {
  let repo = string.trim(repo)
  case
    ffi.regex_match(
      repo,
      "^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}\\z",
    )
    && !exact.contains(repo, "..")
  {
    True -> Ok(repo)
    False -> Error("Invalid repository (owner/name): '" <> repo <> "'")
  }
}

pub fn valid_branch(branch: String) -> Result(String, String) {
  let branch = string.trim(branch)
  case
    ffi.regex_match(branch, "^[A-Za-z0-9_][A-Za-z0-9._/-]{0,99}\\z")
    && !exact.contains(branch, "..")
  {
    True -> Ok(branch)
    False -> Error("Invalid branch: '" <> branch <> "'")
  }
}

pub fn is_commit(ref: String) -> Bool {
  ffi.regex_match(ref, "^(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})\\z")
}

fn owner_of(repo: String) -> String {
  result.unwrap(exact.split_once(repo, "/"), #(repo, "")).0
}

fn without_slash(path: String) -> String {
  case path {
    "/" <> rest -> without_slash(rest)
    _ -> path
  }
}

fn is_safe_path(path: String) -> Bool {
  path != ""
  && !string.starts_with(path, "/")
  && !list.any(["..", "\\", "\u{0000}", "?", "#"], exact.contains(path, _))
}

fn is_component_file(path: String) -> Bool {
  is_safe_path(path)
  && { source_file.is(path) || string.ends_with(path, bundle_ext) }
}

fn is_asset_file(path: String) -> Bool {
  is_component_file(path) || is_safe_path(path) && string.ends_with(path, ".md")
}

fn is_image_file(path: String) -> Bool {
  let low = string.lowercase(path)
  is_safe_path(path)
  && list.any(
    [".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg"],
    string.ends_with(low, _),
  )
}

fn kind(file: String) -> String {
  case string.ends_with(file, bundle_ext), string.ends_with(file, ".md") {
    True, _ -> "bundle"
    _, True -> "markdown"
    _, _ -> "lyn"
  }
}

fn base_name(file: String) -> String {
  let base = last_part(file)
  case string.ends_with(base, bundle_ext) {
    True -> exact.drop_end(base, exact.length(bundle_ext))
    False -> project.basename_no_ext(base)
  }
}
