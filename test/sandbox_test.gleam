//// Demos of components from GitHub: somebody else's code. It runs in an Erlang of its
//// own, without the app's secrets, files and functions, and with limits; whatever comes
//// of it, nothing of it is left.

import bench.{type Bench}
import gleam/list
import gleam/result
import gleam/string
import gleeunit/should
import lyn/app
import lyn/ffi
import lyn/http
import lyn/json.{JStr}
import lyn/runtime
import lyn/sandbox.{Limits}
import lyn/ssr
import lyn/testing
import lyn/ui_kit

@external(erlang, "lyn_test_ffi", "in_parallel")
fn in_parallel(n: Int, run: fn(Int) -> a) -> List(a)

@external(erlang, "lyn_sandbox_ffi", "run")
fn run(dir: String, time_ms: Int, max_output: Int) -> Result(String, String)

@external(erlang, "lyn_test_ffi", "sandbox_environment")
fn sandbox_environment(dir: String) -> List(#(String, String))

@external(erlang, "lyn_sandbox_ffi", "own_folder")
fn own_folder() -> Result(String, String)

@external(erlang, "lyn_sandbox_ffi", "once")
fn once(name: String, body: fn() -> a) -> Result(a, Nil)

const badge =
  "module app/components\n\npub fn Badge(label: String) {\n  let n = state(0)\n  return <button class=\"badge\" title=\"Né\" onClick={() => n = n + 1}>{label} {n}</button>\n}\n"

fn demo(body: String) -> String {
  "module app/demos\nimport app/components.{Badge}\n\npub fn Demo() {\n  "
  <> body
  <> "\n}\n"
}

/// With a TMPDIR of its own: what a run leaves there is seen.
fn with_tmp(test_it: fn(String) -> Nil) -> Nil {
  let dir = bench.folder("tmp dir", [])
  let before = ffi.env_get("TMPDIR")
  ffi.env_set("TMPDIR", dir)
  use <- bench.after_all(fn() {
    case before {
      Ok(old) -> ffi.env_set("TMPDIR", old)
      Error(_) -> ffi.env_unset("TMPDIR")
    }
    ffi.rm_rf(dir)
  })
  test_it(dir)
  ffi.list_dir(dir) |> should.equal(Ok([]))
}

pub fn the_page_of_a_demo_test() {
  use _ <- with_tmp
  let assert Ok(html) =
    sandbox.render(
      badge,
      demo("return <p><Badge label=\"Démo </script>\" /></p>"),
      "Badge <b> ✓",
      sandbox.usual,
    )
  list.each(
    [
      "<title>Badge &lt;b&gt; ✓</title>", "title=\"Né\"", "Démo &lt;/script&gt;",
      "<body style=\"margin:0;padding:16px",
    ],
    bench.contains(html, _),
  )
  // Nothing of it came into this program
  { runtime.render_component("app/demos.Demo", []) }
  |> is_error
  |> should.be_true
}

/// What the other program does, done here.
pub fn two_sources_become_a_page_test() {
  let made = sandbox.document(badge, _, "É")
  let assert Ok(page) =
    made(
      "module app/demos\nimport app/components.{Badge}\n\npub fn First() {\n  return <i>first</i>\n}\n\npub fn Last() {\n  return <Badge label=\"last\" />\n}\n",
    )
  bench.contains(page, "last")
  string.contains(page, "first") |> should.be_false
  let assert Ok(page) =
    made(
      demo("return <i>the demo</i>")
      <> "\npub fn Zed() {\n  return <i>zed</i>\n}\n",
    )
  bench.contains(page, "the demo")
  // (nothing interactive, no script)
  string.contains(page, "<script") |> should.be_false
  let failed = fn(demo_source, says) {
    let assert Error(why) = made(demo_source)
    bench.contains(why, says)
  }
  failed("module app/demos\n\npub fn x() {\n  return 1\n}\n", "no component")
  failed("pub fn Demo() {", "demo.lyngl:")
  failed(
    demo("Page.redirect(\"/x\")\n  return <p>x</p>"),
    "leads to another page",
  )
  failed(demo("return <p>{throw \"no\"}</p>"), "demo.lyngl")
}

/// Which functions of the server a demo may use is a list: one that is new is refused
/// until somebody puts it there.
pub fn only_functions_that_build_a_page_test() {
  list.filter(ssr.server_fns, fn(n) { !list.contains(sandbox.page_fns, n) })
  |> should.equal(["call"])
  let document = fn(component, demo) { sandbox.document(component, demo, "t") }
  let file = fn(functions, body) {
    "module app/demos\n\n"
    <> functions
    <> "\n\npub fn Demo() {\n  "
    <> body
    <> "\n}\n"
  }
  let allowed = fn(source) { document(badge, source) |> should.be_ok }
  allowed(file(
    "fn twice(n) {\n  return n * 2\n}\n",
    "return <p>{twice(Math.max(1, 2))} {date_iso()} {can(\"x\") ? 1 : 2} {[1].map((i) => i + 1).join(\",\")}</p>",
  ))
  // A server function is never run here, so it may ask the app
  allowed(file(
    "/// @Server\npub fn save(x: Int) {\n  return call(\"save\", x)\n}\n",
    "return <button onClick={() => save(1)}>x</button>",
  ))
  let refused = fn(component, source) {
    let assert Error(why) = document(component, source)
    bench.contains(
      why,
      "uses `call`, which asks the app's own code. Studio runs only demos that build a page",
    )
  }
  refused(badge, file("", "return <p>{call(\"secret\")}</p>"))
  refused(
    badge,
    file("", "let c = call\n  return <p>{c(\"sec\" + \"ret\")}</p>"),
  )
  refused(badge, file("", "return <p>{[\"secret\"].map(call)}</p>"))
  // Behind functions of its own, in a default, in one that calls itself, and in the
  // component instead of the demo
  refused(
    badge,
    file(
      "fn a() {\n  return b()\n}\n\nfn b(x = call(\"secret\")) {\n  return a() + x\n}\n",
      "return <p>{a()}</p>",
    ),
  )
  refused(
    "module app/components\n\npub fn Badge(label: String) {\n  return <b>{call(\"secret\")}</b>\n}\n",
    demo("return <p>x</p>"),
  )
}

fn is_error(r: runtime.RenderSignal) -> Bool {
  case r {
    runtime.RenderError(_) -> True
    _ -> False
  }
}

fn why(demo_source: String, limits: sandbox.Limits) -> String {
  case sandbox.render(badge, demo_source, "t", limits) {
    Ok(_) -> "it worked"
    Error(why) -> why
  }
}

pub fn a_demo_that_does_not_work_says_why_test() {
  use dir <- with_tmp
  let usual = sandbox.usual
  let wrong = why(demo("return <p>"), usual)
  bench.contains(wrong, "The demo doesn't work: demo.lyngl:")
  // (not where the folder was)
  string.contains(wrong, dir) |> should.be_false
  why("module app/demos\n\npub fn helper() {\n  return 1\n}\n", usual)
  |> should.equal("The demo doesn't work: The demo has no component")
  why(demo("Page.redirect(\"/x\")\n  return <p>x</p>"), usual)
  |> should.equal("The demo doesn't work: The demo leads to another page")
  why(demo("Page.not_found()\n  return <p>x</p>"), usual)
  |> should.equal("The demo doesn't work: The demo leads to another page")
  // None of the app's functions is there
  ssr.register_fn("app_secret", fn(_) { JStr("s3cret") })
  bench.contains(
    why(demo("return <p>{call(\"app_secret\")}</p>"), usual),
    "The demo doesn't work: The demo uses `call`",
  )
}

pub fn a_demo_that_goes_on_is_stopped_test() {
  use _ <- with_tmp
  let started = ffi.now_ms()
  let endless =
    demo("let n = 0\n  while (n < 1) { n = n - 1 }\n  return <p>{n}</p>")
  why(endless, Limits(1500, 100_000))
  |> bench.contains("The demo ")
  { ffi.now_ms() - started < 12_000 } |> should.be_true
  why(demo("return <p>{\"a\".repeat(200000)}</p>"), Limits(10_000, 100_000))
  |> should.equal("The demo was stopped: it made more than 100000 bytes")
}

pub fn time_and_what_is_left_running_test() {
  use dir <- with_tmp
  string.starts_with(own_folder_of(dir), dir) |> should.be_true
  let in_folder = fn(time, output) {
    let own = should.be_ok(own_folder())
    let answer = run(own, time, output)
    ffi.rm_rf(own)
    answer
  }
  in_folder(1, 100_000)
  |> should.equal(Error("The demo was stopped: it took longer than 0.0 seconds"))
  // (stopped, and not only left alone: it would need a moment more to end by itself)
  running() |> should.equal([])
  // Without its sources the other Erlang ends before it has said anything
  let assert Error(why) = in_folder(20_000, 100_000)
  bench.contains(why, "The demo doesn't work: ")
  running() |> should.equal([])
}

/// The programs of demos of this folder that are there now.
fn running() -> List(String) {
  let #(_, all) = bench.run("ps", ["-A", "-o", "command="], 10_000)
  string.split(all, "\n")
  |> list.filter(fn(l) {
    string.contains(l, "lyn_sandbox_ffi child") && string.contains(l, ffi.cwd())
  })
}

fn own_folder_of(_: String) -> String {
  let own = should.be_ok(own_folder())
  ffi.file_mode(own) |> should.equal(Ok(0o700))
  ffi.rm_rf(own)
  own
}

/// The other program gets a home of its own and none of this one's environment.
pub fn its_environment_test() {
  ffi.env_set("LYN_DEMO_T_SECRET", "s3cret")
  let env = sandbox_environment("/some/where")
  ffi.env_unset("LYN_DEMO_T_SECRET")
  list.key_find(env, "LYN_DEMO_T_SECRET") |> should.equal(Error(Nil))
  list.map(["HOME", "TMPDIR", "PATH"], list.key_find(env, _))
  |> should.equal([Ok("/some/where"), Ok("/some/where"), Ok("/usr/bin:/bin")])
  list.filter(env, fn(e) {
    !list.contains(
      [
        "HOME", "TMPDIR", "PATH", "ERL_CRASH_DUMP_BYTES", "LANG", "LC_ALL",
        "LC_CTYPE", "TZ", "LD_LIBRARY_PATH", "SYSTEMROOT", "ROOTDIR", "BINDIR",
        "EMU", "PROGNAME", "LYN_DEMO_MARK",
      ],
      e.0,
    )
  })
  |> should.equal([])
}

/// The same demo twice at once: one after the other.
pub fn one_run_at_a_time_test() {
  use _ <- with_tmp
  let page = demo("return <p>once</p>")
  in_parallel(2, fn(_) {
    result.is_ok(sandbox.render(badge, page, "t", sandbox.usual))
  })
  |> should.equal([True, True])
  // One that never comes to an end holds up only itself, and says so
  once("a", fn() { once("b", fn() { 5 }) }) |> should.equal(Ok(Ok(5)))
}

// --- Through Studio ---

const sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

fn github(url: String) -> Result(#(Int, BitArray), String) {
  let name = result.unwrap(list.last(string.split(url, "/")), "")
  case string.contains(url, "/commits/"), name {
    True, _ -> Ok(#(200, <<"{\"sha\": \"", sha:utf8, "\"}">>))
    _, "badge.lyngl" -> Ok(#(200, <<badge:utf8>>))
    _, "badge.demo.lyngl" ->
      Ok(#(200, <<demo("return <Badge label=\"new\" />"):utf8>>))
    _, "throws.lyngl" ->
      Ok(
        #(200, <<
          demo("let x = null\n  return <p>before {x.toUpperCase()}</p>"):utf8,
        >>),
      )
    _, "broken.lyngl" -> Ok(#(200, <<"pub fn Demo() { return <p> }">>))
    _, _ -> Ok(#(404, <<>>))
  }
}

pub fn a_demo_is_a_frame_of_studio_test() {
  use b <- bench.with("demo", [], fn(b) {
    app.enable_studio(b.app) |> should.be_ok
    ui_kit.set_fetch(github)
  })
  let ask = fn(b: Bench, query, headers) {
    testing.get_headers(
      b.tc,
      "/_lyn/studio/api/ui/remote/demo" <> query,
      headers,
    )
  }
  let own = [#("sec-fetch-site", "same-origin")]
  let both = "?file=badge.lyngl&demo=badge.demo.lyngl"
  // Only Studio's own page may run it: not another site's <img>, nor an address opened
  list.each(
    [
      [],
      [#("sec-fetch-site", "none")],
      [#("sec-fetch-site", "same-site")],
      [#("sec-fetch-site", "cross-site")],
      [#("sec-fetch-site", "same-origin"), #("origin", "https://evil.example")],
    ],
    fn(headers) { ask(b, both, headers).status |> should.equal(403) },
  )
  let page = ask(b, both, own)
  bench.is(page, 200)
  bench.contains(testing.body_str(page), "class=\"badge\"")
  bench.contains(testing.body_str(page), "<title>badge Demo</title>")
  let refused = fn(query, status, says) {
    let res = ask(b, query, own)
    bench.is(res, status)
    bench.contains(testing.body_str(res), says)
    // An error has an origin of its own too, when the address is opened by itself
    list.each(sandbox.headers, fn(h) {
      http.response_header(res, h.0) |> should.equal(h.1)
    })
  }
  refused("", 400, "Both file and demo parameters are required")
  refused(
    "?file=badge.lyngl",
    400,
    "Both file and demo parameters are required",
  )
  refused(
    "?file=badge.lyngl&demo=gone.lyngl",
    400,
    "Could not fetch gone.lyngl",
  )
  refused(
    "?file=../x.lyngl&demo=badge.lyngl",
    400,
    "Invalid remote component file path",
  )
  refused(
    "?file=badge.lyngl&demo=broken.lyngl",
    500,
    "The demo doesn't work: demo.lyngl:",
  )
  // One that compiles and fails while it renders
  refused(
    "?file=badge.lyngl&demo=throws.lyngl",
    500,
    "The demo doesn't work: demo.lyngl:6, Demo: Can't call .toUpperCase() on null",
  )
  list.each(sandbox.headers, fn(h) {
    http.response_header(page, h.0) |> should.equal(h.1)
  })
}
