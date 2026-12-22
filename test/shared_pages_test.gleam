//// The pages of Studio and the Admin Console are the same files in every port of Lyn:
//// lyn-php's, copied as they are. Only their placeholders are filled in when they are
//// served.

import bench.{type Bench}
import gleam/list
import gleam/option.{Some}
import gleam/string
import gleeunit/should
import lyn/admin
import lyn/app
import lyn/ffi
import lyn/json.{JArr, JNull, JObj, JStr}
import lyn/port_info
import lyn/testing

/// Of lyn-php's commit 68d1559: the one place that says which files these are.
const files = [
  #(
    "studio.html",
    "04cc6107cf1c3238d978b1d9bfcdb471a52253e23639d1922503d72c4b33a1e2",
  ),
  #(
    "studio-graph.js",
    "69291bbca5b3c031b65b1c10d7aaad0e07db6b8586d3515fb286b7e72dd87d3c",
  ),
  #(
    "admin.html",
    "9db13d259400e20d6bf354fabc84efa76c0f2383d833af903db3b1ad12124925",
  ),
  #(
    "admin-login.html",
    "6bf88d207a20a44813e0b7640e2326c5bbe7a8d5819b4a17a820387a6501e530",
  ),
  #(
    "admin-forbidden.html",
    "c0b658c5f8856905640bf945a088e5dd4a6d3075995d7f436e794ab0940e8bcc",
  ),
]

pub fn the_files_are_those_of_every_port_test() {
  list.map(files, fn(f) {
    let assert Ok(bytes) = ffi.read_file_bin(ffi.cwd() <> "/priv/ui/" <> f.0)
    #(f.0, ffi.hex_encode(ffi.sha256_bin(bytes)))
  })
  |> should.equal(files)
  let assert Ok(there) = ffi.list_dir(ffi.cwd() <> "/priv/ui")
  list.sort(there, string.compare)
  |> should.equal(list.sort(list.map(files, fn(f) { f.0 }), string.compare))
}

