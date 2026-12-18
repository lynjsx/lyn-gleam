//// What the command line writes works: each generated project and file compiles.

import gleam/list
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
