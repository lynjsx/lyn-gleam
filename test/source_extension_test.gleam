//// Source files end in `.lyngl` or `.lgleam`: both are read, side by side, and lyn.json
//// says which one the generators write. And what may be in a project only once: a
//// component, a page at an address, a folder's layout and its page for what isn't found.

import bench
import gleam/list
import gleam/result
import gleam/string
import gleeunit/should
import lyn/admin
import lyn/admin_item
import lyn/app
import lyn/cli
import lyn/config
import lyn/crud
import lyn/db
import lyn/dev
import lyn/ffi
import lyn/json.{JNull, JObj, JStr}
import lyn/project
import lyn/source_file
import lyn/testing
import lyn/ui_kit

fn in_folder(
  files: List(#(String, String)),
  test_it: fn(String) -> Nil,
) -> Nil {
  bench.clean()
  let dir = bench.folder("extension é", files)
  use <- bench.after_all(fn() {
    bench.clean()
    ffi.rm_rf(dir)
  })
  test_it(dir)
}

fn page(name: String, body: String) -> String {
  "module app/pages\n\npub fn " <> name <> "() {\n  return " <> body <> "\n}\n"
}

fn card(name: String) -> String {
  "module app/components\n\npub fn "
  <> name
  <> "(text: String) {\n  let n = state(0)\n  return <b onClick={fn() { n = n + 1 }}>"
  <> name
  <> ": {text} {n}</b>\n}\n"
}

/// The messages of `check`, each with its file in the project.
fn problems(dir: String) -> List(#(String, String)) {
  case project.check(config.load(dir)) {
    Ok(_) -> []
    Error(errs) ->
      list.map(errs, fn(e) { #(project.rel_path(e.file, dir), e.message) })
  }
}

pub fn names_test() {
  list.each(
    [
      #("ui/pages/index.lyngl", "index"),
      #("ui/pages/index.lgleam", "index"),
      #("/a.lyngl/b.lgleam", "b"),
      #("two.lyngl.lgleam", "two.lyngl"),
      #("kärtchen.lgleam", "kärtchen"),
    ],
    fn(c) {
      #(c.0, source_file.is(c.0), source_file.name(c.0))
      |> should.equal(#(c.0, True, c.1))
    },
  )
  list.each(
    [
      "card.gleam", "card.lyngl.bak", "card.lgleam~", "card.lyn-ui.json",
      "card.LGLEAM", "card.Lyngl", "lgleam", ".lgleam", "a/.lyngl", "cardlgleam",
      "", "x.lyngl/", "card.lgleam.txt",
    ],
    fn(path) { #(path, source_file.is(path)) |> should.equal(#(path, False)) },
  )
  source_file.without_extension("a.b/c.lgleam") |> should.equal("a.b/c")
  source_file.without_extension("a.lyngl/c") |> should.equal("a.lyngl/c")
}

pub fn a_project_of_both_test() {
  use b <- bench.with(
    "extensions",
    [
      #(
        "ui/pages/layout.lgleam",
        "module app/pages\n\npub fn Layout(children: Html) {\n  return <main id=\"own\">{children}</main>\n}\n",
      ),
      #(
        "ui/pages/index.lyngl",
        "module app/pages\n\nimport app/components.{Fresh}\n\npub fn Home() {\n  return <Fresh text=\"from lyngl\" />\n}\n",
      ),
      #(
        "ui/pages/blog/[slug].lgleam",
        "module app/pages/blog\n\nimport app/components.{Old}\n\npub fn Post(slug: String) {\n  return <Old text={slug} />\n}\n",
      ),
      #("ui/pages/404.lgleam", page("Missing", "<p>nothing here</p>")),
      #("ui/components/fresh.lgleam", card("Fresh")),
      #(
        "ui/components/old.lyngl",
        card("Old")
          <> "\n/// @Server\npub fn ext_hello() -> String {\n  return \"hello\"\n}\n",
      ),
      #("ui/components/notes.lgleam.txt", "not a source"),
    ],
    fn(_) { Nil },
  )
  problems(b.dir) |> should.equal([])
  let get = fn(path) { testing.body_str(testing.get(b.tc, path)) }
  bench.contains(get("/"), "<main id=\"own\">")
  bench.contains(get("/"), "Fresh: from lyngl")
  bench.contains(get("/blog/hello"), "Old: hello")
  let missing = testing.get(b.tc, "/nothing")
  missing.status |> should.equal(404)
  bench.contains(testing.body_str(missing), "nothing here")

  // A rename changes no address and leaves nothing of the old file
  app.hot(b.app) |> should.be_ok
  let ui = b.dir <> "/ui/components/old."
  let assert Ok(text) = ffi.read_file_utf8(ui <> "lyngl")
  ffi.write_file_utf8(ui <> "lgleam", text) |> should.be_ok
  ffi.delete_file(ui <> "lyngl") |> should.be_ok
  bench.contains(get("/blog/hi"), "Old: hi")
  list.map(admin_item.functions(b.dir), fn(f) { f.spec.source_file })
  |> list.filter(string.contains(_, "old.lyngl"))
  |> should.equal([])
}

/// Studio and the Admin Console know both kinds, and the project's own extension.
pub fn studio_and_the_console_test() {
  let made = fn(setting) {
    use b <- bench.with(
      "extension studio",
      [
        #("lyn.json", "{" <> setting <> "}"),
        #("ui/pages/index.lgleam", page("Home", "<p>x</p>")),
        #(
          "ui/components/admin.lgleam",
          "module app/components\n\n/// @Server\npub fn ext_clean() -> Int {\n  return 1\n}\n",
        ),
      ],
      fn(b) {
        app.enable_studio(b.app) |> should.be_ok
        app.configure_admin(b.app, admin.default_config())
      },
    )
    let ext = config.load(b.dir).extension
    let file_ext = fn(answer: #(Int, json.JVal)) {
      json.get(json.get(answer.1, "framework"), "fileExt")
    }
    file_ext(bench.studio(b, "overview", JNull))
    |> should.equal(JStr("." <> ext))
    let console = bench.admin(b, "schema", JNull)
    file_ext(console) |> should.equal(JStr("." <> ext))
    // (a file that is called admin holds functions for administrators)
    bench.contains(json.encode(console.1), "ext_clean")
    let exported =
      bench.studio(
        b,
        "ui/export",
        JObj([#("file", JStr("ui/pages/index.lgleam"))]),
      )
    exported.0 |> should.equal(200)
  }
  made("")
  made("\"extension\": \"lgleam\"")
}

pub fn a_component_in_two_files_test() {
  use dir <- in_folder([
    #("ui/pages/about.lyngl", page("About", "<p>one</p>")),
    #("ui/pages/about.lgleam", page("About", "<p>two</p>")),
  ])
  let assert [#(file, why), ..] = problems(dir)
  bench.contains(file <> " " <> why, "about.lgleam")
  bench.contains(file <> " " <> why, "about.lyngl")
}

/// Only one of them would ever be shown.
pub fn what_may_be_there_once_test() {
  let two = fn(first, second, says) {
    use dir <- in_folder([
      #(first, page("One", "<p>1</p>")),
      #(second, page("Two", "<p>2</p>")),
    ])
    let assert [#(file, why)] = problems(dir)
    list.each([first, second], fn(path) {
      bench.contains(file <> " " <> why, path)
    })
    bench.contains(why, says)
  }
  two("ui/pages/about.lgleam", "ui/pages/about.lyngl", "the address /about")
  two("ui/pages/about.lyngl", "ui/pages/about/index.lyngl", "/about")
  two("ui/pages/p/[id].lyngl", "ui/pages/p/[slug].lyngl", "the address /p/")
  two("ui/pages/p/[...a].lyngl", "ui/pages/p/[...b].lyngl", "the address /p/")
  two("ui/pages/layout.lgleam", "ui/pages/layout.lyngl", "a layout already")
  two("ui/pages/shop/layout.lgleam", "ui/pages/shop/Layout.lyngl", "a layout")
  two("ui/pages/404.lgleam", "ui/pages/not_found.lyngl", "isn't found already")

  // An address of `@Route`, wherever the component is
  let routed = fn(name, path, params) {
    "module app/pages\n\n/// @Route(\""
    <> path
    <> "\")\npub fn "
    <> name
    <> "("
    <> params
    <> ") {\n  return <p>x</p>\n}\n"
  }
  let both = fn(first, second) {
    use dir <- in_folder([
      #("ui/components/first.lyngl", first),
      #("ui/pages/news.lyngl", second),
    ])
    let found = list.map(problems(dir), fn(p) { p.1 })
    found
    |> list.map(string.contains(_, " has the address "))
    |> list.length
    |> should.equal(list.length(found))
    ffi.kv_put("test:found", list.length(found))
  }
  let found = fn() -> Int {
    result.unwrap(ffi.kv_get("test:found") |> result.map(ffi.unsafe_coerce), -1)
  }
  both(routed("Other", "/news/", ""), page("News", "<p>x</p>"))
  found() |> should.equal(1)
  both(routed("Other", "/a", ""), routed("News", "/a", ""))
  found() |> should.equal(1)
  both(routed("Other", "/{id}", "id: Int"), routed("News", "/{n}", "n: Int"))
  found() |> should.equal(1)
  // What isn't the same: numbers and any text, another folder's layout, one page twice
  both(routed("Other", "/{id}", "id: Int"), routed("News", "/{n}", "n: String"))
  found() |> should.equal(0)
  both(routed("Other", "/b", ""), page("News", "<p>x</p>"))
  found() |> should.equal(0)
  ffi.kv_del("test:found")
  use dir <- in_folder([
    #("ui/pages/layout.lyngl", page("Outer", "<p>1</p>")),
    #("ui/pages/shop/layout.lyngl", page("Inner", "<p>1</p>")),
    #("ui/pages/shop/index.lyngl", page("Shop", "<p>1</p>")),
    #("ui/pages/index.lyngl", page("Home", "<p>1</p>")),
  ])
  problems(dir) |> should.equal([])
}

pub fn generators_test() {
  use dir <- in_folder([#("lyn.json", "{\"extension\": \"lgleam\"}")])
  let cfg = config.load(dir)
  let run = fn(args) { cli.run(list.append(args, [dir])) }
  let ui = dir <> "/ui/"
  run(["make:page", "News"]) |> should.equal(0)
  run(["make:component", "Badge"]) |> should.equal(0)
  list.each(["pages/news.lgleam", "components/badge.lgleam"], fn(file) {
    #(file, ffi.is_file(ui <> file)) |> should.equal(#(file, True))
  })
  ui_kit.add("DataTable", cfg, False)
  |> should.equal(Ok(ui <> "components/datatable.lgleam"))
  list.each(["Pagination", "VirtualList"], fn(name) {
    ui_kit.add(name, cfg, False) |> should.be_ok
  })

  // The component is there already, in a file with the other extension: it is refused,
  // or replaced in its place, but never written beside it
  let other = config.ProjectConfig(..cfg, extension: "lyngl")
  let assert Error(why) = ui_kit.add("DataTable", other, False)
  bench.contains(why, "ui/components/datatable.lgleam")
  ui_kit.add("DataTable", other, True)
  |> should.equal(Ok(ui <> "components/datatable.lgleam"))
  ui_kit.is_installed(other, "DataTable") |> should.be_true
  ffi.write_file_utf8(dir <> "/lyn.json", "{}") |> should.be_ok
  run(["make:page", "News"]) |> should.equal(1)
  run(["make:component", "Badge"]) |> should.equal(1)

  // A bundle takes the project's extension
  let assert Ok(bundle) = ui_kit.export(ui <> "components/badge.lgleam", [])
  ffi.delete_file(ui <> "components/badge.lgleam") |> should.be_ok
  ui_kit.install(json.encode(bundle), cfg, False)
  |> should.equal(Ok(ui <> "components/badge.lgleam"))
  let out = ui <> "components/badge.lyn-ui.json"
  cli.run(["ui:export", ui <> "components/badge.lgleam"]) |> should.equal(0)
  ffi.is_file(out) |> should.be_true

  db.connect("sqlite::memory:") |> should.be_ok
  let options =
    crud.Options(
      fields: "name:string",
      virtual: False,
      auth: False,
      public: False,
      overwrite: False,
    )
  let assert Ok(made) = crud.generate("Gadget", cfg, options)
  made.path |> should.equal("ui/pages/gadgets.lgleam")
  let assert Error(why) = crud.generate("Gadget", other, options)
  bench.contains(why, "ui/pages/gadgets.lgleam is there already")
  db.execute("CREATE TABLE gadgets (id INTEGER PRIMARY KEY, name TEXT)", [])
  |> should.be_ok
  let assert Ok(made) =
    crud.generate("Gadget", other, crud.Options(..options, overwrite: True))
  made.path |> should.equal("ui/pages/gadgets.lgleam")
  problems(dir) |> should.equal([])
  project.discover_lyngl_files(cfg)
  |> list.filter(string.ends_with(_, ".lyngl"))
  |> should.equal([])

  // No page at an address that another one has
  bench.write(dir, [#("ui/pages/toys/index.lyngl", page("Toys", "<p>x</p>"))])
  let assert Error(why) = crud.generate("Toy", cfg, options)
  bench.contains(why, "ui/pages/toys/index.lyngl")
  ffi.is_file(ui <> "pages/toys.lgleam") |> should.be_false
}

/// The project's extension counts, not the repository's.
pub fn components_from_a_repository_test() {
  let sha = string.repeat("a", 40)
  let install = fn(setting, file, path) {
    use dir <- in_folder([#("lyn.json", "{" <> setting <> "}")])
    ui_kit.set_fetch(fn(url) {
      case string.contains(url, "/commits/") {
        True -> Ok(#(200, <<"{\"sha\": \"", sha:utf8, "\"}">>))
        False -> Ok(#(200, <<card("Chip"):utf8>>))
      }
    })
    let done =
      ui_kit.remote_install(
        file,
        "some/parts",
        "main",
        "",
        config.load(dir),
        False,
      )
    case path {
      "" -> {
        let assert Error(why) = done
        bench.contains(why, "Only .lyngl, .lgleam or .lyn-ui.json")
      }
      _ ->
        result.map(done, fn(d) { d.path })
        |> should.equal(Ok(dir <> "/" <> path))
    }
  }
  let new = "\"extension\": \"lgleam\""
  install(new, "components/chip.lyngl", "ui/components/chip.lgleam")
  install("", "components/chip.lgleam", "ui/components/chip.lyngl")
  install("", "components/chip.gleam", "")
  install("", "components/../chip.lgleam", "")
  install("", "chip.lgleam.erl", "")
}

pub fn new_apps_test() {
  use dir <- in_folder([])
  list.each(["", ".lgleam", "gleam", "LGLEAM", "../x"], fn(wrong) {
    cli.run(["new", dir <> "/wrong", "--ext=" <> wrong]) |> should.equal(1)
  })
  ffi.file_exists(dir <> "/wrong") |> should.be_false
  let made = fn(args, extension) {
    let app = dir <> "/app-" <> extension
    cli.run(["new", app, ..args]) |> should.equal(0)
    let cfg = config.load(app)
    let files = project.discover_lyngl_files(cfg)
    #(cfg.extension, cfg.problems, list.length(files), problems(app))
    |> should.equal(#(extension, [], 7, []))
    list.each(files, fn(f) {
      string.ends_with(f, "." <> extension) |> should.be_true
    })
    let assert Ok(text) = ffi.read_file_utf8(app <> "/lyn.json")
    bench.contains(text, "\"extension\": \"" <> extension <> "\"")
  }
  made(["--ext=lgleam"], "lgleam")
  made([], "lyngl")
  ffi.rm_rf(dir <> "/app-lgleam")
  made(["--ext", "lgleam"], "lgleam")
}

pub fn a_save_is_seen_test() {
  use dir <- in_folder([
    #("ui/pages/index.lgleam", page("Home", "<p>one</p>")),
    #("ui/pages/notes.txt", "a"),
  ])
  let print = fn() {
    json.get_str(dev.hmr_fingerprint(dev.HmrState(dir, dir)), "code", "")
  }
  let before = print()
  bench.write(dir, [#("ui/pages/notes.txt", "bbb")])
  print() |> should.equal(before)
  bench.write(dir, [
    #("ui/pages/index.lgleam", page("Home", "<p>one, two</p>")),
  ])
  let changed = print()
  { changed != before } |> should.be_true
  bench.write(dir, [#("ui/pages/more.lgleam", page("More", "<p>x</p>"))])
  { print() != changed } |> should.be_true
}

pub fn the_editor_test() {
  use dir <- in_folder([
    #("lyn.json", "{}"),
    #("ui/pages/index.lyngl", page("Home", "<p>x</p>")),
    #("ui/components/tag.lgleam", card("Tag")),
  ])
  let file = dir <> "/ui/components/tag.lgleam"
  cli.lsp_problems(card("Tag"), file) |> should.equal([])
  let assert [_, ..] =
    cli.lsp_problems(string.replace(card("Tag"), "</b>", "</i>"), file)
  // (a file of the other kind uses it)
  let uses =
    "module app/pages\n\nimport app/components.{Tag}\n\npub fn Home() {\n  return <Tag text=\"a\" />\n}\n"
  cli.lsp_problems(uses, dir <> "/ui/pages/index.lyngl") |> should.equal([])
  let assert [_, ..] =
    cli.lsp_problems(
      string.replace(uses, "<Tag text", "<Tag txt"),
      dir <> "/ui/pages/index.lyngl",
    )
  Nil
}
