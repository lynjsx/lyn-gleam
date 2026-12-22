//// Compiles and shows a component of a GitHub repository together with its demo, for
//// Studio's Online Explorer.
////
//// That is somebody else's code, so it never runs in the dev server, which holds the
//// app's secrets, its database and its functions. It runs in an Erlang of its own,
//// started for this one page, that gets:
////
//// - a folder of its own as its home and current folder, removed afterwards;
//// - a few environment variables (language, time zone): nothing from .env, no keys;
//// - none of the app's functions: `call("…")` finds nothing there, and a `.lyngl` file has
////   no other way to files, programs or connections;
//// - on macOS, the system's own sandbox as well: no connections, nothing written outside of
////   its folder, and neither the project nor the user's files read;
//// - a limit on its time, output and memory; its whole process group is stopped when it
////   goes over one;
//// - one run at a time for each demo.
////
//// It is a layer, not a container. So Studio asks before it runs code of a repository
//// other than the default one, and the browser gets the page in a sandboxed frame
//// without access to Studio or the app.

import gleam/int
import gleam/list
import gleam/result
import gleam/string
import lyn/compiler
import lyn/ffi
import lyn/lang
import lyn/routing
import lyn/runtime

pub type Limits {
  /// Milliseconds and bytes.
  Limits(time: Int, output: Int)
}

pub const usual = Limits(10_000, 5_000_000)

/// For whatever a demo answers, errors too: an origin of its own, also when the address
/// is opened by itself.
pub const headers = [
  #("Cache-Control", "no-store"),
  #(
    "Content-Security-Policy",
    "sandbox allow-scripts; frame-ancestors 'self'; form-action 'none'; base-uri 'none'",
  ),
  #("Referrer-Policy", "no-referrer"),
  #("X-Content-Type-Options", "nosniff"),
  #("X-Frame-Options", "SAMEORIGIN"),
]

@external(erlang, "lyn_sandbox_ffi", "own_folder")
fn own_folder() -> String

@external(erlang, "lyn_sandbox_ffi", "run")
fn run(
  dir: String,
  function: String,
  time_ms: Int,
  max_output: Int,
) -> Result(#(Int, String), String)

@external(erlang, "lyn_sandbox_ffi", "once")
fn once(name: String, body: fn() -> a) -> Result(a, Nil)

/// The page of a demo, or why there is none.
pub fn render(
  component: String,
  demo: String,
  title: String,
  limits: Limits,
) -> Result(String, String) {
  let name = ffi.sha256_hex(component <> "\n\u{0000}\n" <> demo)
  once(name, fn() {
    let dir = own_folder()
    use <- cleaning(dir)
    let write = fn(file, text) { ffi.write_file_utf8(dir <> "/" <> file, text) }
    use _ <- result.try(write("component.lyngl", component))
    use _ <- result.try(write("demo.lyngl", demo))
    use _ <- result.try(write("title.txt", title))
    in_its_own_program(dir, limits)
  })
  |> result.unwrap(Error("This demo is still running. Try again in a moment."))
}

fn in_its_own_program(dir: String, limits: Limits) -> Result(String, String) {
  let page = dir <> "/page.html"
  case run(dir, "child", limits.time, limits.output) {
    Error(why) -> Error("The demo was stopped: " <> why)
    Ok(#(0, _)) ->
      case !ffi.is_symlink(page) && ffi.is_file(page), ffi.file_size(page) {
        False, _ ->
          Error("The demo doesn't work: its program ended without a page")
        True, size if size > limits.output ->
          Error(
            "The demo was stopped: it made more than "
            <> int.to_string(limits.output)
            <> " bytes",
          )
        True, _ -> ffi.read_file_utf8(page)
      }
    Ok(#(status, said)) -> {
      let why = case
        ffi.read_file_utf8(dir <> "/error.txt"),
        string.trim(said)
      {
        Ok(text), _ if text != "" -> text
        _, "" -> "its program ended with code " <> int.to_string(status)
        _, said -> said
      }
      // the temporary folder's name says nothing to who reads the message
      Error(
        "The demo doesn't work: "
        <> string.replace(string.replace(why, dir <> "/", ""), "/private", ""),
      )
    }
  }
}

/// What the other program does, in its folder.
pub fn child() -> Nil {
  ffi.halt_code(make_page("."))
}

/// The folder's files become page.html (0) or error.txt (1).
pub fn make_page(dir: String) -> Int {
  let read = fn(file) {
    result.unwrap(ffi.read_file_utf8(dir <> "/" <> file), "")
  }
  let made =
    ffi.attempt(fn() {
      document(read("component.lyngl"), read("demo.lyngl"), read("title.txt"))
    })
    |> result.flatten
  let #(file, text, code) = case made {
    Ok(html) -> #("page.html", html, 0)
    Error(why) -> #("error.txt", why, 1)
  }
  let _ = ffi.write_file_utf8(dir <> "/" <> file, text)
  code
}

/// Compiles both files and shows the demo: its component `Demo`, or its last one.
pub fn document(
  component: String,
  demo: String,
  title: String,
) -> Result(String, String) {
  let said = fn(errs) {
    list.map(errs, fn(e: lang.CompileError) {
      e.file <> ":" <> int.to_string(e.line) <> ": " <> e.message
    })
    |> string.join("\n")
  }
  let known = compiler.Known([], Ok([]), Ok([]), Ok([]))
  use files <- result.try(
    compiler.compile_all(
      [#("component.lyngl", component), #("demo.lyngl", demo)],
      known,
    )
    |> result.map_error(said),
  )
  list.each(files, compiler.register_compiled_file(_, routing.new_table()))
  let names =
    list.filter(files, fn(f) { f.file == "demo.lyngl" })
    |> list.flat_map(fn(f) { list.map(f.components, fn(c) { c.name }) })
  let named = fn(n) { n == "Demo" || string.ends_with(n, ".Demo") }
  use name <- result.try(
    list.find(names, named)
    |> result.lazy_or(fn() { list.last(names) })
    |> result.replace_error("The demo has no component"),
  )
  runtime.page_begin_request("/", "localhost")
  case runtime.render_component(name, []) {
    runtime.RenderOk(html) ->
      Ok(
        runtime.document(
          html,
          title,
          runtime.page_get_heads(),
          runtime.collected_js(),
          runtime.has_interactive(),
          False,
          "mpa",
          "/_lyn/rpc",
          "/_lyn/lyn.js",
          "",
          [],
          "",
        )
        // no padding of the browser's in Studio's frame
        |> string.replace(
          "<body>",
          "<body style=\"margin:0;padding:16px;background:#f8fafc;font-family:ui-sans-serif,system-ui,sans-serif\">",
        ),
      )
    runtime.RenderError(why) -> Error(why)
    runtime.RenderRedirect(_, _) | runtime.RenderNotFound(_) ->
      Error("The demo leads to another page")
  }
}

fn cleaning(dir: String, body: fn() -> a) -> a {
  ffi.ensure(body, fn() { ffi.rm_rf(dir) })
}
