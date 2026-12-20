//// Breakpoints in events: the source map, the files that `lyngl new` writes for VS Code,
//// and `lyngl dev --reuse`.

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import lyn/app
import lyn/cli
import lyn/crypto
import lyn/dev
import lyn/ffi
import lyn/json.{JBool, JObj}
import lyn/server
import lyn/testing
import lyn/vscode

const source =
  "/// @Server
pub fn save(n: Int) {
  return \"SERVER ONLY \" + n
}

pub fn Home() {
  let count = state(0)
  let hidden = \"NOT SENT\"

  fn add(n) {
    count = count + n;
    if count > 4 {
      count = 0;
    }
  }

  return (
    <main title={hidden}>
      <button id=\"a\" onClick={() => add(1)}>{count}</button>
      <button id=\"b\" onClick={fn() {
        let next = count + 1;
        window.setTimeout(() => {
          count = next;
        }, 1);
      }}>later</button>
      <Other />
      {count > 2 ? <Other /> : null}
    </main>
  )
}

pub fn Other() {
  let n = state(1)
  return <i onClick={() => n = 2}>{n}</i>
}
"

@external(erlang, "lyn_test_ffi", "start_lyngl")
fn start_lyngl(dir: String, args: List(String)) -> Started

@external(erlang, "lyn_test_ffi", "line_like")
fn line_like(p: Started, pattern: String) -> Result(String, #(Int, String))

@external(erlang, "lyn_test_ffi", "stop_started")
fn stop_started(p: Started) -> Nil

@external(erlang, "lyn_test_ffi", "free_port")
fn free_port() -> Int

type Started

/// Each line of the code that has a place, with its line in the source; and the map
fn mapped(js: String) -> #(List(#(Int, String)), json.JVal) {
  let assert Ok(#(_, rest)) = string.split_once(js, "base64,")
  let assert [inline, ..] = string.split(string.trim(rest), "\n")
  let assert Ok(bits) = bit_array.base64_decode(inline)
  let assert Ok(text) = bit_array.to_string(bits)
  let assert Ok(map) = json.parse(text)
  let #(found, _) =
    list.zip(
      string.split(json.get_str(map, "mappings", ""), ";"),
      string.split(js, "\n") |> list.take(1000),
    )
    |> list.fold(#([], 1), fn(acc, x) {
      case x.0 {
        "" -> acc
        segment -> {
          let assert [0, 0, down, 0] = vlq(string.to_graphemes(segment), 0, 1)
          #([#(acc.1 + down, x.1), ..acc.0], acc.1 + down)
        }
      }
    })
  #(list.reverse(found), map)
}

const digits = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

