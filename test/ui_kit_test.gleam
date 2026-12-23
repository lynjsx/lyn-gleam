//// Components from the kit, from bundles and from GitHub: what is written into the
//// project and what isn't, whatever the bundle, the repository and GitHub answer.

import bench.{type Bench}
import gleam/bit_array
import gleam/list
import gleam/result
import gleam/string
import gleeunit/should
import lyn/app
import lyn/config
import lyn/ffi
import lyn/json.{type JVal, JArr, JBool, JInt, JNull, JObj, JStr}
import lyn/ui_kit

@external(erlang, "lyn_test_ffi", "in_parallel")
fn in_parallel(n: Int, run: fn(Int) -> a) -> List(a)

const sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

const badge =
  "module other/place\n\npub fn Badge(label: String) {\n  return <b class=\"badge\">{label}</b>\n}\n"

fn with(
  files: List(#(String, String)),
  test_it: fn(Bench, config.ProjectConfig) -> Nil,
) -> Nil {
  use b <- bench.with("ui kit é", files, fn(b) {
    app.enable_studio(b.app) |> should.be_ok
  })
  test_it(b, config.load(b.dir))
}

fn read(b: Bench, file: String) -> String {
  result.unwrap(ffi.read_file_utf8(b.dir <> "/" <> file), "(no file)")
}

fn why(r: Result(a, String)) -> String {
  case r {
    Ok(_) -> "it worked"
    Error(why) -> why
  }
}

fn bundle(name: String, source: String) -> JVal {
  JObj([
    #("schema", JStr("lyn-ui/v1")),
    #("name", JStr(name)),
    #("source", JStr(source)),
  ])
}

// --- The kit's own ---

pub fn the_kit_is_copied_once_test() {
  use b, cfg <- with([])
  let add = fn(name, force) {
    bench.studio(b, "ui/add", JObj([#("name", name), #("force", JBool(force))]))
  }
  let #(status, done) = add(JStr(" dataTABLE "), False)
  status |> should.equal(200)
  json.get(done, "path") |> should.equal(JStr("ui/components/datatable.lyngl"))
  json.get(done, "namespace") |> should.equal(JStr("ui/components"))
  bench.contains(
    read(b, "ui/components/datatable.lyngl"),
    "module ui/components",
  )
  ui_kit.is_installed(cfg, "DataTable") |> should.be_true
  ui_kit.is_installed(cfg, "Modal") |> should.be_false
  ui_kit.is_installed(cfg, "../x") |> should.be_false
  // The stylesheet comes with the first one; the project's own is kept
  bench.contains(read(b, "public/ui.css"), "{")
  bench.write(b.dir, [#("public/ui.css", "mine")])

  bench.write(b.dir, [#("ui/components/datatable.lyngl", "changed")])
  let again = add(JStr("DataTable"), False)
  again.0 |> should.equal(400)
  bench.contains(bench.error_of(again), "Component already exists")
  read(b, "ui/components/datatable.lyngl") |> should.equal("changed")
  add(JStr("DataTable"), True).0 |> should.equal(200)
  { read(b, "ui/components/datatable.lyngl") != "changed" } |> should.be_true
  read(b, "public/ui.css") |> should.equal("mine")

  bench.contains(
    bench.error_of(add(JStr("Nope\u{0000}</script>"), False)),
    "Unknown UI component",
  )
  bench.error_of(add(JNull, False))
  |> should.equal("Component name is required")
  add(JInt(5), False).0 |> should.equal(400)
  { ui_kit.stylesheet(cfg) == b.dir <> "/public/ui.css" } |> should.be_true
}

/// Two at once: one writes the file, the other says it is there.
pub fn the_same_component_twice_at_once_test() {
  use _, cfg <- with([])
  in_parallel(4, fn(_) { result.is_ok(ui_kit.add("Badge", cfg, False)) })
  |> list.filter(fn(ok) { ok })
  |> should.equal([True])
}

/// Another components folder: its files take its module.
pub fn the_components_folder_is_the_module_test() {
  let module = fn(dir) {
    ui_kit.components_module(
      config.ProjectConfig(..config.load("/x"), components_dir: dir),
    )
  }
  module("ui/components") |> should.equal("ui/components")
  module("My Parts/2nd/Bits é") |> should.equal("my_parts/bits_")
  module("/") |> should.equal("components")
}

pub fn names_of_files_test() {
  let ok = fn(name) { ui_kit.file_name(name) }
  list.map(["StarRating", "star-rating", " star rating "], ok)
  |> list.unique
  |> should.equal([Ok("star_rating")])
  ok("DataTable") |> should.equal(Ok("datatable"))
  ok("H1Title") |> should.equal(Ok("h1_title"))
  list.each(
    [
      "",
      " ",
      "../evil",
      "a/b",
      "a\\b",
      "..",
      "é",
      "1st",
      "___",
      string.repeat("a", 101),
    ],
    fn(name) { ok(name) |> should.be_error },
  )
}

// --- Bundles ---

pub fn a_bundle_becomes_a_component_of_this_project_test() {
  use b, cfg <- with([])
  // Windows line endings, and the module of the project it came from
  let source = string.replace(badge, "\n", "\r\n")
  ui_kit.install(json.encode(bundle("StarBadge", source)), cfg, False)
  |> should.equal(Ok(b.dir <> "/ui/components/star_badge.lyngl"))
  read(b, "ui/components/star_badge.lyngl")
  |> should.equal(string.replace(badge, "other/place", "ui/components"))
  // One without a module gets the line
  let bare = "pub fn Plain() {\n  return <i>Ü 🙂</i>\n}\n"
  ui_kit.install(json.encode(bundle("Plain", bare)), cfg, False)
  |> should.be_ok
  read(b, "ui/components/plain.lyngl")
  |> should.equal("module ui/components\n\n" <> bare)
}

pub fn what_isnt_a_bundle_writes_nothing_test() {
  use b, cfg <- with([])
  let refused = fn(text, says) {
    bench.contains(why(ui_kit.install(text, cfg, True)), says)
  }
  list.each(["", "[]", "null", "\"x\"", "{", "\u{0000}"], refused(
    _,
    "not a JSON object",
  ))
  refused("{}", "Unsupported UI bundle schema")
  refused("{\"schema\": \"lyn-ui/v2\"}", "Unsupported UI bundle schema")
  refused("{\"schema\": 1}", "Unsupported UI bundle schema")
  let with_fields = fn(fields) {
    json.encode(JObj([#("schema", JStr("lyn-ui/v1")), ..fields]))
  }
  refused(with_fields([#("name", JInt(1))]), "\"name\" must be text")
  refused(
    with_fields([#("name", JStr("A")), #("source", JArr([]))]),
    "\"source\" must be text",
  )
  refused(with_fields([#("name", JStr("A"))]), "missing component source")
  refused(json.encode(bundle("../evil", badge)), "Invalid component name")
  refused(json.encode(bundle("", badge)), "Invalid component name")
  refused(json.encode(bundle("x", "pub fn X() {")), "doesn't compile")
  refused(
    json.encode(bundle("x", "pub fn X() {\n  return <b>{nothing}</b>\n}\n")),
    "doesn't compile: ui/components/x.lyngl:",
  )
  refused(
    json.encode(bundle("x", "pub fn helper() {\n  return 1\n}\n")),
    "No Lyn components found",
  )
  refused(
    json.encode(bundle("x", "pub fn X() {\n  return <Card title=\"a\" />\n}\n")),
    "x needs Card, which this project doesn't have",
  )
  refused(
    json.encode(bundle("x", badge <> string.repeat("// é\n", 40_000))),
    "larger than 200,000 bytes",
  )
  ffi.file_exists(b.dir <> "/ui/components") |> should.be_false

  // With Card there it is fine
  ui_kit.add("Card", cfg, False) |> should.be_ok
  bundle("x", "pub fn X() {\n  return <Card title=\"a\">b</Card>\n}\n")
  |> json.encode
  |> ui_kit.install(cfg, False)
  |> result.is_ok
  |> should.be_true
}

/// A symbolic link in the components folder leads elsewhere: not written through.
pub fn not_through_a_link_test() {
  use b, cfg <- with([#("outside.txt", "kept"), #("ui/components/a.txt", "")])
  let link = fn(target, at) {
    bench.run(
      "/bin/ln",
      ["-s", b.dir <> "/" <> target, b.dir <> "/" <> at],
      5000,
    )
    Nil
  }
  link("outside.txt", "ui/components/badge.lyngl")
  let answer = why(ui_kit.add("Badge", cfg, True))
  bench.contains(answer, "symbolic link")
  read(b, "outside.txt") |> should.equal("kept")
}

/// A folder that can't be written says so, and nothing is half there.
pub fn a_folder_that_is_read_only_test() {
  use b, cfg <- with([#("ui/components/a.txt", "")])
  let mode = fn(mode) {
    bench.run("/bin/chmod", [mode, b.dir <> "/ui/components"], 5000)
  }
  mode("500")
  let answer = ui_kit.add("Badge", cfg, False)
  let list = ffi.list_dir(b.dir <> "/ui/components")
  mode("700")
  // (root may write anywhere)
  case answer {
    Error(why) -> {
      bench.contains(why, "Could not write ui/components/badge.lyngl")
      list |> should.equal(Ok(["a.txt"]))
    }
    Ok(_) -> Nil
  }
}

pub fn a_file_as_a_bundle_test() {
  let card =
    "module app/parts\n\npub fn Tile(title: String) {\n  return <div>{title}<Badge label=\"é\" /></div>\n}\n\npub fn Badge(label: String) {\n  return <b>{label}</b>\n}\n"
  let user =
    "module app/users\n\nimport app/parts.{Badge}\n\npub fn UserLine(name: String) {\n  return <p><Badge label={name} /></p>\n}\n"
  use b, _ <- with([
    #("src/app/parts.lyngl", card),
    #("src/app/users.lyngl", user),
    #(
      "src/app/none.lyngl",
      "module app/none\n\npub fn helper() {\n  return 1\n}\n",
    ),
    #("secret.txt", "s3cret"),
    #("elsewhere/other.lyngl", card),
  ])
  bench.run(
    "/bin/ln",
    ["-s", b.dir <> "/elsewhere/other.lyngl", b.dir <> "/src/app/link.lyngl"],
    5000,
  )
  let export = fn(fields) { bench.studio(b, "ui/export", JObj(fields)) }
  let done =
    export([
      #("file", JStr("/src/app/parts.lyngl")),
      #("name", JStr("Tile <b> é")),
      #("author", JStr("Zoë")),
    ])
  done.0 |> should.equal(200)
  let made = json.get(done.1, "bundle")
  json.get(made, "name") |> should.equal(JStr("Tile <b> é"))
  json.get(made, "author") |> should.equal(JStr("Zoë"))
  json.get(made, "version") |> should.equal(JStr("1.0.0"))
  json.get(made, "source") |> should.equal(JStr(card))
  json.get(made, "components")
  |> should.equal(JArr([JStr("Tile"), JStr("Badge")]))
  json.has_key(made, "requires") |> should.be_false
  let needs = export([#("file", JStr("src/app/users.lyngl"))])
  json.get(json.get(needs.1, "bundle"), "requires")
  |> should.equal(JArr([JStr("Badge")]))

  let refused = fn(file, status) {
    let answer = export([#("file", file)])
    answer.0 |> should.equal(status)
    string.contains(json.encode(answer.1), "s3cret") |> should.be_false
  }
  list.each(
    [
      JNull,
      JStr(""),
      JStr("/"),
      JStr("src/../secret.txt"),
      JStr("src/app/parts.lyngl\u{0000}.txt"),
    ],
    refused(_, 400),
  )
  refused(JInt(1), 404)
  refused(JArr([]), 422)
  list.each(
    [
      "secret.txt",
      "elsewhere/other.lyngl",
      "src/app/link.lyngl",
      "src/app/gone.lyngl",
      b.dir <> "/src/app/parts.lyngl",
    ],
    fn(f) { refused(JStr(f), 404) },
  )
  refused(JStr("src/app/none.lyngl"), 400)
  // A name that no other project could install
  export([#("file", JStr("src/app/parts.lyngl")), #("name", JStr("../x"))]).0
  |> should.equal(400)
}

// --- GitHub ---

/// GitHub with these files at `sha`; anything else is as `other` says.
fn github(
  files: List(#(String, String)),
  other: fn(String) -> Result(#(Int, BitArray), String),
) -> Nil {
  use url <- ui_kit.set_fetch
  let raw = "https://raw.githubusercontent.com/some/parts/" <> sha <> "/"
  case string.contains(url, "/commits/"), string.split_once(url, raw) {
    True, _ -> {
      let answer = other(url)
      case answer {
        Ok(#(404, <<>>)) -> Ok(#(200, <<"{\"sha\": \"", sha:utf8, "\"}">>))
        _ -> answer
      }
    }
    _, Ok(#("", file)) ->
      case list.key_find(files, file) {
        Ok(text) -> Ok(#(200, <<text:utf8>>))
        Error(_) -> other(url)
      }
    _, _ -> other(url)
  }
}

fn nothing_else(_: String) -> Result(#(Int, BitArray), String) {
  Ok(#(404, <<>>))
}

fn always(
  answer: Result(#(Int, BitArray), String),
) -> fn(String) -> Result(#(Int, BitArray), String) {
  fn(_) { answer }
}

fn listed(b: Bench) -> #(Int, JVal) {
  bench.studio(b, "ui/remote?repo=some/parts&refresh=1", JNull)
}

fn names(answer: #(Int, JVal)) -> List(String) {
  json.get_arr(answer.1, "items") |> list.map(json.get_str(_, "name", "?"))
}

pub fn a_registry_that_is_anybodys_test() {
  use b, _ <- with([])
  let entry = fn(fields) { JObj([#("file", JStr("/x/ok.lyngl")), ..fields]) }
  let registry =
    JObj([
      #(
        "components",
        JArr([
          JNull,
          JStr("x"),
          JObj([]),
          JObj([#("file", JInt(1))]),
          JObj([#("file", JStr("../../etc/passwd"))]),
          JObj([#("file", JStr("a.php"))]),
          JObj([#("file", JStr("a?b.lyngl"))]),
          entry([
            #("name", JStr("<img src=x> é")),
            #("version", JInt(2)),
            #("description", JArr([])),
            #("website", JStr("javascript:alert(1)")),
            #("tags", JArr([JStr("A"), JInt(3), JNull, JStr(""), JObj([])])),
            #("demo", JStr("../demo.lyngl")),
            #("docs", JStr("a.exe")),
            #("image", JStr("shot.html")),
            #("contributor", JStr("not an object")),
          ]),
          JObj([
            #("file", JStr("two words.lyn-ui.json")),
            #("image", JStr("/a b/shot.PNG")),
            #("demo", JStr("d.demo.lyngl")),
            #(
              "contributor",
              JObj([
                #("name", JStr("Ann")),
                #("website", JStr("https://ann.example/x")),
                #("date", JStr("2026-01-02")),
              ]),
            ),
          ]),
        ]),
      ),
    ])
  github([#("registry.json", json.encode(registry))], nothing_else)
  let answer = listed(b)
  answer.0 |> should.equal(200)
  json.get(answer.1, "source") |> should.equal(JStr("registry.json"))
  let assert [first, second] = json.get_arr(answer.1, "items")
  let is = fn(item, fields) {
    list.each(fields, fn(f: #(String, JVal)) {
      #(f.0, json.get(item, f.0)) |> should.equal(f)
    })
  }
  is(first, [
    #("name", JStr("<img src=x> é")),
    #("file", JStr("x/ok.lyngl")),
    #("version", JStr("2")),
    #("description", JStr("")),
    #("category", JStr("General")),
    #("author", JStr("some")),
    #("website", JNull),
    #("tags", JArr([JStr("A"), JStr("3")])),
    #("demo", JNull),
    #("docs", JNull),
    #("image", JNull),
    #("imageUrl", JNull),
    #("installed", JBool(False)),
  ])
  is(second, [
    #("name", JStr("two words")),
    #("kind", JStr("bundle")),
    #("author", JStr("Ann")),
    #("website", JStr("https://ann.example/x")),
    #("contributedAt", JStr("2026-01-02")),
    #("demo", JStr("d.demo.lyngl")),
    #(
      "imageUrl",
      JStr(
        "https://raw.githubusercontent.com/some/parts/"
        <> sha
        <> "/a%20b/shot.PNG",
      ),
    ),
  ])
  json.get(answer.1, "tags") |> should.equal(JArr([JStr("3"), JStr("a")]))

  // A bare list is one too
  github([#("registry.json", "[{\"file\": \"b.lyngl\"}]")], nothing_else)
  names(listed(b)) |> should.equal(["b"])
}

pub fn a_repository_without_a_registry_test() {
  use b, _ <- with([])
  let tree = fn(paths) {
    let blob = fn(p) { JObj([#("type", JStr("blob")), #("path", JStr(p))]) }
    json.encode(
      JObj([
        #(
          "tree",
          JArr([
            JObj([#("type", JStr("tree")), #("path", JStr("x.lyngl"))]),
            JNull,
            ..list.map(paths, blob)
          ]),
        ),
      ]),
    )
  }
  let paths = [
    "README.md", "components/data-grids/Grid/component/grid.lyngl",
    "components/data-grids/Grid/component/second.lyngl",
    "components/data-grids/Grid/demo/grid.demo.lyngl",
    "components/data-grids/Grid/docs/grid.md",
    "components/data-grids/Grid/preview/grid.webp",
    "components/data-grids/Grid/preview/readme.txt", "Alone/component/a.lyngl",
    "components/NoFile/docs/x.md", "lib/loose.lyngl", "root.lyngl",
  ]
  github([#("registry.json", "not JSON")], fn(url) {
    case string.contains(url, "/git/trees/" <> sha <> "?recursive=1") {
      True -> Ok(#(200, bit_array.from_string(tree(paths))))
      False -> nothing_else(url)
    }
  })
  let answer = listed(b)
  json.get(answer.1, "source") |> should.equal(JStr("github-tree"))
  names(answer) |> should.equal(["Alone", "Grid", "loose", "root"])
  json.get(answer.1, "categories")
  |> should.equal(
    JArr(list.map(["Components", "Data grids", "General", "Lib"], JStr)),
  )
  let assert Ok(grid) =
    list.find(json.get_arr(answer.1, "items"), fn(i) {
      json.get(i, "name") == JStr("Grid")
    })
  json.get_str(grid, "file", "")
  |> should.equal("components/data-grids/Grid/component/grid.lyngl")
  json.get_str(grid, "demo", "")
  |> should.equal("components/data-grids/Grid/demo/grid.demo.lyngl")
  bench.contains(json.get_str(grid, "imageUrl", ""), "/preview/grid.webp")

  // A repository with nothing in it, one that isn't there, and an answer that is junk
  github([], nothing_else)
  list.each([listed(b)], fn(a) {
    a.0 |> should.equal(200)
    json.get(a.1, "empty") |> should.equal(JBool(True))
    json.get(a.1, "commit") |> should.equal(JStr(sha))
  })
  ui_kit.set_fetch(always(Ok(#(422, <<>>))))
  json.get(listed(b).1, "commit") |> should.equal(JNull)
  github([], fn(url) {
    case string.contains(url, "/git/trees/") {
      True -> Ok(#(200, <<255, 0, 1>>))
      False -> nothing_else(url)
    }
  })
  names(listed(b)) |> should.equal([])
}

/// GitHub can't be reached, has had enough, or answers something else.
pub fn when_github_has_trouble_test() {
  use b, _ <- with([])
  let says = fn(answer, text) {
    ui_kit.set_fetch(always(answer))
    list.each(
      [
        listed(b),
        bench.studio(b, "ui/remote/preview?repo=some/parts&file=a.lyngl", JNull),
        bench.studio(
          b,
          "ui/remote/install",
          JObj([#("repo", JStr("some/parts")), #("file", JStr("a.lyngl"))]),
        ),
      ],
      fn(a) {
        a.0 |> should.equal(400)
        bench.contains(bench.error_of(a), text)
      },
    )
  }
  says(Error("nxdomain"), "Could not reach GitHub: nxdomain")
  says(Ok(#(403, <<"{}">>)), "(HTTP 403): GitHub answers only some requests")
  says(Ok(#(429, <<>>)), "Try again later")
  says(Ok(#(500, <<>>)), "to a commit (HTTP 500)")
  says(Ok(#(301, <<>>)), "has moved on GitHub")
  says(Ok(#(404, <<>>)), "GitHub has no public repository some/parts. Check")
  says(Ok(#(200, <<"<html>">>)), "Could not resolve some/parts@main")
  says(Ok(#(200, <<"{\"sha\": 5}">>)), "Could not resolve")
  says(Ok(#(200, <<"{\"sha\": \"../../x\"}">>)), "Could not resolve")
  says(Ok(#(200, bit_array.from_string(string.repeat("a", 5_242_881)))), "5 MB")
  // The tree is refused
  github([], fn(url) {
    case string.contains(url, "/git/trees/") {
      True -> Ok(#(403, <<>>))
      False -> nothing_else(url)
    }
  })
  bench.contains(bench.error_of(listed(b)), "Could not query GitHub repository")
  ffi.file_exists(b.dir <> "/lyn-ui.lock.json") |> should.be_false
}

/// The library that Studio offers first isn't there yet: said in words, not as GitHub's
/// 404 nor as a repository that only has nothing in it.
pub fn the_library_that_is_not_there_yet_test() {
  use b, _ <- with([])
  ui_kit.set_fetch(always(Ok(#(404, <<"{\"message\": \"Not Found\"}">>))))
  list.each(["ui/remote", "ui/remote?refresh=1"], fn(path) {
    let answer = bench.studio(b, path, JNull)
    answer.0 |> should.equal(400)
    bench.contains(
      bench.error_of(answer),
      "There is no online library of components for Gleam yet: github.com/lynjsx/gleam-components doesn't exist",
    )
    string.contains(bench.error_of(answer), "404") |> should.be_false
  })
  // Once it is there, the next look finds it
  github([], nothing_else)
  bench.studio(b, "ui/remote", JNull).0 |> should.equal(200)
}

/// What is asked for goes into an address: only an owner and a name, a branch, a file.
pub fn names_of_repositories_branches_and_files_test() {
  use b, _ <- with([])
  ui_kit.set_fetch(fn(url) { panic as { "asked for " <> url } })
  let refused = fn(query, says) {
    let answer = bench.studio(b, "ui/remote/preview?" <> query, JNull)
    answer.0 |> should.equal(400)
    bench.contains(bench.error_of(answer), says)
  }
  refused("", "File parameter is required")
  list.each(
    ["x", "a/b/c", "a/..", "-a/b", "a/b%20c", "a%0A/b", "https://x/y"],
    fn(r) { refused("file=a.lyngl&repo=" <> r, "Invalid repository") },
  )
  list.each(["../x", "-x", "a%20b", "a?b", "%00"], fn(r) {
    refused("file=a.lyngl&branch=" <> r, "Invalid branch")
  })
  list.each(
    ["../a.lyngl", "a%5Cb.lyngl", "a.png", "a.lyngl%00", "a%3Fb.lyngl", "x"],
    fn(f) { refused("file=" <> f, "Invalid remote component file path") },
  )
}

pub fn the_list_is_kept_for_a_while_test() {
  use b, _ <- with([])
  let ask = fn(refresh) {
    bench.studio(b, "ui/remote?repo=some/parts&refresh=" <> refresh, JNull)
  }
  github([#("registry.json", "[{\"file\": \"one.lyngl\"}]")], nothing_else)
  names(ask("0")) |> should.equal(["one"])
  ui_kit.set_fetch(always(Error("offline")))
  let kept = ask("0")
  names(kept) |> should.equal(["one"])
  json.get(kept.1, "cached") |> should.equal(JBool(True))
  ask("1").0 |> should.equal(400)
  // Something else in the cache's file is no list
  let assert Ok(files) =
    ffi.list_dir(config.resolve(b.dir, config.load(b.dir).cache_dir))
  let assert Ok(file) =
    list.find(files, fn(f) { string.starts_with(f, "remote-ui-") })
  list.each(["", "[]", "{\"items\": 1}", "{"], fn(junk) {
    bench.write(b.dir, [#(config.load(b.dir).cache_dir <> "/" <> file, junk)])
    ask("0").0 |> should.equal(400)
  })
}

fn install(b: Bench, fields: List(#(String, JVal))) -> #(Int, JVal) {
  bench.studio(
    b,
    "ui/remote/install",
    JObj([#("repo", JStr("some/parts")), ..fields]),
  )
}

/// The commit that was looked at is what is installed, and the lock file says so.
pub fn what_is_installed_is_what_was_looked_at_test() {
  use b, _ <- with([])
  github(
    [
      #("badge.lyngl", badge),
      #(
        "kit.lyn-ui.json",
        json.encode(bundle(
          "Kit Star",
          string.replace(badge, "Badge", "KitStar"),
        )),
      ),
      #("broken.lyn-ui.json", "[1]"),
    ],
    nothing_else,
  )
  let done = install(b, [#("file", JStr("/badge.lyngl"))])
  done.0 |> should.equal(200)
  json.get(done.1, "path") |> should.equal(JStr("ui/components/badge.lyngl"))
  json.get(done.1, "commit") |> should.equal(JStr(sha))
  let hash = ffi.sha256_hex(badge)
  json.get(done.1, "sha256") |> should.equal(JStr(hash))
  let locked = fn(file) {
    let assert Ok(lock) = json.parse(read(b, "lyn-ui.lock.json"))
    json.get(json.get(lock, "components"), file)
  }
  let first = locked("ui/components/badge.lyngl")
  json.get(first, "sourceSha256") |> should.equal(JStr(hash))
  json.get(first, "commit") |> should.equal(JStr(sha))
  json.get(first, "repo") |> should.equal(JStr("some/parts"))
  json.get(first, "sha256")
  |> should.equal(JStr(ffi.sha256_hex(read(b, "ui/components/badge.lyngl"))))

  install(b, [#("file", JStr("kit.lyn-ui.json")), #("commit", JStr(sha))]).0
  |> should.equal(200)
  json.get(locked("ui/components/kit_star.lyngl"), "file")
  |> should.equal(JStr("kit.lyn-ui.json"))
  // (and the first is still recorded)
  locked("ui/components/badge.lyngl") |> should.equal(first)

  let refused = fn(fields, status, says) {
    let answer = install(b, fields)
    answer.0 |> should.equal(status)
    bench.contains(bench.error_of(answer), says)
  }
  let file = #("file", JStr("badge.lyngl"))
  refused([], 400, "Component file is required")
  refused(
    [#("file", JStr("a.md"))],
    400,
    "Only .lyngl, .lgleam or .lyn-ui.json",
  )
  refused([#("file", JStr("gone.lyngl"))], 400, "Could not fetch gone.lyngl")
  refused([#("file", JStr("broken.lyn-ui.json"))], 400, "not a JSON object")
  refused([file], 400, "already exists")
  list.each(["main", "abc", sha <> "\n", sha <> "0"], fn(commit) {
    refused([file, #("commit", JStr(commit))], 422, "full commit id")
  })
  refused([file, #("commit", JInt(1))], 422, "commit")
  refused([file, #("force", JStr("yes"))], 422, "force")
  let forced = [file, #("force", JBool(True))]
  install(b, forced).0 |> should.equal(200)

  // The same commit with another content: changed on the way
  github([#("badge.lyngl", badge <> "\n// more\n")], nothing_else)
  refused(forced, 400, "doesn't match the sha256 in lyn-ui.lock.json")
  string.contains(read(b, "ui/components/badge.lyngl"), "more")
  |> should.be_false
  // A lock file that can't be read isn't replaced
  list.each(["{", "[]", "{\"components\": 5}"], fn(junk) {
    bench.write(b.dir, [#("lyn-ui.lock.json", junk)])
    refused(forced, 400, "is not a Lyn UI lock file")
    read(b, "lyn-ui.lock.json") |> should.equal(junk)
  })
  bench.write(b.dir, [#("lyn-ui.lock.json", " \n")])
  install(b, forced).0 |> should.equal(200)
}

/// Several at once: each is in the lock file afterwards.
pub fn installed_at_the_same_time_test() {
  use b, _ <- with([])
  let files = ["one", "two", "three", "four"]
  github(
    list.map(files, fn(n) {
      #(n <> ".lyngl", badge |> string.replace("Badge", string.capitalise(n)))
    }),
    nothing_else,
  )
  in_parallel(4, fn(i) {
    let assert [name, ..] = list.drop(files, { i + 3 } % 4)
    install(b, [#("file", JStr(name <> ".lyngl"))]).0
  })
  |> should.equal([200, 200, 200, 200])
  let assert Ok(lock) = json.parse(read(b, "lyn-ui.lock.json"))
  json.get_pairs(json.get(lock, "components"))
  |> list.map(fn(p) { p.0 })
  |> list.sort(string.compare)
  |> should.equal(list.sort(
    list.map(files, fn(n) { "ui/components/" <> n <> ".lyngl" }),
    string.compare,
  ))
}

/// raw.githubusercontent.com has trouble: the API has the same file.
pub fn the_other_way_to_a_file_test() {
  use b, _ <- with([])
  let with_api = fn(answer) {
    github([], fn(url) {
      case string.contains(url, "/contents/badge.lyngl?ref=" <> sha) {
        True -> answer
        False ->
          case string.contains(url, "raw.") {
            True -> Ok(#(503, <<>>))
            False -> nothing_else(url)
          }
      }
    })
    bench.studio(b, "ui/remote/preview?repo=some/parts&file=badge.lyngl", JNull)
  }
  let encoded = bit_array.base64_encode(<<badge:utf8>>, True)
  let #(a, z) = #(string.slice(encoded, 0, 60), string.drop_start(encoded, 60))
  let content = json.encode(JObj([#("content", JStr(a <> "\n" <> z))]))
  let answer = with_api(Ok(#(200, <<content:utf8>>)))
  answer.0 |> should.equal(200)
  json.get(answer.1, "source") |> should.equal(JStr(badge))
  list.each(
    [
      Ok(#(200, <<"{\"content\": \"***\"}">>)),
      Ok(#(200, <<"{}">>)),
      Ok(#(500, <<>>)),
      Error("x"),
    ],
    fn(answer) {
      bench.contains(bench.error_of(with_api(answer)), "(HTTP 503)")
    },
  )
}
