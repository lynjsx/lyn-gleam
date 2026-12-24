//// The code in README.md and docs/ is checked: `.lyngl` files with the compiler,
//// Gleam files by building them. A block starts with the path of its file.

import gleam/io
import gleam/list
import gleam/string
import gleeunit/should
import lyn/auth
import lyn/batteries
import lyn/ffi
import lyn/project

fn blocks(text: String) -> List(#(String, String)) {
  ffi.regex_find_all(text, "(?s)\n```gleam\n(.*?)\n```")
  |> list.filter_map(fn(m) {
    case m {
      [code, ..] -> {
        let first = case string.split_once(code, "\n") {
          Ok(#(line, _)) -> line
          Error(_) -> code
        }
        case string.split_once(first, "// ") {
          Ok(#("", path)) -> Ok(#(string.trim(path), code <> "\n"))
          _ -> Error(Nil)
        }
      }
      _ -> Error(Nil)
    }
  })
}

fn guides() -> List(#(String, String)) {
  let assert Ok(names) = ffi.list_dir(ffi.cwd() <> "/docs")
  let guides = list.filter(names, string.ends_with(_, ".md"))
  ["README.md", "llms.txt", ..list.map(guides, fn(n) { "docs/" <> n })]
  |> list.map(fn(n) {
    let assert Ok(text) = ffi.read_file_utf8(ffi.cwd() <> "/" <> n)
    #(
      n
        |> string.replace("docs/", "")
        |> string.replace(".md", "")
        |> string.replace(".txt", "")
        |> string.replace("-", "_")
        |> string.lowercase,
      text,
    )
  })
}

pub fn every_block_says_which_file_it_is_test() {
  list.each(guides(), fn(g) {
    let all = list.length(string.split(g.1, "\n```gleam\n")) - 1
    #(g.0, list.length(blocks(g.1))) |> should.equal(#(g.0, all))
  })
}

pub fn the_code_in_the_guides_compiles_test() {
  auth.reset()
  let root = ffi.cwd() <> "/build/guides"
  let wrong =
    list.flat_map(guides(), fn(g) {
      let dir = root <> "/pages/" <> g.0 <> "_" <> stamp(g.1)
      let mine = blocks(g.1)
      case list.any(mine, fn(b) { string.ends_with(b.0, ".lyngl") }) {
        False -> []
        True -> {
          list.each([#("lyn.json", "{\"sources\":[\"ui\"]}"), ..mine], fn(b) {
            ffi.write_file_utf8(dir <> "/" <> b.0, b.1) |> should.be_ok
          })
          case project.check(project.load_config(dir)) {
            Ok(_) -> []
            Error(errs) ->
              list.map(errs, fn(e) {
                g.0
                <> ": "
                <> string.replace(e.file, dir, "")
                <> ": "
                <> e.message
              })
          }
        }
      }
    })
  list.each(wrong, io.println)
  wrong |> should.equal([])
}

/// A guide's files go to a folder that depends on their text, so that a snippet which
/// was taken out of a guide isn't checked along. With the version in it: Gleam's
/// manifest.toml in there holds on to the one it was made with.
fn stamp(text: String) -> String {
  string.slice(ffi.sha256_hex(batteries.version <> text), 0, 8)
}

pub fn the_gleam_code_in_the_guides_builds_test() {
  let files =
    list.flat_map(guides(), fn(g) {
      list.filter_map(blocks(g.1), fn(b) {
        case string.ends_with(b.0, ".gleam") {
          True -> Ok(#(g.0, b.0, b.1))
          False -> Error(Nil)
        }
      })
    })
  // (and on the version: the manifest.toml that a build leaves there locks it)
  let dir =
    ffi.cwd()
    <> "/build/guides/gleam_"
    <> stamp(
      string.concat([batteries.version, ..list.map(files, fn(f) { f.2 })]),
    )
  ffi.write_file_utf8(
    dir <> "/gleam.toml",
    "name = \"guides\"\nversion = \"1.0.0\"\n[dependencies]\ngleam_stdlib = \">= 1.0.0 and < 2.0.0\"\nlyn_gleam = { path = \"../../..\" }\n[dev_dependencies]\ngleeunit = \">= 1.0.0 and < 2.0.0\"\n",
  )
  |> should.be_ok
  list.each(files, fn(f) {
    let #(guide, path, code) = f
    let name = string.replace(path, "src/", "") |> string.replace("test/", "")
    ffi.write_file_utf8(dir <> "/src/" <> guide <> "/" <> name, code)
    |> should.be_ok
  })
  let #(code, out) = ffi.run_in(dir, "gleam", ["build"])
  case code {
    0 -> Nil
    _ -> io.println(out)
  }
  code |> should.equal(0)
}

pub fn links_between_the_guides_lead_somewhere_test() {
  let assert Ok(names) = ffi.list_dir(ffi.cwd() <> "/docs")
  let pages =
    list.filter(names, string.ends_with(_, ".md"))
    |> list.map(fn(n) {
      let assert Ok(text) = ffi.read_file_utf8(ffi.cwd() <> "/docs/" <> n)
      #(n, text)
    })
  let anchors = fn(text) {
    ffi.regex_find_all(text, "(?m)^#+ (.+)$")
    |> list.flatten
    |> list.map(fn(h) {
      string.lowercase(h)
      |> ffi.regex_replace_all("[^a-z0-9 _-]", "")
      |> string.replace(" ", "-")
    })
  }
  list.flat_map(pages, fn(p) {
    ffi.regex_find_all(p.1, "\\]\\(([a-z-]*\\.md)?(#[a-z0-9-]+)?\\)")
    |> list.filter_map(fn(m) {
      let #(file, anchor) = case m {
        [f, "#" <> a] -> #(f, a)
        [f] -> #(f, "")
        _ -> #("", "")
      }
      let file = case file {
        "" -> p.0
        f -> f
      }
      case list.key_find(pages, file) {
        Error(_) -> Ok(p.0 <> " -> " <> file)
        Ok(text) ->
          case anchor == "" || list.contains(anchors(text), anchor) {
            True -> Error(Nil)
            False -> Ok(p.0 <> " -> " <> file <> "#" <> anchor)
          }
      }
    })
  })
  |> should.equal([])
}
