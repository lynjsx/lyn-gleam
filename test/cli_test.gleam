//// What the command line writes works: each generated project and file compiles.

import gleam/int
import gleam/list
import gleam/result
import gleam/string
import gleeunit/should
import lyn/batteries
import lyn/cli
import lyn/crypto
import lyn/ffi
import lyn/json.{JArr, JInt, JObj, JStr}
import lyn/project

fn errors(dir: String) -> String {
  case project.check(project.load_config(dir)) {
    Ok(_) -> ""
    Error(errs) -> project.format_compile_errors(errs)
  }
}

pub fn generated_projects_and_files_compile_test() {
  let dir = "/tmp/lyn-gleam-new-" <> crypto.random_hex(4)
  cli.run(["new", dir]) |> should.equal(0)
  errors(dir) |> should.equal("")
  list.each(
    [
      ["make:page", "Orders"],
      ["make:component", "Panel"],
      ["make:crud", "Tea"],
      ["make:migration", "cups"],
      ["make:model", "Cup"],
      ..list.map(batteries.uikit_list(), fn(c) { ["ui:add", c.0] })
    ],
    fn(args) { cli.run(list.append(args, [dir])) |> should.equal(0) },
  )
  errors(dir) |> should.equal("")
  // nothing that exists is overwritten, and a name can't leave the folder
  cli.run(["new", dir]) |> should.equal(1)
  cli.run(["make:page", "Orders", dir]) |> should.equal(1)
  cli.run(["make:page", "../../x", dir]) |> should.equal(1)
  cli.run(["ui:add", "Nothing", dir]) |> should.equal(1)
  // a command for an app without a database says so
  cli.run(["migrate", dir]) |> should.equal(1)
  ffi.rm_rf(dir)
}