/// The file cut at its placeholders: every part is in the served page, in this order, and
/// what stands between them is what was filled in.
fn filled_in(file: String, served: String) -> List(String) {
  let parts =
    ffi.regex_replace_all(port_info.ui_file(file), "__[A-Z_]+__", "\u{0001}")
    |> string.split("\u{0001}")
  let assert [first, ..rest] = parts
  string.starts_with(served, first) |> should.be_true
  let #(values, left) =
    list.fold(
      rest,
      #([], string.drop_start(served, string.length(first))),
      fn(acc, part) {
        case part {
          "" -> #([acc.1, ..acc.0], "")
          _ -> {
            let assert Ok(#(value, after)) = string.split_once(acc.1, part)
            #([value, ..acc.0], after)
          }
        }
      },
    )
  left |> should.equal("")
  list.reverse(values)
}

fn both(b: Bench) -> Nil {
  app.enable_studio(b.app) |> should.be_ok
  app.enable_admin(b.app, "")
}

pub fn studio_serves_the_file_with_the_graph_in_it_test() {
  use b <- bench.with("pages-studio", [], both)
  let res = testing.get(b.tc, "/_lyn/studio")
  bench.is(res, 200)
  filled_in("studio.html", testing.body_str(res))
  |> should.equal([port_info.ui_file("studio-graph.js")])
}

/// A title that would leave its place in the page, if it could
const evil =
  "</title></script><script>alert(\"1\")</script> __ADMIN_PREFIX__ é 😀"

const shown =
  "&lt;/title&gt;&lt;/script&gt;&lt;script&gt;alert(&quot;1&quot;)&lt;/script&gt; __ADMIN_PREFIX__ é 😀"

pub fn the_console_serves_the_file_with_its_title_and_address_test() {
  use b <- bench.with("pages-admin", [], fn(b) {
    app.configure_admin(
      b.app,
      admin.AdminConfig(..admin.default_config(), title: evil),
    )
  })
  let base = "\"/_lyn/admin\""
  let open = fn(path, status) {
    let res = testing.get(b.tc, path)
    bench.is(res, status)
    testing.body_str(res)
  }
  filled_in("admin.html", open("/_lyn/admin", 200))
  |> list.sort(string.compare)
  |> should.equal(
    [shown, shown, "/_lyn/admin", base] |> list.sort(string.compare),
  )
  let sign_in = filled_in("admin-login.html", open("/_lyn/admin/login", 200))
  list.length(sign_in) |> should.equal(6)
  list.count(sign_in, fn(v) { v == shown }) |> should.equal(3)
  list.contains(sign_in, base) |> should.be_true
  // (its values as JSON that a script can hold)
  list.any(sign_in, string.starts_with(_, "{\"studioUrl"))
  |> should.be_true

  app.configure_admin(
    b.app,
    admin.AdminConfig(
      ..admin.default_config(),
      title: evil,
      guard: Some(fn(_) { False }),
    ),
  )
  let refused = filled_in("admin-forbidden.html", open("/_lyn/admin", 403))
  list.count(refused, fn(v) { v == base }) |> should.equal(2)
  list.contains(refused, shown) |> should.be_true
  list.contains(
    refused,
    "Your request was rejected by the configured admin guard.",
  )
  |> should.be_true
}

/// Everything the pages ask `text` for is there, and nothing that no page asks for.
pub fn the_pages_find_every_text_test() {
  let asked = fn(file) {
    ffi.regex_find_all(port_info.ui_file(file), "\\bT\\('([A-Za-z]+)'")
    |> list.flatten
    |> list.unique
    |> list.sort(string.compare)
  }
  let given = fn(text) {
    list.map(json.get_pairs(text), fn(p) {
      let assert JStr(s) = p.1
      string.trim(s) |> should.not_equal("")
      p.0
    })
    |> list.sort(string.compare)
  }
  asked("studio.html") |> should.equal(given(port_info.studio_text()))
  asked("admin.html") |> should.equal(given(port_info.admin_text()))
}

/// The sections that Studio's page has, by its own table, are those this port says it has.
pub fn every_section_is_there_test() {
  let page = port_info.ui_file("studio.html")
  let assert [[table, ..], ..] =
    ffi.regex_find_all(page, "(?s)const SECTIONS = \\{(.*?)\\};")
  let sections =
    ffi.regex_find_all(table, "(\\w+): \\[([^\\]]*)\\]")
    |> list.flat_map(fn(m) {
      let assert [tab, names, ..] = m
      ffi.regex_find_all(names, "'(\\w+)'")
      |> list.flatten
      |> list.map(fn(n) { tab <> "." <> n })
    })
  // (these tabs have no sections)
  let sorted = list.sort(_, string.compare)
  sorted(["graph", "profiler", "diagnostics", ..sections])
  |> should.equal(sorted(port_info.studio_features))
  list.length(port_info.studio_features) |> should.equal(24)
}

pub fn a_value_is_never_read_as_a_placeholder_test() {
  port_info.fill("a __ONE__ b __TWO__ c __THREE__", [
    #("__ONE__", "__TWO__"),
    #("__TWO__", "\\1 & $0"),
  ])
  |> should.equal("a __TWO__ b \\1 & $0 c __THREE__")
}

pub fn json_in_a_script_can_not_end_it_test() {
  let v =
    JObj([
      #("a", JArr([JStr("</script><!-- \" ' & \\ \\\" /"), JNull])),
      #("é", JStr("😀\u{2028}")),
    ])
  let text = port_info.script_json(v)
  list.each(["<", ">", "&", "'"], fn(c) {
    string.contains(text, c) |> should.be_false
  })
  json.parse(text) |> should.equal(Ok(v))
}

pub fn the_console_has_nine_guides_test() {
  let sections = json.get_arr(port_info.admin_docs(), "sections")
  list.map(sections, json.get_str(_, "id", ""))
  |> should.equal([
    "quickstart", "discovery", "attributes", "groups", "types", "fields", "csv",
    "rbac", "security",
  ])
  list.each(sections, fn(s) {
    list.each(["label", "icon", "keywords", "html"], fn(k) {
      json.get_str(s, k, "") |> should.not_equal("")
    })
  })
}
