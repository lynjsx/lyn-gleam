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
import lyn/env
import lyn/ffi
import lyn/json.{JArr, JNull, JObj, JStr}
import lyn/port_info
import lyn/testing

/// Of lyn-php's commit cfac13e: the one place that says which files these are.
const files = [
  #(
    "studio.html",
    "1af507295f019ce5d2013dccbcea52c4df0565350ab44c1b7bfd67b395355c7c",
  ),
  #(
    "studio-graph.js",
    "7fa92d536a4584e9d39c6a51505d993c2cf44e47338fc7f1133c532c4e035125",
  ),
  #(
    "admin.html",
    "f9b534977f4673dbffa9e72bfd425f4fba7b3fb0e84acf7d586c30bf368269ec",
  ),
  #(
    "admin-login.html",
    "5220f7b6c6574481085bf999c6433bf12d7172de22af5c00d9eecd8f4c4ddc14",
  ),
  #(
    "admin-forbidden.html",
    "0bed1b8ecdfe8ff33415ce8d042afc007ca486075eadeed1a5bd02b8ab32e16a",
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
  list.count(refused, fn(v) { v == base }) |> should.equal(1)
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
  // (these are of features that only other ports have)
  asked("studio.html")
  |> list.filter(fn(t) { t != "tracesEmpty" && t != "workflowsEmpty" })
  |> should.equal(given(port_info.studio_text()))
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
  let not_here = ["activity.traces", "activity.workflows", "db.connections"]
  let all = [
    "graph",
    "profiler",
    "diagnostics",
    "diagnostics.files",
    ..sections
  ]
  let ours = port_info.studio_features()
  sorted(list.filter(all, fn(s) { !list.contains(not_here, s) }))
  |> should.equal(sorted(ours))
  list.length(ours) |> should.equal(28)
  // No mail is kept in production
  env.set_var("APP_ENV", "production")
  let there = port_info.studio_features()
  env.unset_var("APP_ENV")
  list.filter(ours, fn(s) { !list.contains(there, s) })
  |> should.equal(["activity.mail"])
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
