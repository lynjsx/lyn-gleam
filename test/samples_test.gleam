//// The code that Studio and the Admin Console show works: in the texts of
//// `lyn/port_info`, in the console's Docs tab (priv/admin-docs.json), and in what the
//// pages make of the group snippet. `.lyngl` code is checked by the compiler, Gleam code
//// is built.

import bench
import gleam/int
import gleam/io
import gleam/list
import gleam/result
import gleam/string
import gleeunit/should
import lyn/auth
import lyn/batteries
import lyn/crypto
import lyn/ffi
import lyn/json.{JNull}
import lyn/port_info
import lyn/project
import lyn/rpc
import lyn/ssr
import lyn/ui_kit

/// Text again: without tags, `&lt;` as `<`.
fn plain(html: String) -> String {
  ffi.regex_replace_all(html, "<[^>]+>", "")
  |> string.replace("&lt;", "<")
  |> string.replace("&gt;", ">")
  |> string.replace("&quot;", "\"")
  |> string.replace("&#39;", "'")
  |> string.replace("&amp;", "&")
}

/// The Docs tab's code: section and text.
fn guides() -> List(#(String, String)) {
  use s <- list.flat_map(json.get_arr(port_info.admin_docs(), "sections"))
  ffi.regex_find_all(json.get_str(s, "html", ""), "(?s)<pre[^>]*>(.*?)</pre>")
  |> list.flatten
  |> list.map(fn(code) { #(json.get_str(s, "id", ""), plain(code)) })
}

/// The path in a sample's first line, `// src/boot.gleam`.
fn path_of(code: String) -> Result(String, Nil) {
  let first = result.unwrap(list.first(string.split(code, "\n")), "")
  case string.starts_with(first, "// ") {
    True -> Ok(string.drop_start(first, 3))
    False -> Error(Nil)
  }
}

fn text(texts: json.JVal, key: String) -> String {
  let found = json.get_str(texts, key, "")
  found |> should.not_equal("")
  found
}

/// The two parts of a sample that shows a `.lyngl` file and what stands in src/boot.gleam.
fn parts(sample: String, at: String) -> #(String, String) {
  let assert Ok(found) = string.split_once(sample, at)
  found
}

/// What the page makes of the group snippet for a group with quotes in its name.
fn group_snippet() -> #(String, String) {
  let filled =
    [
      #("{nameJson}", "\"R&D \\\"x\\\"\""),
      #("{name}", "R&D"),
      #("{iconJson}", "\"users\""),
      #("{order}", "3"),
      #("{descriptionJson}", "\"\""),
      #("{nextOrder}", "4"),
      #("{slugIdent}", "r_d"),
    ]
    |> list.fold(text(port_info.admin_text(), "groupSnippet"), fn(s, p) {
      string.replace(s, p.0, p.1)
    })
  string.contains(filled, "{name") |> should.be_false
  let #(gleam, lyngl) = parts(filled, "\n\n")
  #("module app/admin\n\n" <> lyngl, gleam)
}

/// The functions that the samples register for `call`.
fn registered() -> List(String) {
  [port_info.empty_code, ..list.map(guides(), fn(g) { g.1 })]
  |> list.flat_map(ffi.regex_find_all(_, "ssr\\.register_fn\\(\\s*\"(\\w+)\""))
  |> list.flatten
}