fn vlq(chars: List(String), value: Int, unit: Int) -> List(Int) {
  case chars {
    [] -> []
    [c, ..rest] -> {
      let assert Ok(#(before, _)) = string.split_once(digits, c)
      let d = string.length(before)
      let value = value + { d % 32 } * unit
      case d >= 32, value % 2 {
        True, _ -> vlq(rest, value, unit * 32)
        _, 1 -> [-{ value / 2 }, ..vlq(rest, 0, 1)]
        _, _ -> [value / 2, ..vlq(rest, 0, 1)]
      }
    }
  }
}

fn with_app(run: fn(String, String) -> Nil) -> Nil {
  let dir = "/tmp/lyn-gleam-debug-" <> crypto.random_hex(4)
  let write = fn(name, text) {
    ffi.write_file_utf8(dir <> "/" <> name, text) |> should.be_ok
  }
  write("lyn.json", "{\"sources\":[\"ui\"],\"pages\":\"ui/pages\"}")
  write("ui/pages/index.lyngl", source)
  run(dir, app.create(dir))
  ffi.rm_rf(dir)
}

fn scripts(html: String) -> List(String) {
  string.split(html, "<script data-lyn-components>")
  |> list.drop(1)
  |> list.filter_map(string.split_once(_, "</script>"))
  |> list.map(fn(x) { x.0 })
}

pub fn statements_of_events_have_lines_of_their_own_test() {
  use dir, id <- with_app
  let _ = app.hot(id)
  app.boot(id) |> should.equal(Ok(Nil))
  let page = testing.get(testing.client(id), "/")
  let all = scripts(testing.body_str(page))
  let assert Ok(js) =
    list.find(all, string.contains(_, "__lyn.register(\"Home\""))
  let #(lines, map) = mapped(js)
  list.each([11, 12, 13, 19, 21, 22, 23], fn(n) {
    let assert Ok(code) = list.key_find(lines, n)
    list.filter(["register", "texts:", "blocks:", "function "], string.contains(
      code,
      _,
    ))
    |> should.equal([])
  })
  list.key_find(lines, 11)
  |> should.equal(Ok("__s.count=__s.count+n;"))
  string.contains(js, "\n//# sourceURL=lyn:///Home.js\n") |> should.be_true
  json.as_list(json.get(map, "sources"))
  |> list.map(json.as_str)
  |> should.equal(["file://" <> dir <> "/ui/pages/index.lyngl"])

  // the text of the events only, at their lines
  let assert [text] =
    list.map(json.as_list(json.get(map, "sourcesContent")), json.as_str)
  string.contains(text, "SERVER ONLY") |> should.be_false
  string.contains(text, "NOT SENT") |> should.be_false
  string.split(text, "\n")
  |> list.drop(10)
  |> list.first
  |> should.equal(Ok("    count = count + n;"))

  // one script for each form of a component
  list.filter(all, string.contains(_, "sourceMappingURL"))
  |> list.map(fn(s) { list.length(string.split(s, "__lyn.guard(")) })
  |> should.equal([2, 2])
  list.length(all) |> should.equal(3)
  list.filter(all, string.contains(_, "sourceURL=lyn:///Other-(part).js\n"))
  |> list.length
  |> should.equal(1)

  // and it works
  let assert Ok(answer) =
    testing.browser_eval(
      [#("/", page)],
      "/",
      [],
      "const a = b.$('#a'), seen = []; for (let i = 0; i < 6; i++) { a.dispatchEvent({ type: 'click' }); await settle(10); seen.push(a.textContent); } return seen.join();",
    )
  json.get_str(answer, "result", "") |> should.equal("1,2,3,4,0,1")
  string.inspect(json.get(answer, "errors")) |> should.equal("JArr([])")
}

pub fn without_hot_reloading_there_is_no_map_test() {
  use _, id <- with_app
  app.boot(id) |> should.equal(Ok(Nil))
  let html = testing.body_str(testing.get(testing.client(id), "/"))
  let assert [js] = scripts(html)
  list.filter(
    ["sourceMappingURL", "sourceURL", "\u{1}", "\u{2}"],
    string.contains(html, _),
  )
  |> should.equal([])
  string.contains(js, "{__s.count=__s.count+n;if(__s.count>(4)){__s.count=0;}}")
  |> should.be_true
}

pub fn the_project_is_a_hash_and_only_hot_reloading_says_it_test() {
  use dir, id <- with_app
  let serve = fn() {
    let assert Ok(s) = app.serve(id, "127.0.0.1", 0)
    s
  }
  let plain = serve()
  dev.who_answers(dir, "127.0.0.1", plain.port)
  |> should.equal(dev.AnotherServer)
  server.stop(plain)
  dev.who_answers(dir, "127.0.0.1", plain.port) |> should.equal(dev.Nobody)

  let _ = app.hot(id)
  let hot = serve()
  dev.who_answers(dir, "127.0.0.1", hot.port) |> should.equal(dev.ThisProject)
  dev.who_answers("/tmp", "127.0.0.1", hot.port)
  |> should.equal(dev.AnotherServer)
  server.stop(hot)
  ffi.regex_match(dev.project_id(dir), "^[0-9a-f]{16}$") |> should.be_true
}

pub fn file_urls_test() {
  ffi.file_url("/app/./x/../a b.lyngl")
  |> should.equal("file:///app/a%20b.lyngl")
  ffi.file_url("ui/a.lyngl")
  |> should.equal("file://" <> ffi.cwd() <> "/ui/a.lyngl")
}

pub fn the_documented_files_are_those_that_new_writes_test() {
  let assert Ok(text) = ffi.read_file_utf8("docs/hot-reloading.md")
  list.take(vscode.files, 2)
  |> list.filter(fn(f) { !string.contains(text, f.1) })
  |> should.equal([])
}

pub fn the_files_for_vs_code_and_reuse_test() {
  let dir = "/tmp/lyn-gleam-vscode-" <> crypto.random_hex(4)
  let one = dir <> "/one"
  list.each(["/one", "/two"], fn(n) {
    cli.run(["new", dir <> n]) |> should.equal(0)
  })
  let read = fn(name) {
    let assert Ok(text) = ffi.read_file_utf8(one <> "/.vscode/" <> name)
    let assert Ok(v) = json.parse(text)
    v
  }
  let assert [config] =
    json.as_list(json.get(read("launch.json"), "configurations"))
  let assert [task] = json.as_list(json.get(read("tasks.json"), "tasks"))
  json.get_str(config, "name", "") |> should.equal("Lyn: browser only")
  json.get_str(config, "type", "") |> should.equal("chrome")
  json.get_str(config, "url", "") |> should.equal("http://127.0.0.1:8080")
  json.get_str(config, "preLaunchTask", "")
  |> should.equal(json.get_str(task, "label", "?"))
  json.get_str(task, "command", "") |> should.equal("lyngl dev --reuse")
  read("settings.json")
  |> should.equal(JObj([#("debug.allowBreakpointsEverywhere", JBool(True))]))
  let ready =
    json.get(json.get(task, "problemMatcher"), "background")
    |> json.get_str("endsPattern", "")

  let port = free_port()
  let flag = "--port=" <> int.to_string(port)
  let first = start_lyngl(one, ["dev", "--reuse", flag])
  let assert Ok(line) = line_like(first, ready)
  string.contains(line, "http://127.0.0.1:" <> int.to_string(port))
  |> should.be_true
  // the same project: ready at once, and 0
  let again = start_lyngl(one, ["dev", "--reuse", flag])
  line_like(again, ready) |> should.be_ok
  let assert Error(#(0, _)) = line_like(again, "^never$")
  // without --reuse, and from another project: the port is taken
  list.each(
    [#(one, ["dev", flag]), #(dir <> "/two", ["dev", "--reuse", flag])],
    fn(x) {
      let assert Error(#(1, said)) = line_like(start_lyngl(x.0, x.1), ready)
      string.contains(said, "is in use by another server") |> should.be_true
    },
  )
  stop_started(first)
  ffi.rm_rf(dir)
}