pub fn the_editor_gets_the_errors_of_the_text_it_has_test() {
  let dir = "/tmp/lyn-gleam-lsp-" <> crypto.random_hex(4)
  cli.run(["new", dir]) |> should.equal(0)
  let file = dir <> "/ui/pages/index.lyngl"
  let assert Ok(text) = ffi.read_file_utf8(file)
  let ask = fn(text) {
    let assert [answer] =
      batteries.lsp_answers(
        JObj([
          #("method", JStr("textDocument/didChange")),
          #(
            "params",
            JObj([
              #("textDocument", JObj([#("uri", JStr("file://" <> file))])),
              #("contentChanges", JArr([JObj([#("text", JStr(text))])])),
            ]),
          ),
        ]),
        cli.lsp_problems,
      )
    json.encode(json.get(json.get(answer, "params"), "diagnostics"))
  }
  ask(text) |> should.equal("[]")
  let answer = ask(string.replace(text, "<Greeter />", "<Greter />"))
  string.contains(answer, "Greter") |> should.be_true
  string.contains(answer, "\"line\":10") |> should.be_true
  batteries.lsp_answers(
    JObj([#("id", JInt(4)), #("method", JStr("shutdown"))]),
    cli.lsp_problems,
  )
  |> list.length
  |> should.equal(1)
  ffi.rm_rf(dir)
}

const lsp_page =
  "module app/pages

import app/components.{Greeter}

pub fn Home() {
  Page.title(\"Café — Lyn\")
  let count = 2
  let total = count + 1

  return (
    <section>
      <h1>{total}</h1>
      <Greeter />
    </section>
  )
}
"

/// The messages of `lyngl lsp` in its output, in order.
fn lsp_frames(out: String) -> List(json.JVal) {
  string.split(out, "Content-Length: ")
  |> list.filter_map(fn(part) {
    case string.split_once(part, "\r\n\r\n") {
      Error(_) -> Error(Nil)
      Ok(#(length, rest)) ->
        case int.parse(string.trim(length)) {
          Error(_) -> Error(Nil)
          Ok(n) -> {
            let body = ffi.bin_slice(ffi.bin_from_utf8(rest), 0, n)
            case ffi.utf8_from_bin(body) {
              Ok(text) -> json.parse(text) |> result.replace_error(Nil)
              Error(_) -> Error(Nil)
            }
          }
        }
    }
  })
}

fn lsp_message(method: String, params: json.JVal) -> String {
  let text =
    json.encode(
      JObj([
        #("jsonrpc", JStr("2.0")),
        #("method", JStr(method)),
        #("params", params),
      ]),
    )
  "Content-Length: "
  <> int.to_string(ffi.bin_size(ffi.bin_from_utf8(text)))
  <> "\r\n\r\n"
  <> text
}

fn lsp_open(uri: String, text: String) -> String {
  lsp_message(
    "textDocument/didOpen",
    JObj([#("textDocument", JObj([#("uri", JStr(uri)), #("text", JStr(text))]))]),
  )
}

/// The diagnostics published last for `uri`, as #(line, message).
fn lsp_last(frames: List(json.JVal), uri: String) -> List(#(Int, String)) {
  let assert Ok(last) =
    frames
    |> list.filter(fn(f) {
      json.get_str(f, "method", "") == "textDocument/publishDiagnostics"
      && json.get_str(json.get(f, "params"), "uri", "") == uri
    })
    |> list.last
  json.get_arr(json.get(last, "params"), "diagnostics")
  |> list.map(fn(d) {
    #(
      json.get_int(json.get(json.get(d, "range"), "start"), "line", -1),
      json.get_str(d, "message", ""),
    )
  })
}

pub fn the_editor_server_stays_up_and_reports_each_text_test() {
  let dir = "/tmp/lyn-gleam-lsp-up-" <> crypto.random_hex(4)
  cli.run(["new", dir]) |> should.equal(0)
  let page = fn(name, component) {
    let path = dir <> "/ui/pages/" <> name <> ".lyngl"
    let text = string.replace(lsp_page, "Home()", component <> "()")
    let assert Ok(_) = ffi.write_file_utf8(path, text)
    #("file://" <> path, text)
  }
  let #(clean, clean_text) = page("index", "Home")
  let #(undefined, undefined_text) = page("first", "First")
  let #(plus, plus_text) = page("second", "Second")
  let input =
    string.concat([
      "Content-Length: 58\r\n\r\n{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}",
      lsp_message("initialized", JObj([])),
      // (text with "é" and "—" in it: the server read on into the next message)
      lsp_open(clean, clean_text),
      lsp_open(
        undefined,
        string.replace(undefined_text, "count + 1", "nosuchvar + 1"),
      ),
      lsp_open(
        plus,
        string.replace(plus_text, "let count = 2", "let count = 2 +"),
      ),
      // a change, and the next one: only the last text counts
      lsp_message(
        "textDocument/didChange",
        JObj([
          #("textDocument", JObj([#("uri", JStr(clean))])),
          #(
            "contentChanges",
            JArr([
              JObj([
                #(
                  "text",
                  JStr(string.replace(clean_text, "count + 1", "x + 1")),
                ),
              ]),
            ]),
          ),
        ]),
      ),
      lsp_message(
        "textDocument/didChange",
        JObj([
          #("textDocument", JObj([#("uri", JStr(clean))])),
          #("contentChanges", JArr([JObj([#("text", JStr(clean_text))])])),
        ]),
      ),
      "Content-Length: 46\r\n\r\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\"}",
    ])
  let #(code, out) = ffi.run_exec("bin/lyngl", ["lsp"], input)
  code |> should.equal(0)
  let frames = lsp_frames(out)
  frames
  |> list.filter(fn(f) { json.get_int(f, "id", 0) > 0 })
  |> list.map(fn(f) { json.get_int(f, "id", 0) })
  |> should.equal([1, 2])
  lsp_last(frames, clean) |> should.equal([])
  // lines from 0, as editors count
  lsp_last(frames, undefined)
  |> should.equal([#(7, "`nosuchvar` isn't defined")])
  // (the + makes the next line part of the expression)
  let assert [#(7, _)] = lsp_last(frames, plus)
  ffi.rm_rf(dir)
}
