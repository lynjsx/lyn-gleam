//// What a visitor typed or chose in a served page before its scripts ran, in inputs
//// inside a block: it stays when the server wrote the input for the state's value.
//// test/js/typed-before.js (lyn-php's cases) runs the served page in the small DOM of
//// the package (priv/testing/fake-dom.js) and in jsdom, which has a browser's own rules
//// for inputs.

import bench
import gleam/io
import gleam/list
import gleam/string
import gleeunit/should
import lyn/ffi
import lyn/testing

/// Each input in a block ({in}: keep) and in markup that is a part of another part of it
/// (copy), which lyn-php builds again; here the server's elements are kept in both.
const fields =
  "
<input id=\"{in}-text\" value={text} onInput={ev => text = ev.target.value}/>
<input id=\"{in}-search\" type=\"search\" value={text}/>
<input id=\"{in}-email\" type=\"email\" value={mail}/>
<input id=\"{in}-number\" type=\"number\" value={num} onInput={ev => num = parseInt(ev.target.value, 10)}/>
<input id=\"{in}-range\" type=\"range\" value={num}/>
<input id=\"{in}-date\" type=\"date\" value={day}/>
<input id=\"{in}-null\" value={none}/>
<input id=\"{in}-false\" value={no}/>
<input id=\"{in}-zero\" value={zero}/>
<input id=\"{in}-true\" value={yes}/>
<input id=\"{in}-free\" type=\"range\"/>
<input id=\"{in}-hidden\" type=\"hidden\" value={text}/>
<input id=\"{in}-file\" type=\"file\"/>
<input id=\"{in}-on\" type=\"checkbox\" value={text} checked={yes} onChange={ev => yes = ev.target.checked}/>
<input id=\"{in}-off\" type=\"checkbox\" value={none} checked={no}/>
<input id=\"{in}-left\" type=\"checkbox\" checked={yes}/>
<input id=\"{in}-alone\" type=\"radio\" value={none} checked={yes}/>
<input id=\"{in}-a\" type=\"radio\" name=\"{in}\" value=\"a\" checked={pick == \"a\"}/>
<input id=\"{in}-b\" type=\"radio\" name=\"{in}\" value=\"b\" checked={pick == \"b\"}/>
<input id=\"{in}-c\" type=\"radio\" name=\"{in}\" value=\"c\" checked={pick == \"c\"}/>"

const page =
  "module app/pages

pub fn Index() {
  let n = state(0)
  let open = state(true)
  let text = state(\"saved\")
  let mail = state(\"saved@example.com\")
  let num = state(5)
  let day = state(\"2026-01-02\")
  let none = state(null)
  let no = state(false)
  let zero = state(0)
  let yes = state(true)
  let pick = state(\"a\")
  let rows = state([1, 2, 3])
  return <form>
    <p id=\"n\">{n}</p>
    <div>{open ? <section>{n}{KEEP}<input id=\"both-keep\" type=\"radio\" name=\"both\" checked={pick == \"b\"}/></section> : null}</div>
    <div>{open ? <section><b>x</b><i>{n}</i>{n >= 0 ? <u>{COPY}<input id=\"both-copy\" type=\"radio\" name=\"both\" checked={pick == \"a\"}/></u> : null}</section> : null}</div>
    <ul>{rows.map(r => <li key={r}><b>{n}</b>{r > 0 ? <u><input id={\"row-\" + r} type=\"radio\" name=\"row\" checked={r == zero + 1}/></u> : null}</li>)}</ul>
  </form>
}
"

const cases = [
  "inputs", "untouched", "typed", "reported", "chosen", "anotherState",
  "anotherChoice", "chosenFile",
]

pub fn what_was_typed_before_the_page_started_test() {
  let source =
    page
    |> string.replace("{KEEP}", string.replace(fields, "{in}", "keep"))
    |> string.replace("{COPY}", string.replace(fields, "{in}", "copy"))
  use b <- bench.with("typed", [#("ui/pages/index.lyngl", source)], fn(_) {
    Nil
  })
  let res = testing.get(b.tc, "/")
  bench.is(res, 200)
  // (with the runtime in the page instead of its address)
  let assert Ok(#(before, rest)) =
    string.split_once(testing.body_str(res), "<script src=\"")
  let assert Ok(#(address, after)) =
    string.split_once(rest, "\" data-lyn-runtime></script>")
  let script = testing.get(b.tc, string.replace(address, "&amp;", "&"))
  bench.is(script, 200)
  let html =
    before
    <> "<script>"
    <> string.replace(testing.body_str(script), "</script", "<\\/script")
    <> "</script>"
    <> after
  bench.contains(html, "<input id=\"keep-text\" value=\"saved\"")
  let file = b.dir <> "/page.html"
  ffi.write_file_utf8(file, html) |> should.be_ok
  let doms = case ffi.is_dir("node_modules/jsdom") {
    True -> ["fake", "jsdom"]
    False -> {
      io.println("(without jsdom: npm ci --ignore-scripts)")
      ["fake"]
    }
  }
  use dom <- list.each(doms)
  use name <- list.each(cases)
  let #(status, out) =
    bench.run("node", ["test/js/typed-before.js", file, name, dom], 60_000)
  #(name, dom, status, string.trim(out))
  |> should.equal(#(name, dom, 0, name <> ": ok"))
}