fn lyngl_errors(files: List(#(String, String))) -> List(String) {
  auth.reset()
  rpc.reset()
  // `call("all_users")` is an error unless the app registers it: every sample says so
  list.each(registered(), fn(name) { ssr.register_fn(name, fn(_) { JNull }) })
  let dir = bench.folder("samples", files)
  use <- bench.after_all(fn() { ffi.rm_rf(dir) })
  case project.check(project.load_config(dir)) {
    Ok(_) -> []
    Error(errors) -> list.map(errors, fn(e) { e.file <> ": " <> e.message })
  }
}

pub fn the_lyngl_code_in_the_console_compiles_test() {
  let #(marked, _) =
    parts(port_info.empty_code, "\n// src/boot.gleam: what call")
  let #(grouped, _) = group_snippet()
  lyngl_errors([#("ui/admin/users.lyngl", marked)]) |> should.equal([])
  lyngl_errors([#("ui/admin/more.lyngl", grouped)]) |> should.equal([])
  list.each(guides(), fn(g) {
    let #(section, code) = g
    case path_of(code) {
      Ok(path) ->
        case string.ends_with(path, ".lyngl") {
          True ->
            #(section, path, lyngl_errors([#(path, code)]))
            |> should.equal(#(section, path, []))
          False -> string.ends_with(path, ".gleam") |> should.be_true
        }
      Error(_) -> string.starts_with(code, "erl ") |> should.be_true
    }
  })
}

/// The markup and annotations that the empty Access Control tab names, and the bundle that
/// stands in the Install tab's empty field.
pub fn what_the_empty_pages_suggest_works_test() {
  let says = plain(text(port_info.admin_text(), "rbacNoPermissions"))
  list.each(
    ["<div permission=\"key\">", "allowed(\"key\")", "/// @Permission(\"key\")"],
    bench.contains(says, _),
  )
  let page =
    "module app/pages\n\n/// @Permission(\"key\")\npub fn Home() {\n  let may = allowed(\"key\")\n  return <div permission=\"key\">{may ? \"yes\" : \"no\"}</div>\n}\n"
  lyngl_errors([#("ui/pages/index.lyngl", page)]) |> should.equal([])

  let dir = bench.folder("bundle", [])
  use <- bench.after_all(fn() { ffi.rm_rf(dir) })
  let cfg = project.load_config(dir)
  ui_kit.install(text(port_info.studio_text(), "bundlePlaceholder"), cfg, False)
  |> should.equal(Ok(dir <> "/ui/components/my_card.lyngl"))
  project.check(cfg) |> should.be_ok
}

/// Calls in the texts: `service.register(...)`. With `...` for all of its arguments only
/// the function must be there.
fn calls() -> List(String) {
  list.flat_map(
    [
      #(port_info.studio_text(), [
        "cacheEmpty", "servicesEmpty", "middlewareEmpty", "accountsEmpty",
        "dbNotConnected", "queueEmpty", "queueProgressEmpty",
      ]),
      #(port_info.admin_text(), [
        "emptyIntro", "discoveryRegistered", "rbacDbWarn",
      ]),
    ],
    fn(of) {
      list.flat_map(of.1, fn(key) {
        let said = text(of.0, key)
        let found =
          ffi.regex_find_all(
            plain(
              said
              |> string.replace("<code>", "\u{0001}")
              |> string.replace("</code>", "\u{0002}"),
            ),
            "(?:\u{0001}|\\A)([a-z_]+\\.[a-z_]+\\([^\u{0001}\u{0002}]*\\))(?:\u{0002}|\\z)",
          )
          |> list.flatten
        #(key, found != []) |> should.equal(#(key, True))
        found
      })
    },
  )
}

pub fn the_gleam_code_in_studio_and_the_console_builds_test() {
  let #(_, registered) =
    parts(port_info.empty_code, "what call(\"...\") runs\n")
  let #(_, group) = group_snippet()
  let #(whole, open) =
    list.partition(calls(), fn(c) { !string.ends_with(c, "(...)") })
  // auth.use_accounts(fn(limit) { ... }): what an app would write there
  let whole =
    list.map(whole, string.replace(_, "{ ... }", "{ list.take([], limit) }"))
  let imports =
    "import gleam/list\nimport gleam/result\nimport lyn/admin\nimport lyn/app\nimport lyn/auth\nimport lyn/batteries\nimport lyn/db\nimport lyn/json.{type JVal, JArr, JInt, JNull, JObj}\nimport lyn/middleware.{type Middleware}\nimport lyn/service\nimport lyn/ssr\n\n"
  let from_texts =
    imports
    <> "pub fn texts(app_id: String, menu: JVal, payload: JVal, job_id: Int, middleware: Middleware) {\n"
    <> string.concat(
      list.index_map([registered, group, ..whole], fn(c, i) {
        "  let _ = {\n" <> c <> "\n  }\n  let _ = " <> int.to_string(i) <> "\n"
      }),
    )
    <> "  "
    <> "Nil\n}\n\npub fn there() {\n"
    <> string.concat(
      list.map(open, fn(c) {
        "  let _ = " <> string.replace(c, "(...)", "") <> "\n"
      }),
    )
    <> "  Nil\n}\n"
  let files =
    list.filter_map(guides(), fn(g) {
      use path <- result.try(path_of(g.1))
      case string.ends_with(path, ".gleam") {
        True ->
          Ok(#("src/" <> g.0 <> "/" <> string.replace(path, "src/", ""), g.1))
        False -> Error(Nil)
      }
    })
  list.length(files) |> should.equal(7)
  let files = [#("src/from_texts.gleam", from_texts), ..files]
  let dir =
    ffi.cwd()
    <> "/build/guides/samples_"
    <> string.slice(
      ffi.sha256_hex(
        batteries.version <> string.concat(list.map(files, fn(f) { f.1 })),
      ),
      0,
      8,
    )
  bench.write(dir, [
    #(
      "gleam.toml",
      "name = \"samples\"\nversion = \"1.0.0\"\n[dependencies]\ngleam_stdlib = \">= 1.0.0 and < 2.0.0\"\nlyn_gleam = { path = \"../../..\" }\n[dev_dependencies]\ngleeunit = \">= 1.0.0 and < 2.0.0\"\n",
    ),
    ..files
  ])
  let #(code, out) = ffi.run_in(dir, "gleam", ["build"])
  case code {
    0 -> Nil
    _ -> io.println(out)
  }
  code |> should.equal(0)
}

/// The command for LYN_ADMIN_PASSWORD_HASH, run as it stands there.
pub fn the_command_for_a_password_hash_works_test() {
  let assert [command] =
    list.filter_map(guides(), fn(g) {
      case string.starts_with(g.1, "erl ") {
        True -> Ok(string.trim(g.1))
        False -> Error(Nil)
      }
    })
  let #(code, out) = bench.run("/bin/sh", ["-c", command], 30_000)
  code |> should.equal(0)
  crypto.verify_password("secret", string.trim(out)) |> should.be_true
}
