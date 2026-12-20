//// A `state(…)` variable that the component's body gives a value is computed: it works
//// like the same code without `state(…)`. test/same_on_both_sides_test.gleam runs such
//// components in the browser.

import gleam/list
import gleam/string
import gleeunit/should
import lyn/compiler
import lyn/json.{JBool, JInt, JStr}
import lyn/lang
import lyn/runtime
import lyn/ssr

const markup =
  "  return <section><b>{level}</b><button onClick={fn() { count = count + 1 }}>{count}</button></section>\n}\n"

fn source(body: String) -> String {
  "pub fn Meter(admin: Bool = False) {\n  let count = state(0)\n" <> body
}

fn js(body: String) -> String {
  let assert Ok(cf) = compiler.compile_source(source(body), "meter.lyngl")
  let assert [c] = cf.components
  c.minified_js
}

/// The line and the message
fn error(body: String) -> #(Int, String) {
  let assert Error(lang.CompileError(file, line, _, message)) =
    compiler.compile_source(source(body), "meter.lyngl")
  file |> should.equal("meter.lyngl")
  #(line, message)
}

pub fn it_compiles_to_what_a_plain_variable_compiles_to_test() {
  [
    "  if count > 2 { level = \"high\" } else { level = \"low\" }\n",
    "  if count > 2 { level = \"high\" }\n",
    "  level = case count > 2 { True -> \"high\" False -> level }\n",
    "  let level = case count > 2 { True -> \"high\" False -> level }\n",
    "  let level = count + level\n  level += 1\n  let level = level + \"!\"\n",
    "  for (const x of [1, 2]) { if (x > count) level = x; }\n",
    "  let other = state(1)\n  other = count * 2\n  level = other + 1\n",
  ]
  |> list.each(fn(body) {
    let code = js("  let level = state(\"low\")\n" <> body <> markup)
    code |> should.equal(js("  let level = \"low\"\n" <> body <> markup))
    string.contains(code, "__s.level") |> should.be_false
    string.contains(code, "__s.count") |> should.be_true
  })
}

pub fn without_state_it_stays_on_the_server_test() {
  let code =
    js(
      "  let level = state(\"user\")\n  if admin { level = \"boss\" }\n"
      <> markup,
    )
  list.filter(["level", "user", "boss", "admin"], string.contains(code, _))
  |> should.equal([])
}

pub fn the_server_renders_the_computed_value_test() {
  let assert Ok(cf) =
    compiler.compile_source(
      "pub fn Meter(count: Int) {\n  let n = state(count)\n  let level = state(\"low\")\n  if n > 2 { level = \"high\" }\n  return <b onClick={fn() { n++ }}>{level}</b>\n}\n",
      "meter.lyngl",
    )
  let assert [c] = cf.components
  let shown = fn(n) {
    let assert #(runtime.RenderOk(html), _) =
      compiler.render_compiled_component(
        c,
        [#("count", JInt(n))],
        runtime.ctx_new("Meter", "c1"),
      )
    html
  }
  string.contains(shown(1), "low") |> should.be_true
  string.contains(shown(3), "high") |> should.be_true
}

/// What only the server can work out isn't in the page of somebody who doesn't see it.
pub fn a_guest_does_not_get_the_secret_test() {
  ssr.register_fn("the_secret", fn(_) { JStr("TOP-SECRET") })
  let assert Ok(cf) =
    compiler.compile_source(
      source(
        "  let secret = call(\"the_secret\")\n  let level = state(\"none\")\n  if admin { level = secret }\n"
        <> markup,
      ),
      "meter.lyngl",
    )
  let assert [c] = cf.components
  string.contains(string.lowercase(c.minified_js), "secret") |> should.be_false
  let assert #(runtime.RenderOk(html), ctx) =
    compiler.render_compiled_component(
      c,
      [#("admin", JBool(False))],
      runtime.ctx_new("Meter", "c1"),
    )
  string.contains(html <> string.inspect(ctx), "TOP-SECRET") |> should.be_false
  string.contains(html, "none") |> should.be_true
}

const both =
  "state variable \"level\" is computed in the component body and also changed in an event handler. Change it in one place: compute it in the body, or let handlers change it and compute a second variable from it"

pub fn changed_in_a_handler_too_test() {
  [
    "  let level = state(1)\n  level = count\n  return <i onClick={fn() { level = 3 }}>{level}</i>\n}\n",
    "  let level = state(1)\n  let level = count\n  return <i onClick={() => level++}>{level}</i>\n}\n",
    "  let level = state(1)\n  if count > 2 { level = 2 }\n  fn reset() { level = 1 }\n  return <i onClick={reset}>{level}</i>\n}\n",
  ]
  |> list.each(fn(body) { error(body) |> should.equal(#(4, both)) })
}

pub fn a_parameter_of_the_same_name_is_another_variable_test() {
  js(
    "  let level = state(1)\n  level = count\n  fn pick(level) { level = level + 1; count = level }\n  return <i onClick={() => pick(2)}>{level}</i>\n}\n",
  )
  |> string.contains("register(")
  |> should.be_true
}

pub fn what_the_body_can_not_change_test() {
  let own = "State changes in events; its first value is in state(…)"
  error("  let level = context(\"level\", 0)\n  level = count\n" <> markup)
  |> should.equal(#(4, own))
  error("  let level = context(\"level\", 0)\n  let level = count\n" <> markup)
  |> should.equal(#(4, own))
  error("  let level = prop(1)\n  level = count\n" <> markup)
  |> should.equal(#(4, "`level` can't be changed here"))
  error(
    "  let level = state(context(\"level\", 0))\n  level = count\n" <> markup,
  )
  |> should.equal(#(
    3,
    "`context(…)` belongs in a `let` at the top of the component",
  ))
}
