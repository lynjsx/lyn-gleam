//// Compiles and shows a component of a GitHub repository together with its demo, for
//// Studio's Online Explorer.
////
//// That is somebody else's code, so neither its compiler nor its page ever runs in the
//// dev server, which holds the app's secrets, its database and its functions. Both run
//// in an Erlang of its own, started for this one page, that gets:
////
//// - no functions but those that compute and those that build a page (`check`). A
////   `.lyngl` file is run by `lyn/ssr`, which knows a closed list of them and no way to
////   Gleam or Erlang; the one that asks the app's own code, `call`, is refused;
//// - the system's sandbox on top of it: macOS's, or on Linux Landlock and a filter of
////   system calls (priv/native/lyn_helper.c). No network, no program but Erlang itself,
////   no file but Erlang's, Lyn's, the system's libraries and the demo's own source, and
////   nothing written. On a system without one no demo runs, and Studio says why;
//// - a folder of its own as its home and current folder, removed afterwards. The page
////   comes back through a pipe, never from a file;
//// - a few environment variables (language, time zone): nothing from .env, no keys;
//// - a limit on its time, output and memory; its whole process group is stopped when it
////   goes over one;
//// - one run at a time for each demo.
////
//// It is a layer, not a container. So Studio asks before it runs code of a repository
//// other than the default one, and the browser gets the page in a sandboxed frame
//// without access to Studio or the app.

import gleam/bool
import gleam/dict
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import lyn/compiler
import lyn/exact
import lyn/ffi
import lyn/lang
import lyn/routing
import lyn/runtime
import lyn/ssr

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
fn own_folder() -> Result(String, String)

@external(erlang, "lyn_sandbox_ffi", "close_folder")
fn close_folder(dir: String) -> Nil

@external(erlang, "lyn_sandbox_ffi", "remove_folder")
fn remove_folder(dir: String) -> Nil

@external(erlang, "lyn_sandbox_ffi", "run")
fn run(dir: String, time_ms: Int, max_output: Int) -> Result(String, String)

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
    use dir <- result.try(own_folder())
    use <- removing(dir)
    let write = fn(file, text) { ffi.write_file_utf8(dir <> "/" <> file, text) }
    use _ <- result.try(write("component.lyngl", component))
    use _ <- result.try(write("demo.lyngl", demo))
    use _ <- result.try(write("title.txt", title))
    close_folder(dir)
    run(dir, limits.time, limits.output)
  })
  |> result.unwrap(Error("This demo is still running. Try again in a moment."))
}

/// The functions of the server that a demo may use. Those that work in the browser too
/// (`ssr.plain_fns`) only compute; one that isn't in either list is refused.
pub const page_fns = ["can", "date_iso", "date_add_days"]

/// Whether a file's components use no other functions, however they get to them. (Its
/// server functions never run here, so they may be anything.)
pub fn check(
  compiled: compiler.CompiledFile,
  source: String,
) -> Result(Nil, String) {
  use file <- result.try(
    lang.parse_file(source, compiled.file)
    |> result.map_error(fn(e) { e.message }),
  )
  let on_server =
    list.append(compiled.server_fns, compiled.admin_fns)
    |> list.map(fn(f) { f.name })
  let own =
    list.filter(file.defs, fn(d) { !list.contains(on_server, d.name) })
    |> list.map(fn(d) {
      let defaults =
        list.filter_map(d.params, fn(p) { p.default })
        |> list.flat_map(lang.names)
      #(d.name, lang.block_names(d.body, defaults))
    })
    |> dict.from_list
  let refused =
    list.filter(ssr.server_fns, fn(n) { !list.contains(page_fns, n) })
  list.flat_map(compiled.components, fn(c) {
    lang.node_names(c.view, lang.block_names(c.setup, []))
  })
  |> reached(own, dict.new())
  |> list.find(list.contains(refused, _))
  |> outside
}

fn outside(found: Result(String, Nil)) -> Result(Nil, String) {
  case found {
    Error(_) -> Ok(Nil)
    Ok(name) ->
      Error(
        "The demo uses `"
        <> name
        <> "`, which asks the app's own code. Studio runs only demos that build a page: no functions of the app, no files, connections or database",
      )
  }
}

/// These names, and those that the file's functions behind them use.
fn reached(
  names: List(String),
  own: dict.Dict(String, List(String)),
  seen: dict.Dict(String, Nil),
) -> List(String) {
  case names {
    [] -> dict.keys(seen)
    [n, ..rest] -> {
      use <- bool.lazy_guard(dict.has_key(seen, n), fn() {
        reached(rest, own, seen)
      })
      let more = result.unwrap(dict.get(own, n), [])
      reached(list.append(more, rest), own, dict.insert(seen, n, Nil))
    }
  }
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
  // (nothing is known of the app that a function would run in)
  let known = compiler.Known([], Error(Nil), Error(Nil), Error(Nil))
  use files <- result.try(
    compiler.compile_all(
      [#("component.lyngl", component), #("demo.lyngl", demo)],
      known,
    )
    |> result.map_error(said),
  )
  use _ <- result.try(
    list.try_each(files, fn(f) {
      check(f, case f.file {
        "demo.lyngl" -> demo
        _ -> component
      })
    }),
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
        |> exact.replace(
          "<body>",
          "<body style=\"margin:0;padding:16px;background:#f8fafc;font-family:ui-sans-serif,system-ui,sans-serif\">",
        ),
      )
    runtime.RenderError(why) -> Error(why)
    runtime.RenderRedirect(_, _) | runtime.RenderNotFound(_) ->
      Error("The demo leads to another page")
  }
}

fn removing(dir: String, body: fn() -> a) -> a {
  ffi.ensure(body, fn() { remove_folder(dir) })
}
